// Transcribes clips with Apple's on-device speech recognition
// (SpeechAnalyzer + SpeechTranscriber, macOS 26+). Second, independent
// pseudo-reference for the voice memo set (see Eval/voicememos.py).
// Audio never leaves the machine; only the language model assets are
// downloaded once by the system.
//
//   swift Eval/apple_transcribe.swift <input.tsv: id, wav path, locale> <out.jsonl>
import AVFoundation
import Foundation
import Speech

@available(macOS 26.0, *)
func transcribe(_ url: URL, locale: Locale) async throws -> String {
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    let analyzer = SpeechAnalyzer(modules: [transcriber])
    let file = try AVAudioFile(forReading: url)
    let collect = Task {
        var text = ""
        for try await result in transcriber.results where result.isFinal {
            text += String(result.text.characters)
        }
        return text
    }
    if let last = try await analyzer.analyzeSequence(from: file) {
        try await analyzer.finalizeAndFinish(through: last)
    } else {
        await analyzer.cancelAndFinishNow()
    }
    return try await collect.value.trimmingCharacters(in: .whitespacesAndNewlines)
}

@available(macOS 26.0, *)
func prepare(_ identifier: String) async throws -> Locale {
    guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: identifier)) else {
        throw NSError(domain: "apple_transcribe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unsupported locale \(identifier)"])
    }
    let probe = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [])
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
        try await request.downloadAndInstall()
    }
    return locale
}

guard #available(macOS 26.0, *) else {
    FileHandle.standardError.write("Needs macOS 26 (SpeechAnalyzer)\n".data(using: .utf8)!)
    exit(1)
}
let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: apple_transcribe.swift input.tsv out.jsonl\n".data(using: .utf8)!)
    exit(2)
}
let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Eval/data")
let lines = try String(contentsOfFile: args[1], encoding: .utf8).split(separator: "\n").map { $0.split(separator: "\t").map(String.init) }
FileManager.default.createFile(atPath: args[2], contents: nil)
let out = try FileHandle(forWritingTo: URL(fileURLWithPath: args[2]))
var locales: [String: Locale] = [:]
let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
struct Row: Encodable { var id: String; var lang: String; var text: String; var error: String? }
for (i, cols) in lines.enumerated() where cols.count >= 3 {
    let (id, path, localeID) = (cols[0], cols[1], cols[2])
    var row = Row(id: id, lang: String(localeID.prefix(2)), text: "", error: nil)
    do {
        if locales[localeID] == nil { locales[localeID] = try await prepare(localeID) }
        row.text = try await transcribe(base.appendingPathComponent(path), locale: locales[localeID]!)
    } catch {
        row.error = "\(error)"
    }
    out.write(try encoder.encode(row))
    out.write("\n".data(using: .utf8)!)
    if i % 20 == 0 { FileHandle.standardError.write("[\(i + 1)/\(lines.count)]\n".data(using: .utf8)!) }
}
try out.close()
