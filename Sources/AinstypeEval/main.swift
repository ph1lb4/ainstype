import AinstypeCore
import AVFoundation
import Foundation
import WhisperKit

// ainstype-eval: offline transcription quality eval. See Eval/README.md.
//
//   ainstype-eval run --variants baseline,improved --modes batch,live --out Eval/results/raw/x.jsonl
//   ainstype-eval record --category de
//
// Results contain transcripts, so they stay in the gitignored results/raw/.

// MARK: - Arguments

struct Args {
    var command = ""
    var values: [String: String] = [:]

    init(_ argv: [String]) {
        var it = argv.dropFirst().makeIterator()
        command = it.next() ?? "help"
        while let arg = it.next() {
            guard arg.hasPrefix("--") else { continue }
            values[String(arg.dropFirst(2))] = it.next() ?? ""
        }
    }

    subscript(_ key: String) -> String? { values[key] }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func eprint(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

let evalRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Eval")
let dataRoot = evalRoot.appendingPathComponent("data")

// MARK: - Manifest

struct Clip: Codable {
    var id: String
    var path: String
    var category: String
    var lang: String
    var reference: String
    var source: String
}

/// Stable dev/test split by ID (FNV-1a), identical to Eval/report.py.
/// Voice memo clips split by memo, 50/50, so utterances of one recording
/// never land on both sides.
func split(of id: String) -> String {
    func fnv(_ s: Substring) -> UInt32 {
        var hash: UInt32 = 2_166_136_261
        for byte in s.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return hash
    }
    if id.hasPrefix("vm-"), let dash = id.lastIndex(of: "-") {
        return fnv(id[..<dash]) % 10 < 5 ? "dev" : "test"
    }
    return fnv(id[...]) % 10 < 4 ? "dev" : "test"
}

func loadManifest(_ path: String) -> [Clip] {
    var clips: [Clip] = []
    if let text = try? String(contentsOfFile: path, encoding: .utf8) {
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let clip = try? JSONDecoder().decode(Clip.self, from: Data(line.utf8)) else {
                fail("Bad manifest line: \(line.prefix(80))")
            }
            clips.append(clip)
        }
    }
    clips += userClips()
    return clips
}

/// Drop-in clips: Eval/data/user/<category>/<name>.wav with <name>.txt as the
/// reference. user/nonspeech/ clips are expected to produce no text.
func userClips() -> [Clip] {
    let userDir = dataRoot.appendingPathComponent("user")
    guard let categories = try? FileManager.default.contentsOfDirectory(atPath: userDir.path) else { return [] }
    var clips: [Clip] = []
    for category in categories.sorted() {
        let dir = userDir.appendingPathComponent(category)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { continue }
        for file in files.sorted() where file.hasSuffix(".wav") {
            let name = String(file.dropLast(4))
            let refURL = dir.appendingPathComponent(name + ".txt")
            let reference = (try? String(contentsOf: refURL, encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lang = ["de", "en"].contains(category) ? category : (category == "nonspeech" ? "" : "mixed")
            clips.append(Clip(
                id: "user-\(category)-\(name)",
                path: "user/\(category)/\(file)",
                category: category == "nonspeech" ? "user_nonspeech" : "user_\(category)",
                lang: lang,
                reference: category == "nonspeech" ? "" : reference,
                source: "user"
            ))
        }
    }
    return clips
}

// MARK: - Results

struct Row: Codable {
    var id: String
    var category: String
    var lang: String
    var split: String
    var source: String
    var variant: String
    var mode: String
    var reference: String
    var hypothesis: String
    var audioSeconds: Double
    var gatePassed: Bool
    var voicedSeconds: Float
    var dropReason: String?
    var language: String?
    var decodes: Int
    var decodeSeconds: Double
    /// Batch: release to text. Live: release to final text (incl. in-flight decode).
    var latencySeconds: Double
    /// Live only: simulated time from press to the first typed text.
    var firstTextSeconds: Double?
    var fallbackSegments: Int
    var segments: [SegmentStat]?
    var model: String
    var gitSHA: String
}

func gitSHA() -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    p.arguments = ["rev-parse", "--short", "HEAD"]
    let pipe = Pipe()
    p.standardOutput = pipe
    try? p.run()
    p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
}

// MARK: - Runner

func loadWhisperKit(model: String, modelDir: String?) async throws -> WhisperKit {
    let base = modelDir ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents/huggingface/models/argmaxinc/whisperkit-coreml").path
    let folder = (base as NSString).appendingPathComponent(model)
    guard FileManager.default.fileExists(atPath: folder) else { fail("Model not found at \(folder)") }
    // Same compute units as the app once its ANE phase is done.
    return try await WhisperKit(
        modelFolder: folder,
        computeOptions: ModelComputeOptions(),
        verbose: false,
        logLevel: .none,
        prewarm: false,
        load: true,
        download: false
    )
}

func runEval(_ args: Args) async throws {
    let manifestPath = args["manifest"] ?? evalRoot.appendingPathComponent("manifest.jsonl").path
    let variants = (args["variants"] ?? "baseline,improved").split(separator: ",").map(String.init)
    let modes = (args["modes"] ?? "batch,live").split(separator: ",").map(String.init)
    let model = args["model"] ?? "openai_whisper-large-v3-v20240930_turbo_632MB"
    let splitFilter = args["split"] ?? "all"
    let categories = args["categories"].map { Set($0.split(separator: ",").map(String.init)) }
    let liveCategories = args["live-categories"].map { Set($0.split(separator: ",").map(String.init)) }
    let liveMaxSeconds = args["live-max-seconds"].flatMap(Double.init) ?? .infinity
    let liveSources = args["live-sources"].map { $0.split(separator: ",").map(String.init) }
    let limit = args["limit"].flatMap(Int.init)
    let outPath = args["out"] ?? evalRoot.appendingPathComponent("results/raw/run.jsonl").path
    let languages = (args["languages"] ?? "de,en").split(separator: ",").map(String.init)
    let liveMode = LiveMode(rawValue: args["live-mode"] ?? "sentence") ?? .sentence

    var clips = loadManifest(manifestPath)
    if splitFilter != "all" { clips = clips.filter { split(of: $0.id) == splitFilter } }
    if let categories { clips = clips.filter { categories.contains($0.category) } }
    if let limit { clips = Array(clips.prefix(limit)) }
    let tunings = variants.map { name -> TranscriptionTuning in
        guard let t = TranscriptionTuning.named(name) else { fail("Unknown variant \(name)") }
        return t
    }

    eprint("Loading \(model)…")
    let wk = try await loadWhisperKit(model: model, modelDir: args["model-dir"])
    let transcriber = Transcriber { wk }
    let dictionary = DictionaryManager(path: evalRoot.appendingPathComponent("dictionary.toml"))
    let tokens = transcriber.promptTokens(for: dictionary)
    let sha = gitSHA()

    try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: outPath).deletingLastPathComponent(), withIntermediateDirectories: true
    )
    FileManager.default.createFile(atPath: outPath, contents: nil)
    let out = try FileHandle(forWritingTo: URL(fileURLWithPath: outPath))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

