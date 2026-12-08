import Foundation

/// Every knob that changes what text comes out of a recording. `.baseline`
/// freezes the behaviour of ainstype 0.8 (peak gate, WhisperKit defaults) so
/// the eval tool can always compare against it; `.improved` is what ships.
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
    public var politeMinVoicedSeconds: Float = 0.3
    /// Live mode: detect the language once (after this much voiced audio),
    /// then pin it for the rest of the session. nil = detect on every decode.
    public var pinLanguageAfterVoicedSeconds: Float? = nil
    /// Bias decoding with dictionary terms via the initial prompt.
    public var usePrompt = false

    public init(name: String, gate: Gate) {
        self.name = name
        self.gate = gate
    }

    /// Frozen ainstype 0.8 behaviour. Do not change: it is the eval reference.
    public static let baseline = TranscriptionTuning(name: "baseline", gate: .peak)

    /// What ships.
    public static let improved: TranscriptionTuning = {
        var t = TranscriptionTuning(name: "improved", gate: .voiced)
        t.liveRegionGate = true
        t.trailingPadSeconds = 0.3
        t.temperatureFallbackCount = 1
        t.segmentFilter = true
        t.maxCharsPerVoicedSecond = 30
        t.blocklist = true
        t.pinLanguageAfterVoicedSeconds = 1.5
        t.usePrompt = false // Enabled with WhisperKit 1.1.1, which fixed empty output with promptTokens.
        return t
    }()

    public static func named(_ name: String) -> TranscriptionTuning? {
        switch name {
        case "baseline": return .baseline
        case "improved": return .improved
        default: return nil
        }
    }
}
