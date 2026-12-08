import Foundation
import WhisperKit

/// Stateful streaming transcription for live mode.
///
/// Mirrors WhisperKit's `AudioStreamTranscriber` confirmation strategy: the
/// growing audio buffer is re-transcribed periodically and split into
/// "confirmed" segments (stable, older audio) and an "unconfirmed" tail that may
/// still be revised. Only confirmed text is emitted while recording; the tail is
/// emitted by `finish()` on release.
public final class LiveSession {
    private let transcriber: Transcriber
    private let settings: TranscriptionSettings
    private let assembler: LiveTextAssembler
    /// Audio newer than this many seconds (from the end of the buffer) is left
    /// unconfirmed, since Whisper may still revise the most recent words. Kept
    /// small: with word-level confirmation this is the main knob on how quickly
    /// spoken words surface, so it trades latency against last-word stability.
    private let confirmationMargin: Float = 1.0

    private var lastConfirmedEnd: Float = 0
    /// Language locked in for the rest of the session (improved tuning only).
    public private(set) var pinnedLanguage: String?

    /// Eval counters: how many WhisperKit passes ran and how long they took.
    public private(set) var decodeCount = 0
    public private(set) var decodeSeconds: Double = 0
    /// Language of the most recent decode.
    private var lastDecodeLanguage: String?
    /// Why the last emitted chunk was suppressed, if it was.
    public private(set) var lastDropReason: String?

    /// Full text emitted so far this session (confirmed chunks + final tail),
    /// for recovery via the history window if inserting failed.
    public var transcript: String { assembler.transcript }

    /// Speech detector state over the growing buffer (veto tuning only).
    private let speechStream: SpeechStream?

    public init(transcriber: Transcriber, settings: TranscriptionSettings, dictionary: DictionaryManager) {
        self.transcriber = transcriber
        self.settings = settings
        self.assembler = LiveTextAssembler(dictionary: dictionary)
        speechStream = settings.tuning.veto ? SpeechDetector.shared.map(SpeechStream.init) : nil
    }

    /// Veto tuning: evidence for the audio from `lastConfirmedEnd` on.
    private func speechCheck(_ samples: [Float]) -> SpeechCheck? {
        guard tuning.veto, let speechStream else { return nil }
        speechStream.extend(samples)
        return SpeechCheck(samples, sampleRate: settings.sampleRate, tuning: tuning, probabilities: speechStream.probabilities)
    }

    /// Skip decoding the region after the last confirmed point when neither
    /// the energy gate nor the speech detector finds anything there.
    private func vetoedBeforeDecode(_ check: inout SpeechCheck?) -> Bool {
        guard tuning.vetoBeforeDecode, var c = check else { return false }
        defer { check = c }
        if c.energy.passes(tuning.voiced, from: lastConfirmedEnd) { return false }
        if c.heardSpeech(from: lastConfirmedEnd) { return false }
        lastDropReason = "nospeech"
        return true
    }

    private var tuning: TranscriptionTuning { settings.tuning }

    /// Transcribe the accumulated buffer and return newly-confirmed text
    /// (dictionary replacements applied), or nil if nothing was newly confirmed.
    public func ingest(_ samples: [Float]) async throws -> String? {
        guard let wk = transcriber.currentWhisperKit else { return nil }
        guard let (input, activity) = gated(samples) else { return nil }

        // Confirm only audio older than the margin; need new confirmable audio first.
        let totalSeconds = Float(input.count) / settings.sampleRate
        let confirmBefore = totalSeconds - confirmationMargin
        guard confirmBefore > lastConfirmedEnd else { return nil }
        var check = speechCheck(input)
        if vetoedBeforeDecode(&check) { return nil }

        let segments = try await transcribe(input, activity: activity, using: wk)
        let units = confirmableUnits(segments)
        let newlyConfirmed = units.filter { $0.end > lastConfirmedEnd && $0.end <= confirmBefore }
        guard let last = newlyConfirmed.last else { return nil }
        let previousEnd = lastConfirmedEnd
        lastConfirmedEnd = last.end

        let text = newlyConfirmed.map { $0.text }.joined()
        let chunkSegments = segments.filter { $0.end > previousEnd && $0.end <= confirmBefore }
        if let reason = chunkDropReason(text, segments: chunkSegments, activity: activity) {
            lastDropReason = reason
            return nil
        }
        if var c = check, let reason = Transcriber.vetoReason(
            text: text, segments: chunkSegments.map(Transcriber.stat), speech: &c,
            language: lastDecodeLanguage, allowedLanguages: settings.languages, from: previousEnd, to: confirmBefore
        ) {
            lastDropReason = reason
            return nil
        }
        return assembler.assemble(text)
    }