    func settings(_ tuning: TranscriptionTuning) -> TranscriptionSettings {
        // Baseline is 0.8: no language restriction (the app had none).
        TranscriptionSettings(
            language: nil,
            languages: tuning == .baseline ? [] : languages,
            tuning: tuning,
            promptTokens: tokens,
            liveMode: liveMode,
            sampleRate: 16000
        )
    }

    // Warm-up: three decodes, discarded.
    if let warm = clips.first(where: { !$0.reference.isEmpty }) {
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: dataRoot.appendingPathComponent(warm.path).path)
        for _ in 0..<3 { _ = try await transcriber.transcribe(audio, settings: settings(.baseline)) }
    }

    let started = Date()
    for (index, clip) in clips.enumerated() {
        let audio: [Float]
        do {
            audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: dataRoot.appendingPathComponent(clip.path).path)
        } catch {
            eprint("Skipping \(clip.id): \(error)")
            continue
        }
        let audioSeconds = Double(audio.count) / 16000
        for mode in modes {
            if mode == "live", let liveCategories, !liveCategories.contains(clip.category) { continue }
            if mode == "live", audioSeconds > liveMaxSeconds { continue }
            if mode == "live", let liveSources, !liveSources.contains(where: { clip.source == $0 || clip.source.hasPrefix($0 + ":") }) { continue }
            // Interleave variants per clip so drift (thermal, caches) hits all equally.
            for tuning in tunings {
                var row = Row(
                    id: clip.id, category: clip.category, lang: clip.lang, split: split(of: clip.id),
                    source: clip.source, variant: tuning.name, mode: mode, reference: clip.reference,
                    hypothesis: "", audioSeconds: audioSeconds, gatePassed: false, voicedSeconds: 0,
                    dropReason: nil, language: nil, decodes: 0, decodeSeconds: 0, latencySeconds: 0,
                    firstTextSeconds: nil, fallbackSegments: 0, segments: nil, model: model, gitSHA: sha
                )
                let s = settings(tuning)
                if mode == "batch" {
                    let start = CFAbsoluteTimeGetCurrent()
                    let outcome = try await transcriber.transcribe(audio, settings: s)
                    row.latencySeconds = CFAbsoluteTimeGetCurrent() - start
                    row.hypothesis = dictionary.applyReplacements(outcome.text)
                    row.gatePassed = outcome.gatePassed
                    row.voicedSeconds = outcome.voicedSeconds
                    row.dropReason = outcome.dropReason
                    row.language = outcome.language
                    row.decodes = outcome.decodes
                    row.decodeSeconds = outcome.decodeSeconds
                    row.fallbackSegments = outcome.segments.filter { $0.temperature > 0 }.count
                    row.segments = outcome.segments
                } else {
                    try await simulateLive(audio: audio, transcriber: transcriber, settings: s, dictionary: dictionary, row: &row)
                }
                out.write(try encoder.encode(row))
                out.write("\n".data(using: .utf8)!)
            }
        }
        if index % 10 == 0 {
            let elapsed = Int(Date().timeIntervalSince(started))
            eprint("[\(index + 1)/\(clips.count)] \(elapsed)s")
        }
    }
    try out.close()
    eprint("Wrote \(outPath)")
}

