import Foundation

/// Builds Whisper's initial prompt from the user's dictionary terms, so
/// names and jargon ("Kubernetes", "ainstype") are spelled the way the user
/// writes them.
public enum PromptBuilder {
    /// Upper bound on prompt length. Long prompts cost latency on every decode
    /// and make Whisper more likely to echo the prompt over silence.
    public static let maxTokens = 40

    /// The prompt text: terms joined with commas, names first.
    public static func text(for terms: [String: [String]]) -> String? {
        let all = (terms["names"] ?? []) + (terms["words"] ?? [])
        var seen = Set<String>()
        let unique = all
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard !unique.isEmpty else { return nil }
        return " " + unique.joined(separator: ", ") + "."
    }

    /// Prompt tokens, cut at a term boundary so no term is half included.
    public static func tokens(for terms: [String: [String]], encode: (String) -> [Int]) -> [Int]? {
        let all = (terms["names"] ?? []) + (terms["words"] ?? [])
        var chosen: [String] = []
        var best: [Int]?
        for term in all {
            guard let candidate = text(for: ["words": chosen + [term]]) else { continue }
            let encoded = encode(candidate)
            if encoded.count > maxTokens { break }
            chosen.append(term)
            best = encoded
        }
        return best
    }
}