    /// Final pass after recording stops: emit everything remaining after the last
    /// confirmed point (the unconfirmed tail), plus any held-back words.
    public func finish(_ samples: [Float]) async throws -> String? {
        guard let wk = transcriber.currentWhisperKit, let (input, activity) = gated(samples) else {
            Logger.log("Live finish: skipping final decode (model unavailable or silence gate)")
            return assembler.flushPending()
        }
        var check = speechCheck(input)
        if vetoedBeforeDecode(&check) { return assembler.flushPending() }
        var segments = try await transcribe(input, activity: activity, using: wk)
        if tuning.vetoRetryEmpty, var c = check,
           Self.isGiveUp(segments.filter { $0.end > lastConfirmedEnd }),
           c.heardSpeech(from: lastConfirmedEnd)
        {
            // Every temperature failed on the tail although the detector
            // heard speech there: sample once more.
            segments = try await transcribe(input, activity: activity, using: wk)
        }
        let remaining = confirmableUnits(segments).filter { $0.end > lastConfirmedEnd }
        var text = remaining.map { $0.text }.joined()

        let tailSegments = segments.filter { $0.end > lastConfirmedEnd }
        if let reason = chunkDropReason(text, segments: tailSegments, activity: activity) {
            lastDropReason = reason
            text = ""
        }
        if var c = check, let reason = Transcriber.vetoReason(
            text: text, segments: tailSegments.map(Transcriber.stat), speech: &c,
            language: lastDecodeLanguage, allowedLanguages: settings.languages, from: lastConfirmedEnd
        ) {
            lastDropReason = reason
            text = ""
        }
        return assembler.assemble(text, flush: true)
    }

    /// Whether a chunk about to be typed is a likely hallucination. Credits
    /// and sound annotations are dropped anywhere; the whole-output checks
    /// (weak polite closers) only while nothing has been typed yet, because
    /// then this chunk is all the user would get.
    private func chunkDropReason(_ text: String, segments: [TranscriptionSegment], activity: VoiceActivity?) -> String? {
        guard tuning.gate == .voiced, tuning.blocklist else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if HallucinationFilter.containsCredit(trimmed) { return "credit" }
        if HallucinationFilter.isOnlyAnnotation(trimmed) { return "annotation" }
        guard assembler.transcript.isEmpty else { return nil }
        return Transcriber.outputDropReason(
            text: trimmed,
            voicedSeconds: activity?.voicedSeconds() ?? 0,
            avgLogprob: Transcriber.meanLogprob(segments.map(Transcriber.stat)),
            tuning: tuning
        )
    }

    /// Whether a decode ended in WhisperKit giving up: no text, and at
    /// least one window needed a temperature fallback.
    static func isGiveUp(_ segments: [TranscriptionSegment]) -> Bool {
        segments.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && segments.contains { $0.temperature > 0 }
    }

    /// Recover text held back for a possible cross-chunk replacement when the
    /// final pass failed — held words must not be silently dropped.
    public func flushPending() -> String? {
        assembler.flushPending()
    }