/// Replays the app's live loop in real time: sleep 1 s, ingest the buffer
/// captured so far (blocking for the decode), repeat; on release wait for an
/// in-flight decode, then finish().
func simulateLive(
    audio: [Float], transcriber: Transcriber, settings: TranscriptionSettings,
    dictionary: DictionaryManager, row: inout Row
) async throws {
    let session = LiveSession(transcriber: transcriber, settings: settings, dictionary: dictionary)
    let duration = Double(audio.count) / 16000
    var t = 0.0
    var firstText: Double?
    while true {
        // The app sleeps 1 s, then decodes the buffer so far (blocking).
        let wake = t + 1.0
        if wake >= duration { break }
        t = wake
        let samples = Array(audio[..<Int(t * 16000)])
        let start = CFAbsoluteTimeGetCurrent()
        let chunk = try await session.ingest(samples)
        t += CFAbsoluteTimeGetCurrent() - start
        if let chunk, !chunk.isEmpty, firstText == nil { firstText = t }
    }
    // Released at `duration`; if a decode was still running we wait for it.
    let inFlight = max(0, t - duration)
    let start = CFAbsoluteTimeGetCurrent()
    let tail = try await session.finish(audio)
    let finishSeconds = CFAbsoluteTimeGetCurrent() - start
    if let tail, !tail.isEmpty, firstText == nil { firstText = max(t, duration) + finishSeconds }
    row.latencySeconds = inFlight + finishSeconds
    row.firstTextSeconds = firstText
    row.hypothesis = session.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    row.gatePassed = session.decodeCount > 0
    row.dropReason = session.lastDropReason
    row.language = session.pinnedLanguage
    row.decodes = session.decodeCount
    row.decodeSeconds = session.decodeSeconds
}

