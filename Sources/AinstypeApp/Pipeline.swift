import CoreML
import Foundation
import os
import WhisperKit
import AinstypeCore

/// Disambiguate from `os.Logger`.
typealias Logger = AinstypeCore.Logger

/// Orchestrates the full pipeline: transcribe → dictionary → insert.
class Pipeline {
    private let config: Config
    fileprivate let whisperKitBox = OSAllocatedUnfairLock<WhisperKit?>(initialState: nil)
    let dictionary: DictionaryManager
    let history = TranscriptionHistory()
    private(set) lazy var transcriber = Transcriber { [whisperKitBox] in whisperKitBox.withLock { $0 } }

    /// Whether a model is available (bundled in app or previously downloaded).
    var hasCachedModel: Bool {
        bundledModelPath != nil || ModelState.load(expectedModel: config.transcription.model) != nil
    }

    /// Path to model bundled inside the .app bundle (Contents/Resources/Models/<model>).
    private var bundledModelPath: String? {
        guard let resourcePath = Bundle.main.resourcePath else { return nil }
        let path = (resourcePath as NSString).appendingPathComponent("Models/\(config.transcription.model)")
        for file in ModelState.requiredModelFiles {
            if !FileManager.default.fileExists(atPath: (path as NSString).appendingPathComponent(file)) {
                return nil
            }
        }
        return path
    }

    init(config: Config) {
        self.config = config
        self.dictionary = DictionaryManager()
    }

    /// Two-phase model init.
    ///   Phase 1: fast GPU-only load (no ANE compilation). User can record as soon as this finishes.
    ///   Phase 2: background load with ANE compute units; swaps in for faster inference once ready.
    func warmUp(
        progress: @escaping (Double) -> Void,
        status: @escaping (String) -> Void
    ) async {
        let model = config.transcription.model
        // Load the speech detector now, not on the first dictation.
        Task.detached(priority: .utility) { _ = SpeechDetector.shared }

        do {
            let modelPath: String
            let cached = ModelState.load(expectedModel: model)

            var aneSpecialized = cached?.aneSpecialized == true
            let bundlePath = Bundle.main.bundlePath + "/"

            // Resolve model path: cached outside the app > bundled (copied out) > download.
            // A bundled model is copied out of the app once, so an auto-update to the
            // slim build (no model inside) keeps working without a new download.
            if let cached, !cached.modelPath.hasPrefix(bundlePath) {
                modelPath = cached.modelPath
                log("Using cached model at \(modelPath)")
            } else if let bundled = bundledModelPath {
                if let copied = await Self.copyModelOutOfBundle(bundled, model: model) {
                    modelPath = copied
                    aneSpecialized = false
                    ModelState.save(modelPath: modelPath, model: model, aneSpecialized: false)
                    log("Copied bundled model to \(modelPath)")
                } else {
                    modelPath = bundled
                    log("Using bundled model at \(modelPath)")
                }
            } else if let cached {
                modelPath = cached.modelPath
                log("Using cached model at \(modelPath)")
            } else {
                // No bundled model and no cache — download
                log("Downloading model: \(model) (~616MB, one-time)...")
                status("Downloading model…")

                let modelFolder = try await downloadModel(model, progress: progress)
                modelPath = modelFolder.path
                ModelState.save(modelPath: modelPath, model: model, aneSpecialized: false)
                log("Model downloaded and cached")
            }

            // Phase 1: fast GPU-only load. Skips ANE specialization (which can take minutes
            // on first launch and a few seconds on warm launches).
            status("Loading model…")
            let phase1Start = CFAbsoluteTimeGetCurrent()
            log("Phase 1: GPU-only model load...")

            // WhisperKit 1.0 removed the separate prefill model (and its
            // prefillCompute option).
            let gpuOptions = ModelComputeOptions(
                melCompute: .cpuAndGPU,
                audioEncoderCompute: .cpuAndGPU,
                textDecoderCompute: .cpuAndGPU
            )

            // Split prewarm and loadModels so the caller's prewarmHook can run
            // concurrently with the final load step (audio engine warmup, etc.).
            let gpuWK = try await WhisperKit(
                modelFolder: modelPath,
                computeOptions: gpuOptions,
                verbose: config.verbose,
                prewarm: true,
                load: false,
                download: false
            )

            try await gpuWK.loadModels()

            whisperKitBox.withLock { $0 = gpuWK }

            let phase1Elapsed = CFAbsoluteTimeGetCurrent() - phase1Start
            log(String(format: "Phase 1 ready in %.1fs — GPU inference active", phase1Elapsed))
            status("ready")

            // Phase 2: upgrade to ANE in the background. First-time ANE specialization is
            // expensive but cached by CoreML in ~/Library/Caches/com.apple.e5rt.e5bundlecache;
            // subsequent launches just reuse the cached compilation.
            let needsSpecialization = !aneSpecialized
            Task.detached(priority: .utility) { [weak self] in
                await self?.upgradeToANE(modelPath: modelPath, isFirstTime: needsSpecialization)
            }
        } catch {
            log("ERROR: Failed to initialize WhisperKit: \(error)")
            status("error")
        }
    }

