import Accelerate

/// Energy gate deciding whether captured audio is worth sending to Whisper.
/// Whisper hallucinates text ("Thank you.", "you", …) on silence and near-silence,
/// so buffers with no plausible speech energy are dropped before transcription.
public enum AudioGate {
    /// Buffers shorter than this can't contain a word — treat as accidental taps.
    public static let minimumDuration: Float = 0.3
    /// Peak amplitude below this (~-42 dBFS) is considered silence. Chosen well
    /// under quiet speech (peaks ≳ 0.02) but above a muted/idle mic noise floor.
    public static let silencePeak: Float = 0.0075

    public static func shouldTranscribe(_ samples: [Float], sampleRate: Float) -> Bool {
        guard Float(samples.count) >= minimumDuration * sampleRate else { return false }
        var peak: Float = 0
        vDSP_maxmgv(samples, 1, &peak, vDSP_Length(samples.count))
        return peak >= silencePeak
    }
}