// MARK: - Gate calibration

/// Voiced-duration statistics for a grid of gate parameters, per clip, so
/// thresholds can be tuned on the dev split without running the model.
func vadStats(_ args: Args) throws {
    let clips = loadManifest(args["manifest"] ?? evalRoot.appendingPathComponent("manifest.jsonl").path)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    for clip in clips {
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: dataRoot.appendingPathComponent(clip.path).path)
        var grid: [String: [Float]] = [:]
        for multiplier: Float in [2, 3, 4, 6] {
            for floor: Float in [0.002, 0.004, 0.006, 0.01] {
                var p = VoiceActivity.Params()
                p.floorMultiplier = multiplier
                p.absoluteFloor = floor
                let a = VoiceActivity(audio, sampleRate: 16000, params: p)
                grid["\(multiplier)/\(floor)"] = [a.voicedSeconds(), a.longestRunSeconds()]
            }
        }
        let row: [String: AnyCodable] = [
            "id": .s(clip.id), "category": .s(clip.category), "source": .s(clip.source),
            "seconds": .f(Float(audio.count) / 16000), "peakGate": .b(AudioGate.shouldTranscribe(audio, sampleRate: 16000)),
            "grid": .g(grid),
        ]
        print(String(data: try encoder.encode(row), encoding: .utf8)!)
    }
}

enum AnyCodable: Encodable {
    case s(String), f(Float), b(Bool), g([String: [Float]]), a([Float])
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .s(let v): try c.encode(v)
        case .f(let v): try c.encode(v)
        case .b(let v): try c.encode(v)
        case .g(let v): try c.encode(v)
        case .a(let v): try c.encode(v)
        }
    }
}

/// Per clip: energy gate and Silero speech stats, so veto thresholds can be
/// tuned offline against existing decodes.
func speechStats(_ args: Args) throws {
    let clips = loadManifest(args["manifest"] ?? evalRoot.appendingPathComponent("manifest.jsonl").path)
    guard let detector = SpeechDetector.shared else { fail("Speech detector model not found") }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var vadTime = 0.0, audioTime = 0.0
    for clip in clips {
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: dataRoot.appendingPathComponent(clip.path).path)
        let energy = VoiceActivity(audio, sampleRate: 16000, params: VoiceActivity.Params())
        let start = CFAbsoluteTimeGetCurrent()
        let speech = detector.analyze(audio)
        vadTime += CFAbsoluteTimeGetCurrent() - start
        audioTime += Double(audio.count) / 16000
        let row: [String: AnyCodable] = [
            "id": .s(clip.id), "category": .s(clip.category), "source": .s(clip.source),
            "seconds": .f(Float(audio.count) / 16000),
            "peakGate": .b(AudioGate.shouldTranscribe(audio, sampleRate: 16000)),
            "energyGate": .b(energy.passes(VoiceActivity.Params())),
            "probs": .a(speech.probabilities.map { ($0 * 1000).rounded() / 1000 }),
        ]
        print(String(data: try encoder.encode(row), encoding: .utf8)!)
    }
    eprint(String(format: "VAD %.2f s for %.0f s of audio", vadTime, audioTime))
}

// MARK: - Baseline check

