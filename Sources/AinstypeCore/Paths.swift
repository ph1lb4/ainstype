import Foundation

/// Shared locations, used by the app and the eval tool.
public enum AinstypePaths {
    public static let configDir: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/ainstype")
}

/// Granularity at which live transcription commits text to the focused app.
/// `sentence` waits for a whole segment/phrase (smoother, appears in natural
/// chunks); `word` commits each word as it's confirmed (snappier first output,
/// but types in rapid bursts).
public enum LiveMode: String, Sendable {
    case sentence
    case word
}