    /// Apply the tuning's gate. Returns the audio to decode (trailing silence
    /// trimmed for the improved tuning) or nil when the buffer should be skipped.
    private func gated(_ samples: [Float]) -> ([Float], VoiceActivity?)? {
        switch tuning.gate {
        case .peak:
            return AudioGate.shouldTranscribe(samples, sampleRate: settings.sampleRate) ? (samples, nil) : nil
        case .voiced:
            guard Float(samples.count) >= AudioGate.minimumDuration * settings.sampleRate else { return nil }
            // The session must hold something speech-like (strict gate)...
            let activity = VoiceActivity(samples, sampleRate: settings.sampleRate, params: tuning.voiced)
            guard activity.passes(tuning.voiced) else { return nil }
            // ...and the audio after the last confirmed point must not be just a
            // silent tail (decoded on its own, that is where "Thank you." came
            // from). Checked with the permissive tail gate so a quiet last word
            // is never skipped.
            let tail = VoiceActivity(samples, sampleRate: settings.sampleRate, params: tuning.tailVoiced)
            if tuning.liveRegionGate, !tail.passes(tuning.tailVoiced, from: lastConfirmedEnd) { return nil }
            return (Transcriber.trimmed(samples, activity: tail, settings: settings), activity)
        }
    }

    /// The text units we can confirm independently, each tagged with the audio
    /// time it ends at. In `.sentence` mode (the default) each whole segment is
    /// one unit, so text lands in natural phrase-sized chunks. In `.word` mode
    /// each word is a unit (when the model returns word-level timestamps), so
    /// text surfaces mid-sentence without waiting for Whisper to close a segment
    /// at a pause — snappier, but it commits in rapid word bursts.
    private struct Unit { let text: String; let end: Float }
    private func confirmableUnits(_ segments: [TranscriptionSegment]) -> [Unit] {
        segments.flatMap { segment -> [Unit] in
            if settings.liveMode == .word, let words = segment.words, !words.isEmpty {
                return words.map { Unit(text: $0.word, end: $0.end) }
            }
            return [Unit(text: segment.text, end: segment.end)]
        }
    }

    /// Decode audio after the last confirmed point (timestamps stay absolute
    /// from the start of `samples`), drop failed-fallback segments, and pin
    /// the language once there is enough speech to trust detection.
    private func transcribe(_ input: [Float], activity: VoiceActivity?, using wk: WhisperKit) async throws -> [TranscriptionSegment] {
        var samples = input
        if tuning.gate == .voiced {
            // WhisperKit skips a clip that starts within `windowClipTime` (1 s)
            // of the end, which silently dropped a short last word on release.
            // Zero padding is free: Whisper pads every window to 30 s anyway.
            let minimum = Int((lastConfirmedEnd + DecodingOptions().windowClipTime + 0.2) * settings.sampleRate)
            if samples.count < minimum { samples += [Float](repeating: 0, count: minimum - samples.count) }
        }
        let wordTimestamps = settings.liveMode == .word
        var language = settings.language ?? pinnedLanguage
        var decoded = try await transcriber.decode(
            samples, using: wk, settings: settings, language: language,
            clipStart: lastConfirmedEnd, wordTimestamps: wordTimestamps
        )
        decodeCount += 1
        decodeSeconds += decoded.seconds
        lastDecodeLanguage = decoded.language

        if tuning.gate == .voiced, language == nil {
            if let detected = decoded.language, !settings.languages.isEmpty, !settings.languages.contains(detected) {
                let best = await transcriber.bestAllowedLanguage(samples, using: wk, allowed: settings.languages)
                decoded = try await transcriber.decode(
                    samples, using: wk, settings: settings, language: best,
                    clipStart: lastConfirmedEnd, wordTimestamps: wordTimestamps
                )
                decoded.language = best
                decodeCount += 1
                decodeSeconds += decoded.seconds
            }
            language = decoded.language
            if let pinAfter = tuning.pinLanguageAfterVoicedSeconds, let activity,
               activity.voicedSeconds() >= pinAfter
            {
                pinnedLanguage = language
            }
        }

        if tuning.veto, tuning.vetoCreditsAlways {
            // Blank credit and "*cough*" segments but keep their timing, so
            // confirmation still moves past them.
            for i in decoded.segments.indices where Transcriber.creditReason(decoded.segments[i].text) != nil {
                lastDropReason = Transcriber.creditReason(decoded.segments[i].text)
                decoded.segments[i].text = ""
                decoded.segments[i].words = nil
            }
        }
        guard tuning.segmentFilter else { return decoded.segments }
        return decoded.segments.filter { !Transcriber.isFailedFallback(Transcriber.stat($0), tuning: tuning) }
    }
}
