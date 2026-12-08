import Foundation
import WhisperKit

/// Inputs that come from the user's config rather than from the tuning.
public struct TranscriptionSettings: Sendable {
    /// Fixed language code, or nil to detect.
    public var language: String?
    /// Languages the user speaks. When detection lands outside this set the
    /// audio is decoded again in the most likely allowed language. Empty = any.
    public var languages: [String]
    public var tuning: TranscriptionTuning
    /// Dictionary terms as Whisper prompt tokens (only used if `tuning.usePrompt`).
    public var promptTokens: [Int]?
    public var liveMode: LiveMode
    public var sampleRate: Float

    public init(
        language: String? = nil,
        languages: [String] = [],
        tuning: TranscriptionTuning = .improved,
        promptTokens: [Int]? = nil,
        liveMode: LiveMode = .sentence,
        sampleRate: Float = 16000
    ) {
        self.language = language
        self.languages = languages
        self.tuning = tuning
        self.promptTokens = promptTokens
        self.liveMode = liveMode
        self.sampleRate = sampleRate
    }
}

/// Per-segment decoder statistics, kept for the eval tool (never logged: has text).
public struct SegmentStat: Codable, Sendable {
    public var text: String
    public var start: Float
    public var end: Float
    public var temperature: Float
    public var avgLogprob: Float
    public var compressionRatio: Float
    public var dropReason: String?
}

/// Result of one batch transcription, with everything the eval tool measures.
public struct TranscriptOutcome: Codable, Sendable {
    /// Raw text before dictionary replacements. Empty when nothing should be typed.
    public var text: String = ""
    public var gatePassed = false
    public var voicedSeconds: Float = 0
    public var longestRunSeconds: Float = 0
    /// Why decoded text was thrown away ("polite", "credit", "rate"), if it was.
    public var dropReason: String?
    public var language: String?
    public var segments: [SegmentStat] = []
    /// Wall time spent inside WhisperKit.
    public var decodeSeconds: Double = 0
    public var decodes = 0

    public init() {}
}

/// Energy and speech-detector evidence for one buffer. The speech detector
/// only runs when a veto needs it, so speech with clear energy costs nothing.
struct SpeechCheck {
    let tuning: TranscriptionTuning
    let energy: VoiceActivity
    let energyPasses: Bool
    private let samples: [Float]
    private var probabilities: SpeechProbabilities?

    init(_ samples: [Float], sampleRate: Float, tuning: TranscriptionTuning, probabilities: SpeechProbabilities? = nil) {
        self.tuning = tuning
        self.samples = tuning.veto ? samples : []
        energy = VoiceActivity(tuning.veto ? samples : [], sampleRate: sampleRate, params: tuning.voiced)
        energyPasses = energy.passes(tuning.voiced)
        self.probabilities = probabilities
    }

    /// Whether the detector heard speech in [start, end). Without a model
    /// (should not happen) it assumes speech, so nothing gets vetoed.
    mutating func heardSpeech(from start: Float = 0, to end: Float? = nil) -> Bool {
        if probabilities == nil {
            guard let detector = SpeechDetector.shared else { return true }
            probabilities = detector.analyze(samples)
        }
        return probabilities!.speechSeconds(threshold: tuning.vetoSpeechThreshold, from: start, to: end)
            >= tuning.vetoMinSpeechSeconds
    }
}

/// Turns audio into text: gate, decode, filter. No UI, no clipboard, so the
/// app and the eval tool run exactly the same code.
public final class Transcriber: @unchecked Sendable {
    private let whisperKit: () -> WhisperKit?

    public init(whisperKit: @escaping () -> WhisperKit?) {
        self.whisperKit = whisperKit
    }

    public var currentWhisperKit: WhisperKit? { whisperKit() }

    /// Dictionary terms as prompt tokens for the loaded model, or nil.
    public func promptTokens(for dictionary: DictionaryManager) -> [Int]? {
        guard let tokenizer = whisperKit()?.tokenizer else { return nil }
        return PromptBuilder.tokens(for: dictionary.allTerms) { tokenizer.encode(text: $0) }
    }

    public enum TranscriberError: Error, LocalizedError {
        case modelNotReady
        public var errorDescription: String? {
            "Whisper model not loaded yet \u{2014} still initializing"
        }
    }

