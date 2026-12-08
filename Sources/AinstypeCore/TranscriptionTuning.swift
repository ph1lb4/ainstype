import Foundation

/// Every knob that changes what text comes out of a recording. `.baseline`
/// freezes the behaviour of ainstype 0.8 (peak gate, WhisperKit defaults) so
/// the eval tool can always compare against it. `.veto` is what ships: the
/// baseline decode with output only ever dropped, never changed.
/// `.improved` (energy gate, trim, fallback cap, language pinning) cuts
/// hallucination too but loses quiet speech; it stays behind config.
public struct TranscriptionTuning: Codable, Sendable, Equatable {
    public enum Gate: String, Codable, Sendable {
        /// 0.8 behaviour: pass any buffer >= 0.3 s whose peak is >= 0.0075.
        case peak
        /// Frame-based voiced-duration gate (`VoiceActivity`).
        case voiced
    }

    public var name: String
    public var gate: Gate
    public var voiced = VoiceActivity.Params()
    /// Permissive gate for decisions that can lose real words: where to trim
    /// trailing silence and whether audio after the last live confirmation is
    /// worth decoding. Quiet word endings in noise must still count as voiced.
    public var tailVoiced: VoiceActivity.Params = {
        var p = VoiceActivity.Params()
        p.floorMultiplier = 2
        p.minVoicedSeconds = 0.15
        p.minRunSeconds = 0.09
        return p
    }()
    /// Live mode: gate only the audio after the last confirmed point, so a
    /// silent tail is not decoded on its own (the trailing "Thank you." bug).
    public var liveRegionGate = false
    /// Cut trailing non-speech before decoding, keeping this much padding
    /// after the last voiced frame. nil = decode the whole buffer.
    public var trailingPadSeconds: Float? = nil
    /// WhisperKit retries a failed decode at rising temperatures this many
    /// times and returns the last attempt even if it still fails.
    public var temperatureFallbackCount = 5
    /// Drop segments that needed a temperature fallback and still fail
    /// WhisperKit's quality thresholds.
    public var segmentFilter = false
    public var failLogprob: Float = -1.0
    public var failCompressionRatio: Float = 2.4
    /// Drop the whole output when it has more characters per voiced second
    /// than anyone can speak (text invented over noise). 0 = off.
    public var maxCharsPerVoicedSecond: Float = 0
    /// Known Whisper hallucinations (subtitle credits always, polite closers
    /// only when they are the whole output and the evidence is weak).
    public var blocklist = false
    /// Polite closers survive only if the decode was confident (avg logprob
    /// at least this) and at least `politeMinVoicedSeconds` was voiced.
    public var politeMinLogprob: Float = -0.45
    public var politeMinVoicedSeconds: Float = 0
    /// Live mode: detect the language once (after this much voiced audio),
    /// then pin it for the rest of the session. nil = detect on every decode.
    public var pinLanguageAfterVoicedSeconds: Float? = nil
    /// Bias decoding with dictionary terms via the initial prompt.
    public var usePrompt = false

    /// Veto-only filtering on top of the baseline decode (peak gate only).
    /// The text is either exactly what baseline produces or nothing, so it
    /// cannot change words, only drop output. Every veto needs the speech
    /// detector (Silero VAD) to agree that there was no speech.
    public var veto = false
    /// "No speech" = less than this much audio with speech probability >= `vetoSpeechThreshold`.
    public var vetoMinSpeechSeconds: Float = 0.1
    public var vetoSpeechThreshold: Float = 0.5
    /// Skip the decode when the energy gate (`voiced`) also finds nothing.
    public var vetoBeforeDecode = true
    /// After decoding, with no speech detected, drop text that looks
    /// invented (see `Transcriber.vetoReason`).
    public var vetoAfterDecode = true
    public var vetoLogprob: Float = -0.7
    /// Drop subtitle credits and sound annotations even when the detector
    /// heard speech (they are never dictation).
    public var vetoCreditsAlways = true
    /// When every temperature fails and WhisperKit returns nothing although
    /// the speech detector heard speech, decode once more (fallback
    /// sampling is random, so a second try often succeeds).
    public var vetoRetryEmpty = false
    /// When detection lands outside the allowed languages, also decode in
    /// each allowed language and keep whichever decode has the best mean
    /// avg logprob (the first decode included).
    public var languageRetry = false