/// Runs the frozen 0.8 code (Legacy.swift) and `.baseline` side by side on
/// the same clips; any difference in output means the baseline drifted.
func verifyBaseline(_ args: Args) async throws {
    var clips = loadManifest(args["manifest"] ?? evalRoot.appendingPathComponent("manifest.jsonl").path)
    let step = max(1, clips.count / (args["limit"].flatMap(Int.init) ?? 40))
    clips = stride(from: 0, to: clips.count, by: step).map { clips[$0] }
    let wk = try await loadWhisperKit(model: args["model"] ?? "openai_whisper-large-v3-v20240930_turbo_632MB", modelDir: args["model-dir"])
    let transcriber = Transcriber { wk }
    let dictionary = DictionaryManager(path: evalRoot.appendingPathComponent("dictionary.toml"))
    let settings = TranscriptionSettings(tuning: .baseline, sampleRate: 16000)
    // Live: same buffers fed to both sessions.
    func legacyLive(_ audio: [Float]) async throws -> String {
        let old = LegacyLiveSession(wk: wk, language: nil, liveMode: .sentence, dictionary: dictionary)
        var t = 1.0
        while t < Double(audio.count) / 16000 {
            _ = try await old.ingest(Array(audio[..<Int(t * 16000)]))
            t += 1.5
        }
        _ = try await old.finish(audio)
        return old.transcript
    }
    func currentLive(_ audio: [Float]) async throws -> String {
        let new = LiveSession(transcriber: transcriber, settings: settings, dictionary: dictionary)
        var t = 1.0
        while t < Double(audio.count) / 16000 {
            _ = try await new.ingest(Array(audio[..<Int(t * 16000)]))
            t += 1.5
        }
        _ = try await new.finish(audio)
        return new.transcript
    }
    var mismatches = 0, noisy = 0
    for clip in clips {
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: dataRoot.appendingPathComponent(clip.path).path)
        let legacy = try await legacyBatch(audio, wk: wk, language: nil)
        let current = try await transcriber.transcribe(audio, settings: settings).text
        let oldLive = try await legacyLive(audio)
        let newLive = try await currentLive(audio)
        let batchOK = legacy == current, liveOK = oldLive == newLive
        if batchOK && liveOK {
            print("same \(clip.id)")
            continue
        }
        // Temperature fallback samples with an unseeded RNG, so a decode that
        // falls back can differ between two runs of the same code. If the
        // frozen code disagrees with itself too, the diff is sampling noise.
        let legacyAgain = batchOK ? legacy : try await legacyBatch(audio, wk: wk, language: nil)
        let oldLiveAgain = liveOK ? oldLive : try await legacyLive(audio)
        let sampling = (batchOK || legacyAgain != legacy) && (liveOK || oldLiveAgain != oldLive)
        if sampling { noisy += 1 } else { mismatches += 1 }
        print("\(sampling ? "noise" : "DIFF") \(clip.id)\(batchOK ? "" : " batch")\(liveOK ? "" : " live")")
    }
    print("\(clips.count - mismatches - noisy)/\(clips.count) clips identical, \(noisy) differ only by sampling noise (the 0.8 code also disagrees with itself), \(mismatches) real differences")
}

// MARK: - Record

let recordPrompts: [String: [String]] = [
    "de": [
        "Ich schicke dir die Unterlagen morgen früh per Mail.",
        "Kannst du bitte den Termin am Donnerstag auf vierzehn Uhr verschieben?",
        "Das Meeting hat länger gedauert, ich melde mich gleich bei dir.",
        "Wir sollten die Preise für das nächste Quartal noch einmal durchgehen.",
        "Bitte denk daran, die Rechnung bis Freitag zu bezahlen.",
    ],
    "en": [
        "I will send you the documents tomorrow morning.",
        "Could you move the meeting on Thursday to two o'clock?",
        "The build failed again, let me check the logs first.",
        "Please review the pull request before lunch.",
        "Thanks for the quick reply, that helps a lot.",
    ],
    "mixed": [
        "Kannst du den Pull Request reviewen, bevor wir deployen?",
        "Der Build auf GitHub ist rot, ich schau mir die Logs an.",
        "Ich hab das Feature Flag im Backend aktiviert.",
        "Das Onboarding braucht noch ein paar Screenshots für den App Store.",
        "Lass uns im Standup kurz über das Release sprechen.",
    ],
    "short": ["Ja.", "Nein.", "Okay.", "Danke.", "Vielen Dank.", "Thank you.", "Genau.", "Passt."],
    "nonspeech": [
        "Stay silent.", "Type on the keyboard, do not speak.", "Breathe normally, do not speak.",
        "Click the mouse a few times.", "Just tap the hotkey briefly.", "Let the room or music play.",
    ],
]