    /// Base decoding options shared by batch and live transcription. When no
    /// language is configured, language detection must be requested explicitly:
    /// WhisperKit's prefill otherwise silently falls back to English.
    public static func makeDecodingOptions(
        language: String?,
        tuning: TranscriptionTuning = .baseline,
        promptTokens: [Int]? = nil
    ) -> DecodingOptions {
        var options = DecodingOptions(language: language, temperature: 0)
        options.detectLanguage = (language == nil)
        options.temperatureFallbackCount = tuning.temperatureFallbackCount
        if tuning.usePrompt, let promptTokens, !promptTokens.isEmpty {
            options.promptTokens = promptTokens
        }
        return options
    }

    // MARK: - Batch

    public func transcribe(_ audio: [Float], settings: TranscriptionSettings) async throws -> TranscriptOutcome {
        guard let wk = whisperKit() else { throw TranscriberError.modelNotReady }
        let tuning = settings.tuning
        var outcome = TranscriptOutcome()

        switch tuning.gate {
        case .peak:
            outcome.gatePassed = AudioGate.shouldTranscribe(audio, sampleRate: settings.sampleRate)
            guard outcome.gatePassed else { return outcome }
            var speech = SpeechCheck(audio, sampleRate: settings.sampleRate, tuning: tuning)
            if tuning.veto {
                outcome.voicedSeconds = speech.energy.voicedSeconds()
                outcome.longestRunSeconds = speech.energy.longestRunSeconds()
                if tuning.vetoBeforeDecode, !speech.energyPasses, !speech.heardSpeech() {
                    outcome.gatePassed = false
                    outcome.dropReason = "nospeech"
                    return outcome
                }
            }
            // Frozen 0.8 decode path (the veto-trim ablation cuts trailing silence first).
            var input = audio
            if tuning.veto, tuning.trailingPadSeconds != nil {
                let tail = VoiceActivity(audio, sampleRate: settings.sampleRate, params: tuning.tailVoiced)
                input = Self.trimmed(audio, activity: tail, settings: settings)
            }
            let options = Self.makeDecodingOptions(language: settings.language, tuning: tuning)
            let start = CFAbsoluteTimeGetCurrent()
            var results = try await wk.transcribe(audioArray: input, decodeOptions: options)
            outcome.decodeSeconds = CFAbsoluteTimeGetCurrent() - start
            outcome.decodes = 1
            if tuning.languageRetry, settings.language == nil, let lang = results.first?.language,
               !settings.languages.isEmpty, !settings.languages.contains(lang)
            {
                // Accented speech detected as another language: keep the
                // first decode unless a decode in an allowed language is
                // more confident.
                var best = (results, Self.meanLogprob(results.flatMap { $0.segments }.map(Self.stat)))
                for allowed in settings.languages {
                    let retryStart = CFAbsoluteTimeGetCurrent()
                    let retry = try await wk.transcribe(
                        audioArray: input,
                        decodeOptions: Self.makeDecodingOptions(language: allowed, tuning: tuning)
                    )
                    outcome.decodeSeconds += CFAbsoluteTimeGetCurrent() - retryStart
                    outcome.decodes += 1
                    let score = Self.meanLogprob(retry.flatMap { $0.segments }.map(Self.stat))
                    if !retry.flatMap({ $0.segments }).isEmpty, score > best.1 { best = (retry, score) }
                }
                results = best.0
            }
            if tuning.vetoRetryEmpty,
               results.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               results.flatMap(\.segments).contains(where: { $0.temperature > 0 }),
               speech.heardSpeech()
            {
                // Every temperature failed and WhisperKit gave up with nothing,
                // although the detector heard speech: sample once more.
                let retryStart = CFAbsoluteTimeGetCurrent()
                let retry = try await wk.transcribe(audioArray: input, decodeOptions: options)
                outcome.decodeSeconds += CFAbsoluteTimeGetCurrent() - retryStart
                outcome.decodes += 1
                if !retry.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { results = retry }
            }
            outcome.language = results.first?.language
            outcome.segments = results.flatMap { $0.segments }.map(Self.stat)
            outcome.text = results.map { $0.text }.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if tuning.veto, tuning.vetoCreditsAlways {
                // A credit or "*thud*" segment never belongs in dictation, but
                // it can trail real speech (a sampled fallback on the last
                // window): drop that segment, not the whole output.
                for i in outcome.segments.indices {
                    if let reason = Self.creditReason(Self.cleanText(outcome.segments[i].text)) {
                        outcome.segments[i].dropReason = reason
                    }
                }
                let dropped = outcome.segments.filter { $0.dropReason != nil }
                if !dropped.isEmpty {
                    outcome.text = outcome.segments.filter { $0.dropReason == nil }
                        .map { Self.cleanText($0.text) }.joined(separator: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if outcome.text.isEmpty { outcome.dropReason = dropped[0].dropReason }
                }
            }
            if tuning.veto, let reason = Self.vetoReason(
                text: outcome.text, segments: outcome.segments, speech: &speech,
                language: outcome.language, allowedLanguages: settings.languages
            ) {
                outcome.dropReason = reason
                outcome.text = ""
            }
            return outcome

        case .voiced:
            let activity = VoiceActivity(audio, sampleRate: settings.sampleRate, params: tuning.voiced)
            outcome.voicedSeconds = activity.voicedSeconds()
            outcome.longestRunSeconds = activity.longestRunSeconds()
            outcome.gatePassed = Float(audio.count) >= AudioGate.minimumDuration * settings.sampleRate
                && activity.passes(tuning.voiced)
            guard outcome.gatePassed else { return outcome }

            let tail = VoiceActivity(audio, sampleRate: settings.sampleRate, params: tuning.tailVoiced)
            let input = Self.trimmed(audio, activity: tail, settings: settings)
            var decoded = try await decode(input, using: wk, settings: settings, language: settings.language)
            if settings.language == nil, let lang = decoded.language,
               !settings.languages.isEmpty, !settings.languages.contains(lang)
            {
                let best = await bestAllowedLanguage(input, using: wk, allowed: settings.languages)
                let retry = try await decode(input, using: wk, settings: settings, language: best)
                decoded = (retry.segments, best, decoded.seconds + retry.seconds)
                outcome.decodes += 1
            }
            outcome.decodes += 1
            outcome.decodeSeconds = decoded.seconds
            outcome.language = decoded.language

            let (stats, text) = Self.filterSegments(decoded.segments, tuning: tuning)
            outcome.segments = stats
            let kept = stats.filter { $0.dropReason == nil }
            outcome.dropReason = Self.outputDropReason(
                text: text,
                voicedSeconds: outcome.voicedSeconds,
                avgLogprob: Self.meanLogprob(kept),
                tuning: tuning
            )
            outcome.text = outcome.dropReason == nil ? text : ""
            return outcome
        }
    }

    // MARK: - Shared helpers (also used by LiveSession)

    /// Audio cut `tuning.trailingPadSeconds` after the last voiced frame.
    ///
    /// WhisperKit never starts decoding in the last `windowClipTime` (1 s) of
    /// the input, so a short clip cut tight would decode to nothing. The cut
    /// audio is followed by that much digital silence. That changes nothing
    /// Whisper hears: it zero-pads every input to 30 s anyway.
    static func trimmed(_ audio: [Float], activity: VoiceActivity, settings: TranscriptionSettings) -> [Float] {
        guard let pad = settings.tuning.trailingPadSeconds, let end = activity.lastVoicedEnd else { return audio }
        let cut = Int((end + pad) * settings.sampleRate)
        guard cut < audio.count else { return audio }
        let guardSamples = Int(DecodingOptions().windowClipTime * settings.sampleRate)
        return Array(audio[..<cut]) + [Float](repeating: 0, count: min(guardSamples, audio.count - cut))
    }

    /// One WhisperKit pass over `samples` with the improved options.
    func decode(
        _ samples: [Float],
        using wk: WhisperKit,
        settings: TranscriptionSettings,
        language: String?,
        clipStart: Float? = nil,
        wordTimestamps: Bool = false
    ) async throws -> (segments: [TranscriptionSegment], language: String?, seconds: Double) {
        var options = Self.makeDecodingOptions(
            language: language, tuning: settings.tuning, promptTokens: settings.promptTokens
        )
        options.skipSpecialTokens = true
        options.wordTimestamps = wordTimestamps
        if let clipStart { options.clipTimestamps = [clipStart] }
        let start = CFAbsoluteTimeGetCurrent()
        let results = try await wk.transcribe(audioArray: samples, decodeOptions: options)
        let seconds = CFAbsoluteTimeGetCurrent() - start
        return (results.flatMap { $0.segments }, language ?? results.first?.language, seconds)
    }

    /// The allowed language Whisper rates most likely for `samples`.
    func bestAllowedLanguage(_ samples: [Float], using wk: WhisperKit, allowed: [String]) async -> String {
        guard let first = allowed.first else { return "en" }
        guard let detection = try? await wk.detectLangauge(audioArray: samples) else { return first }
        return allowed.max { (detection.langProbs[$0] ?? -.infinity) < (detection.langProbs[$1] ?? -.infinity) } ?? first
    }

    /// Post-decode veto (veto tuning): drop decoded text only when the
    /// speech detector heard no speech and the text looks invented.
    ///
    /// Invented-looking: a known hallucination (credit, annotation, polite
    /// closer), mean avg logprob below `vetoLogprob`, any temperature
    /// fallback, or a language outside the user's languages (claps decode
    /// as "Gracias.", silence as "Продолжение следует...").
    static func vetoReason(text: String, segments: [SegmentStat], speech: inout SpeechCheck,
                           language: String? = nil, allowedLanguages: [String] = [],
                           from start: Float = 0, to end: Float? = nil) -> String? {
        let tuning = speech.tuning
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tuning.veto, !trimmed.isEmpty else { return nil }
        if tuning.vetoCreditsAlways, let reason = creditReason(trimmed) { return reason }
        guard tuning.vetoAfterDecode else { return nil }
        let suspicious = HallucinationFilter.containsCredit(trimmed)
            || HallucinationFilter.isOnlyAnnotation(trimmed)
            || HallucinationFilter.isPolitePhrase(trimmed)
            || meanLogprob(segments) < tuning.vetoLogprob
            || segments.contains { $0.temperature > 0 }
            || (language.map { !allowedLanguages.isEmpty && !allowedLanguages.contains($0) } ?? false)
        guard suspicious, !speech.heardSpeech(from: start, to: end) else { return nil }
        return "nospeech"
    }

    /// "credit" or "annotation" when `text` is a subtitle credit or only a
    /// sound annotation, which never belong in dictation.
    static func creditReason(_ text: String) -> String? {
        if HallucinationFilter.containsCredit(text) { return "credit" }
        if HallucinationFilter.isOnlyAnnotation(text) { return "annotation" }
        return nil
    }

    /// Segment text without Whisper's special tokens (`<|en|>`, `<|0.00|>`).
    static func cleanText(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stat(_ s: TranscriptionSegment) -> SegmentStat {
        SegmentStat(
            text: s.text, start: s.start, end: s.end, temperature: s.temperature,
            avgLogprob: s.avgLogprob, compressionRatio: s.compressionRatio, dropReason: nil
        )
    }

    /// Mark segments that needed a temperature fallback and still fail
    /// WhisperKit's own quality thresholds. Returns stats and the kept text.
    static func filterSegments(_ segments: [TranscriptionSegment], tuning: TranscriptionTuning) -> ([SegmentStat], String) {
        var stats = segments.map(stat)
        if tuning.segmentFilter {
            for i in stats.indices where isFailedFallback(stats[i], tuning: tuning) {
                stats[i].dropReason = "fallback"
            }
        }
        let text = stats.filter { $0.dropReason == nil }.map(\.text).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (stats, text)
    }

    static func isFailedFallback(_ s: SegmentStat, tuning: TranscriptionTuning) -> Bool {
        s.temperature > 0 && (s.avgLogprob < tuning.failLogprob || s.compressionRatio > tuning.failCompressionRatio)
    }

    static func meanLogprob(_ stats: [SegmentStat]) -> Float {
        guard !stats.isEmpty else { return 0 }
        return stats.map(\.avgLogprob).reduce(0, +) / Float(stats.count)
    }

    /// Whole-output checks: blocklist and impossible speaking rate.
    static func outputDropReason(text: String, voicedSeconds: Float, avgLogprob: Float, tuning: TranscriptionTuning) -> String? {
        guard !text.isEmpty else { return nil }
        if tuning.maxCharsPerVoicedSecond > 0,
           Float(text.count) > tuning.maxCharsPerVoicedSecond * max(voicedSeconds, 0.5)
        {
            return "rate"
        }
        return HallucinationFilter.dropReason(
            text: text, voicedSeconds: voicedSeconds, avgLogprob: avgLogprob, tuning: tuning
        )
    }
}