    /// Copies a bundled model to ~/Library/Application Support/ainstype/Models.
    /// On APFS this is a clone, so it is instant and takes no extra space.
    /// Returns nil on failure, so the caller falls back to the bundled copy.
    private static func copyModelOutOfBundle(_ source: String, model: String) async -> String? {
        await Task.detached(priority: .userInitiated) { () -> String? in
            let fm = FileManager.default
            guard let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
            let modelsDir = support.appendingPathComponent("ainstype/Models", isDirectory: true)
            let dest = modelsDir.appendingPathComponent(model, isDirectory: true)
            let temp = modelsDir.appendingPathComponent(".\(model).partial", isDirectory: true)
            do {
                try fm.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                try? fm.removeItem(at: temp)
                try fm.copyItem(at: URL(fileURLWithPath: source), to: temp)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: temp, to: dest)
                return dest.path
            } catch {
                try? fm.removeItem(at: temp)
                Logger.log("Could not copy bundled model out of the app: \(error)")
                return nil
            }
        }.value
    }

    /// Fail the download if no progress is reported for this long (stalled connection).
    private static let downloadStallTimeout: TimeInterval = 90

    /// Download the model, racing it against a stall watchdog: if `progressCallback`
    /// goes silent for `downloadStallTimeout`, cancel and surface a retryable error
    /// instead of hanging on "Downloading model…" forever.
    private func downloadModel(_ model: String, progress: @escaping (Double) -> Void) async throws -> URL {
        let lastProgress = OSAllocatedUnfairLock<Date>(initialState: Date())
        let stallTimeout = Self.downloadStallTimeout

        return try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask { [weak self] in
                try await WhisperKit.download(
                    variant: model,
                    progressCallback: { downloadProgress in
                        lastProgress.withLock { $0 = Date() }
                        let pct = downloadProgress.fractionCompleted
                        if Int(pct * 100) % 10 == 0 {
                            self?.log("Download: \(Int(pct * 100))%")
                        }
                        progress(pct)
                    }
                )
            }
            group.addTask {
                while true {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    let idle = Date().timeIntervalSince(lastProgress.withLock { $0 })
                    if idle > stallTimeout { throw PipelineError.downloadStalled }
                }
            }

            guard let folder = try await group.next() else {
                throw PipelineError.downloadStalled
            }
            group.cancelAll()
            return folder
        }
    }

    /// Phase 2: load a second WhisperKit instance with ANE compute units and swap it in.
    /// On first run this performs CoreML ANE specialization (slow); afterwards it's a quick
    /// reload from the e5rt cache.
    private func upgradeToANE(modelPath: String, isFirstTime: Bool) async {
        let model = config.transcription.model
        if isFirstTime {
            log("Phase 2: ANE specialization in background (first-time, may take several minutes)...")
        } else {
            log("Phase 2: ANE-specialized model loading in background...")
        }
        let phase2Start = CFAbsoluteTimeGetCurrent()
        do {
            let aneOptions = ModelComputeOptions() // defaults: ANE for encoder + decoder on macOS 14+
            let aneWK = try await WhisperKit(
                modelFolder: modelPath,
                computeOptions: aneOptions,
                verbose: config.verbose,
                prewarm: false,
                load: true,
                download: false
            )
            whisperKitBox.withLock { $0 = aneWK }
            ModelState.save(modelPath: modelPath, model: model, aneSpecialized: true)
            let elapsed = CFAbsoluteTimeGetCurrent() - phase2Start
            log(String(format: "Phase 2 complete in %.1fs — ANE inference active", elapsed))
        } catch {
            log("Phase 2 ANE upgrade failed (staying on GPU): \(error)")
        }
    }

    /// Log to both file and stdout.
    func log(_ message: String) {
        Logger.log(message)
        print("[ainstype] \(message)")
        fflush(stdout)
    }

    /// Run the full pipeline on recorded audio.
    func processAudio(_ audio: [Float], config: Config) async throws {
        guard whisperKitBox.withLock({ $0 }) != nil else {
            throw PipelineError.modelNotReady
        }

        let outcome = try await transcriber.transcribe(audio, settings: config.transcriptionSettings(promptTokens: transcriber.promptTokens(for: dictionary)))
        guard outcome.gatePassed else {
            log("Silence gate: no speech in \(audio.count) samples, skipping")
            return
        }
        if let reason = outcome.dropReason {
            log("Dropped likely hallucination (\(reason))")
            return
        }
        let rawText = outcome.text
        guard !rawText.isEmpty else {
            log("No speech detected")
            return
        }

        // Privacy: never log transcribed content — only its size.
        log("Transcribed \(rawText.count) characters")

        // Dictionary replacements
        let text = dictionary.applyReplacements(rawText)
        history.add(text)

        log("Inserting result...")
        if config.autoPaste {
            guard await Clipboard.typeText(text) else {
                log("Text did not land in the focused app")
                RecoveryBubble.present(
                    title: "Couldn\u{2019}t insert text into the app",
                    message: text,
                    copyText: text,
                    note: Clipboard.insertFailedNote
                )
                return
            }
            let hold = config.clipboardHoldDuration
            if hold > 0 { Clipboard.copyAndHold(text, for: hold) }
        } else {
            // Clipboard-only mode: the text must stay put until the user pastes it.
            Clipboard.copyPinned(text)
        }
    }

    /// Create a streaming session for live transcription, sharing this pipeline's
    /// loaded WhisperKit instance and dictionary.
    func makeLiveSession(config: Config) -> LiveSession {
        LiveSession(
            transcriber: transcriber,
            settings: config.transcriptionSettings(promptTokens: transcriber.promptTokens(for: dictionary)),
            dictionary: dictionary
        )
    }

    enum PipelineError: Error, LocalizedError {
        case modelNotReady
        case downloadStalled

        var errorDescription: String? {
            switch self {
            case .modelNotReady: "Whisper model not loaded yet — still initializing"
            case .downloadStalled: "Model download stalled — check your connection and try again"
            }
        }
    }
}

