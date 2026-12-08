import Foundation

/// Last line of defence against text Whisper invents over non-speech. Its
/// training data was full of subtitles, so on silence or noise it tends to
/// produce subtitle credits and video sign-offs.
public enum HallucinationFilter {
    /// Fragments that are never real dictation: subtitle credits, channel
    /// sign-offs, music markers. Matched case-insensitively anywhere in the
    /// normalized text.
    static let creditFragments: [String] = [
        "untertitel von", "untertitel im auftrag", "untertitelung", "untertitel der amara",
        "amara.org", "amara org", "copyright wdr", "copyright zdf", "swr 20", "zdf 20",
        "funk 20", "ard text", "subtitles by", "subtitled by",
        "thanks for watching", "thank you for watching", "thank you so much for watching",
        "please subscribe", "like and subscribe", "don't forget to subscribe",
        "vielen dank fürs zuschauen", "danke fürs zuschauen", "vielen dank für's zuschauen",
        "danke für's zuschauen", "abonniert den kanal", "♪", "[musik]", "(musik)",
        "[music]", "(music)", "*musik*", "ご視聴ありがとうございました", "字幕",
    ]

    /// Short closers Whisper emits on silence, but which are also things
    /// people really say. Only dropped when they are the whole output and
    /// the audio evidence for them is weak.
    static let politePhrases: Set<String> = [
        "thank you", "thank you very much", "thanks", "thank you so much", "bye", "you",
        "vielen dank", "danke", "danke schön", "dankeschön", "danke sehr", "tschüss",
        "untertitel", "bis zum nächsten mal", "see you next time", "ja", "okay", "so", "hmm",
        "mhm", "ähm",
    ]

    /// Lowercased, letters/digits/spaces only, collapsed whitespace.
    public static func normalize(_ text: String) -> String {
        let lowered = text.lowercased()
        var out = ""
        var lastWasSpace = true
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                out.append(ch)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Whether `text` contains a subtitle credit or sign-off that never
    /// belongs in dictation.
    public static func containsCredit(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return creditFragments.contains { lowered.contains($0) }
    }

    /// Whether `text` consists only of sound annotations like "*Click*",
    /// "[Musik]" or "(coughing)", which Whisper writes for non-speech audio.
    public static func isOnlyAnnotation(_ text: String) -> Bool {
        let stripped = text.replacingOccurrences(
            of: #"\*[^*]*\*|\[[^\]]*\]|\([^)]*\)|♪"#, with: "", options: .regularExpression
        )
        return stripped != text && normalize(stripped).isEmpty
    }

    /// Whether `text` is, in its entirety, a polite closer.
    /// Repeats count too ("Vielen Dank. Vielen Dank.").
    public static func isPolitePhrase(_ text: String) -> Bool {
        let parts = text.split(whereSeparator: { ".!?".contains($0) })
            .map { normalize(String($0)) }
            .filter { !$0.isEmpty }
        return !parts.isEmpty && parts.allSatisfy { politePhrases.contains($0) }
    }

    /// Returns the reason `text` should be dropped, or nil to keep it.
    public static func dropReason(
        text: String,
        voicedSeconds: Float,
        avgLogprob: Float,
        tuning: TranscriptionTuning
    ) -> String? {
        guard tuning.blocklist else { return nil }
        if containsCredit(text) { return "credit" }
        if isOnlyAnnotation(text) { return "annotation" }
        if isPolitePhrase(text),
           avgLogprob < tuning.politeMinLogprob || voicedSeconds < tuning.politeMinVoicedSeconds
        {
            return "polite"
        }
        return nil
    }
}
