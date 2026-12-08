import AinstypeCore
import Foundation
import WhisperKit

// Verbatim copy of the 0.8 transcription code (Pipeline.processAudio and
// LiveSession before the AinstypeCore move), only rewired to take a WhisperKit
// directly. `ainstype-eval verify-baseline` checks that
// TranscriptionTuning.baseline still produces exactly this output.

func legacyDecodingOptions(language: String?) -> DecodingOptions {
    var options = DecodingOptions(language: language, temperature: 0)
    options.detectLanguage = (language == nil)
    return options
}

func legacyBatch(_ audio: [Float], wk: WhisperKit, language: String?) async throws -> String {
    guard AudioGate.shouldTranscribe(audio, sampleRate: 16000) else { return "" }
    let options = legacyDecodingOptions(language: language)
    let results = try await wk.transcribe(audioArray: audio, decodeOptions: options)
    return results.map { $0.text }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Stateful streaming transcription for live mode.
///
/// Mirrors WhisperKit's `AudioStreamTranscriber` confirmation strategy: the
/// growing audio buffer is re-transcribed periodically and split into
/// "confirmed" segments (stable, older audio) and an "unconfirmed" tail that may
/// still be revised. Only confirmed text is emitted while recording; the tail is
/// emitted by `finish()` on release.
final class LegacyLiveSession {
    private let wk: WhisperKit
    private let language: String?
    private let liveMode: LiveMode
    private let sampleRate: Float
    private let assembler: LiveTextAssembler
    /// Audio newer than this many seconds (from the end of the buffer) is left
    /// unconfirmed, since Whisper may still revise the most recent words. Kept
    /// small: with word-level confirmation this is the main knob on how quickly
    /// spoken words surface, so it trades latency against last-word stability.
    private let confirmationMargin: Float = 1.0

    private var lastConfirmedEnd: Float = 0

    /// Full text emitted so far this session (confirmed chunks + final tail),
    /// for recovery via the history window if inserting failed.
    var transcript: String { assembler.transcript }

    init(wk: WhisperKit, language: String?, liveMode: LiveMode, dictionary: DictionaryManager) {
        self.wk = wk
        self.language = language
        self.liveMode = liveMode
        self.sampleRate = 16000
        self.assembler = LiveTextAssembler(dictionary: dictionary)
    }

    /// Transcribe the accumulated buffer and return newly-confirmed text
    /// (dictionary replacements applied), or nil if nothing was newly confirmed.
    func ingest(_ samples: [Float]) async throws -> String? {
                guard AudioGate.shouldTranscribe(samples, sampleRate: sampleRate) else { return nil }

        // Confirm only audio older than the margin; need new confirmable audio first.
        let totalSeconds = Float(samples.count) / sampleRate
        let confirmBefore = totalSeconds - confirmationMargin
        guard confirmBefore > lastConfirmedEnd else { return nil }

        let units = confirmableUnits(try await transcribe(samples, using: wk))
        let newlyConfirmed = units.filter { $0.end > lastConfirmedEnd && $0.end <= confirmBefore }
        guard let last = newlyConfirmed.last else { return nil }
        lastConfirmedEnd = last.end

        return assembler.assemble(newlyConfirmed.map { $0.text }.joined())
    }

    /// Final pass after recording stops: emit everything remaining after the last
    /// confirmed point (the unconfirmed tail), plus any held-back words.
    func finish(_ samples: [Float]) async throws -> String? {
        guard AudioGate.shouldTranscribe(samples, sampleRate: sampleRate) else {
            Logger.log("Live finish: skipping final decode (model unavailable or silence gate)")
            return assembler.flushPending()
        }
        let units = confirmableUnits(try await transcribe(samples, using: wk))
        let remaining = units.filter { $0.end > lastConfirmedEnd }
        return assembler.assemble(remaining.map { $0.text }.joined(), flush: true)
    }

    /// Recover text held back for a possible cross-chunk replacement when the
    /// final pass failed — held words must not be silently dropped.
    func flushPending() -> String? {
        assembler.flushPending()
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
            if liveMode == .word, let words = segment.words, !words.isEmpty {
                return words.map { Unit(text: $0.word, end: $0.end) }
            }
            return [Unit(text: segment.text, end: segment.end)]
        }
    }

    private func transcribe(_ samples: [Float], using wk: WhisperKit) async throws -> [TranscriptionSegment] {
        var options = legacyDecodingOptions(language: language)
        // Decode clean word text (no <|...|> special/timestamp tokens in segment text).
        options.skipSpecialTokens = true
        // Word-level timestamps are only needed (and only worth their extra
        // compute) when confirming word-by-word.
        options.wordTimestamps = liveMode == .word
        // Only decode audio after the last confirmed point; segment and word
        // timestamps remain absolute from the start of `samples`.
        options.clipTimestamps = [lastConfirmedEnd]
        let results = try await wk.transcribe(audioArray: samples, decodeOptions: options)
        return results.flatMap { $0.segments }
    }

}