    public init(name: String, gate: Gate) {
        self.name = name
        self.gate = gate
    }

    /// Frozen ainstype 0.8 behaviour. Do not change: it is the eval reference.
    public static let baseline = TranscriptionTuning(name: "baseline", gate: .peak)

    /// The earlier filtering (config `transcription.tuning = "improved"`).
    public static let improved: TranscriptionTuning = {
        var t = TranscriptionTuning(name: "improved", gate: .voiced)
        t.liveRegionGate = true
        t.trailingPadSeconds = 0.3
        t.temperatureFallbackCount = 1
        t.segmentFilter = true
        t.maxCharsPerVoicedSecond = 0 // Off: real fast speech reached 69 chars per voiced second on dev.
        t.blocklist = true
        t.pinLanguageAfterVoicedSeconds = 3
        // Off: with WhisperKit 1.1.1 the prompt works and cuts WER (5.6% to 5.1%
        // on test), but hallucination on non-speech rose from 1.8% to 13.5%
        // ("Thank you.", "Sigh.", "Applaus") and latency by about 270 ms.
        t.usePrompt = false
        return t
    }()

    /// What ships. Baseline decode plus vetoes: output is baseline text or nothing.
    public static let veto: TranscriptionTuning = {
        var t = TranscriptionTuning(name: "veto", gate: .peak)
        t.veto = true
        return t
    }()

    public static func named(_ name: String) -> TranscriptionTuning? {
        switch name {
        case "baseline": return .baseline
        case "improved": return .improved
        case "improved-prompt":
            // Improved plus the dictionary terms as Whisper prompt.
            var t = TranscriptionTuning.improved
            t.name = name
            t.usePrompt = true
            return t
        case "baseline-repeat":
            // Same as baseline, for measuring run-to-run noise.
            var t = TranscriptionTuning.baseline
            t.name = name
            return t
        case "veto":
            return .veto
        case "veto-lang":
            var t = TranscriptionTuning.veto
            t.name = name
            t.languageRetry = true
            return t
        case "veto-retry":
            var t = TranscriptionTuning.veto
            t.name = name
            t.vetoRetryEmpty = true
            return t
        case "veto-retry-lang":
            var t = TranscriptionTuning.veto
            t.name = name
            t.vetoRetryEmpty = true
            t.languageRetry = true
            return t
        case "veto-trim":
            // Ablation: veto plus trailing-silence trim (batch only).
            var t = TranscriptionTuning.veto
            t.name = name
            t.trailingPadSeconds = 0.3
            return t
        case "veto-pre":
            // Ablation: only the pre-decode veto.
            var t = TranscriptionTuning.veto
            t.name = name
            t.vetoAfterDecode = false
            t.vetoCreditsAlways = false
            return t
        case "veto-post":
            // Ablation: only the post-decode veto.
            var t = TranscriptionTuning.veto
            t.name = name
            t.vetoBeforeDecode = false
            return t
        case "reference":
            // Pseudo-references (Eval/voicememos.py): no filters, temperature 0 only.
            var t = TranscriptionTuning.baseline
            t.name = name
            t.temperatureFallbackCount = 0
            return t
        case "improved-raw":
            // Gate, trim, language and fallback cap only: for calibrating the filters.
            var t = TranscriptionTuning.improved
            t.name = name
            t.segmentFilter = false
            t.blocklist = false
            t.maxCharsPerVoicedSecond = 0
            return t
        case "improved-notrim":
            var t = TranscriptionTuning.named("improved-raw")!
            t.name = name
            t.trailingPadSeconds = nil
            return t
        case "improved-fb5":
            var t = TranscriptionTuning.named("improved-raw")!
            t.name = name
            t.temperatureFallbackCount = 5
            return t
        default: return nil
        }
    }
}
