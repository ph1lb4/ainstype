import Foundation

/// Turns newly-confirmed raw Whisper text into the exact string to type,
/// independent of audio state so it can be unit tested. Handles: dropping the
/// first chunk's leading space, dropping a decode-boundary duplicate word,
/// holding back trailing words that may start a multi-word replacement phrase,
/// applying dictionary replacements, and accumulating the session transcript.
public final class LiveTextAssembler {
    private static let openingOrJoiningPunctuation: Set<Character> = [
        "(", "[", "{", "\u{2018}", "\u{201C}", "-", "\u{2013}", "\u{2014}", "/",
    ]
    private static let attachingPunctuation: Set<Character> = [
        ".", ",", "!", "?", ";", ":", "%", "\u{2026}",
        ")", "]", "}", "'", "\u{2019}", "-", "\u{2013}", "\u{2014}",
    ]

    private let dictionary: DictionaryManager
    private var hasEmitted = false
    /// The last confirmed word (normalized), used to drop an accidental repeat
    /// when a decode boundary re-transcribes the word it was clipped on (the
    /// `correctlycorrectly` / `whichwhich` artifact).
    private var lastWord = ""
    /// Confirmed text withheld from emission because it could be the start of a
    /// multi-word replacement phrase; prepended to the next chunk.
    private var pendingHold = ""
    /// Full text emitted so far (confirmed chunks + final tail), for recovery
    /// via the history window if inserting failed.
    public private(set) var transcript = ""

    public init(dictionary: DictionaryManager) {
        self.dictionary = dictionary
    }

    /// Prepare a newly-confirmed chunk for insertion. Whisper usually prefixes
    /// words/segments with a leading space, but a decode that starts at
    /// `clipTimestamps` is also allowed to return text without one. Normalize the
    /// boundary explicitly so independently decoded chunks can never merge. The
    /// very first output's leading space is dropped so text doesn't start with a
    /// space. Returns nil if nothing is left to emit.
    /// With `flush`, held-back text is emitted too — used for the final tail
    /// when recording stops.
    public func assemble(_ raw: String, flush: Bool = false) -> String? {
        var text = raw
        if !hasEmitted && pendingHold.isEmpty {
            text = String(text.drop { $0 == " " })
        } else {
            text = addMissingBoundarySpace(to: text)
        }
        text = dropDuplicateLeadingWord(text)

        let hasNewText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Nothing new and nothing to flush: leave any held text in place.
        if !hasNewText && !flush { return nil }

        if hasNewText, let last = text.split(separator: " ").last {
            lastWord = Self.normalizeWord(String(last))
        }

        var out = pendingHold + (hasNewText ? text : "")
        pendingHold = ""
        if !flush {
            let (emit, hold) = dictionary.holdbackSplit(out)
            pendingHold = hold
            out = emit
        }
        guard !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        hasEmitted = true
        let replaced = dictionary.applyReplacements(out)
        transcript += replaced
        return replaced
    }

    /// Emit whatever is held back without new input — used when a session ends
    /// on an error path so held words are not silently dropped.
    public func flushPending() -> String? {
        assemble("", flush: true)
    }

    /// Add the separator that Whisper sometimes omits at the start of a clipped
    /// decode. Closing punctuation and contraction suffixes intentionally remain
    /// attached to the preceding word.
    private func addMissingBoundarySpace(to text: String) -> String {
        guard let first = text.first, !first.isWhitespace else { return text }

        let previous = pendingHold.last ?? transcript.last
        guard let previous, !previous.isWhitespace else { return text }

        guard !Self.openingOrJoiningPunctuation.contains(previous),
              !Self.attachingPunctuation.contains(first)
        else { return text }
        return " " + text
    }

    /// If `text`'s first word repeats `lastWord`, remove it (keeping the space
    /// that precedes the following word so separation is preserved).
    private func dropDuplicateLeadingWord(_ text: String) -> String {
        guard !lastWord.isEmpty else { return text }
        let afterSpaces = text.drop { $0 == " " }
        let firstWord = afterSpaces.prefix { $0 != " " }
        guard Self.normalizeWord(String(firstWord)) == lastWord else { return text }
        return String(afterSpaces.dropFirst(firstWord.count))
    }

    /// Lowercased, with surrounding punctuation stripped, for comparing words
    /// regardless of trailing periods/commas Whisper may attach.
    private static func normalizeWord(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).lowercased()
    }
}