func runRecord(_ args: Args) throws {
    guard let category = args["category"], let prompts = recordPrompts[category] else {
        fail("Usage: ainstype-eval record --category de|en|mixed|short|nonspeech [--count N]")
    }
    let count = args["count"].flatMap(Int.init) ?? prompts.count
    let dir = dataRoot.appendingPathComponent("user/\(category)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let recorder = AudioRecorder(sampleRate: 16000)
    if let device = args["device"] { recorder.inputDevice = InputDeviceSelection(configValue: device) }
    print("Recording \(count) \(category) clips into \(dir.path)")
    print("For each clip: press Enter to start, do what it says, press Enter to stop. Type s + Enter to skip.\n")
    for i in 0..<count {
        let prompt = prompts[i % prompts.count]
        print("[\(i + 1)/\(count)] \(category == "nonspeech" ? "Do this" : "Read this"): \(prompt)")
        print("  Enter = start", terminator: " ")
        if readLine() == "s" { continue }
        try recorder.start()
        print("  Recording\u{2026} Enter = stop", terminator: " ")
        _ = readLine()
        let samples = recorder.stop()
        let name = "\(Int(Date().timeIntervalSince1970))-\(i)"
        try writeWAV(samples, to: dir.appendingPathComponent(name + ".wav"))
        let reference = category == "nonspeech" ? "" : prompt
        try reference.write(to: dir.appendingPathComponent(name + ".txt"), atomically: true, encoding: .utf8)
        print(String(format: "  Saved %.1f s as %@.wav (edit %@.txt if you said something else)\n",
                     Double(samples.count) / 16000, name, name))
    }
}

/// 16 kHz mono 16-bit PCM WAV.
func writeWAV(_ samples: [Float], to url: URL) throws {
    var data = Data()
    func append<T>(_ value: T) { withUnsafeBytes(of: value) { data.append(contentsOf: $0) } }
    let byteCount = UInt32(samples.count * 2)
    data.append("RIFF".data(using: .ascii)!); append(UInt32(36 + byteCount).littleEndian)
    data.append("WAVEfmt ".data(using: .ascii)!); append(UInt32(16).littleEndian)
    append(UInt16(1).littleEndian); append(UInt16(1).littleEndian)
    append(UInt32(16000).littleEndian); append(UInt32(32000).littleEndian)
    append(UInt16(2).littleEndian); append(UInt16(16).littleEndian)
    data.append("data".data(using: .ascii)!); append(byteCount.littleEndian)
    for s in samples { append(Int16(max(-1, min(1, s)) * 32767).littleEndian) }
    try data.write(to: url)
}

// MARK: - Main

let args = Args(CommandLine.arguments)
switch args.command {
case "run":
    do { try await runEval(args) } catch { fail("Eval failed: \(error)") }
case "vad-stats":
    do { try vadStats(args) } catch { fail("vad-stats failed: \(error)") }
case "speech-stats":
    do { try speechStats(args) } catch { fail("speech-stats failed: \(error)") }
case "verify-baseline":
    do { try await verifyBaseline(args) } catch { fail("Verify failed: \(error)") }
case "record":
    do { try runRecord(args) } catch { fail("Recording failed: \(error)") }
default:
    print("""
    ainstype-eval run [--variants baseline,improved] [--modes batch,live] [--split dev|test|all]
                      [--categories a,b] [--live-categories a,b] [--live-sources fleurs,tts] [--live-max-seconds 12] [--model NAME] [--model-dir DIR]
                      [--languages de,en] [--limit N] [--out Eval/results/raw/run.jsonl]
    ainstype-eval record --category de|en|mixed|short|nonspeech [--count N] [--device builtin]
    Run from the repository root.
    """)
}
