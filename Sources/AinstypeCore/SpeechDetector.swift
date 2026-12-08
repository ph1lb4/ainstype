import CoreML
import Foundation

/// Silero VAD v6 (MIT, CoreML conversion by FluidInference, MIT), bundled
/// with the app, never downloaded. Unlike `VoiceActivity` it tells speech
/// from other sounds: claps, coughs, keyboard and breathing score low, quiet
/// or distant speech scores high.
///
/// The model takes 512 new samples (32 ms at 16 kHz) plus the last 64
/// samples of the previous chunk, and carries an LSTM state between chunks.
public final class SpeechDetector: @unchecked Sendable {
    public static let frameSamples = 512
    static let contextSamples = 64
    static let stateSize = 128
    static let resourceName = "silero-vad.mlmodelc"

    private let model: MLModel
    private let lock = NSLock()

    /// Shared instance, or nil when the bundled model can't be found or loaded.
    public static let shared: SpeechDetector? = {
        guard let url = modelURL() else {
            Logger.log("Speech detector model not found")
            return nil
        }
        do {
            return try SpeechDetector(modelURL: url)
        } catch {
            Logger.log("Speech detector failed to load: \(error)")
            return nil
        }
    }()

    public init(modelURL: URL) throws {
        let config = MLModelConfiguration()
        // Tiny LSTM: the CPU is fastest and leaves the ANE/GPU to Whisper.
        config.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: config)
    }

    /// The model inside the SwiftPM resource bundle. Looked up by hand rather
    /// than through `Bundle.module`, which crashes when the bundle is missing:
    /// in the .app it sits in Contents/Resources, with `swift run` and the
    /// eval tool next to the executable.
    static func modelURL() -> URL? {
        let bundleNames = ["AinstypeApp_AinstypeCore.bundle"]
        var dirs: [URL] = []
        if let resources = Bundle.main.resourceURL { dirs.append(resources) }
        dirs.append(Bundle.main.bundleURL)
        if let exe = Bundle.main.executableURL?.deletingLastPathComponent() { dirs.append(exe) }
        // Unit tests: next to the .xctest bundle.
        dirs.append(Bundle(for: SpeechDetector.self).bundleURL.deletingLastPathComponent())
        for dir in dirs {
            for name in bundleNames {
                for sub in ["", "Contents/Resources"] {
                    let url = dir.appendingPathComponent(name).appendingPathComponent(sub)
                        .appendingPathComponent(resourceName)
                    if FileManager.default.fileExists(atPath: url.path) { return url }
                }
            }
            let direct = dir.appendingPathComponent(resourceName)
            if FileManager.default.fileExists(atPath: direct.path) { return direct }
        }
        return nil
    }

    /// Speech probability per 32 ms frame of `samples` (16 kHz mono).
    public func analyze(_ samples: [Float]) -> SpeechProbabilities {
        let stream = SpeechStream(detector: self)
        stream.extend(samples)
        return stream.probabilities
    }

    /// Runs `frames` chunks through the model, updating `state` in place.
    fileprivate func run(_ samples: [Float], from firstFrame: Int, frames: Int, state: StreamState) -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        var probs: [Float] = []
        probs.reserveCapacity(frames)
        let options = MLPredictionOptions()
        for i in firstFrame..<(firstFrame + frames) {
            let start = i * Self.frameSamples
            state.input.withUnsafeMutableBufferPointer(ofType: Float.self) { p, _ in
                // Context: the last 64 samples of the previous chunk.
                for j in 0..<Self.contextSamples { p[j] = p[Self.frameSamples + j] }
                samples.withUnsafeBufferPointer { s in
                    for j in 0..<Self.frameSamples { p[Self.contextSamples + j] = s[start + j] }
                }
            }
            guard let features = try? MLDictionaryFeatureProvider(dictionary: [
                "audio_input": MLFeatureValue(multiArray: state.input),
                "hidden_state": MLFeatureValue(multiArray: state.hidden),
                "cell_state": MLFeatureValue(multiArray: state.cell),
            ]),
                let out = try? model.prediction(from: features, options: options),
                let p = out.featureValue(for: "vad_output")?.multiArrayValue,
                let h = out.featureValue(for: "new_hidden_state")?.multiArrayValue,
                let c = out.featureValue(for: "new_cell_state")?.multiArrayValue
            else {
                // Treat a failed prediction as speech so nothing gets vetoed on it.
                probs.append(1)
                continue
            }
            probs.append(p[0].floatValue)
            state.hidden = h
            state.cell = c
        }
        return probs
    }
}

fileprivate final class StreamState {
    var input: MLMultiArray
    var hidden: MLMultiArray
    var cell: MLMultiArray

    init?() {
        guard let input = try? MLMultiArray(shape: [1, NSNumber(value: SpeechDetector.frameSamples + SpeechDetector.contextSamples)], dataType: .float32),
              let hidden = try? MLMultiArray(shape: [1, NSNumber(value: SpeechDetector.stateSize)], dataType: .float32),
              let cell = try? MLMultiArray(shape: [1, NSNumber(value: SpeechDetector.stateSize)], dataType: .float32)
        else { return nil }
        for a in [input, hidden, cell] {
            a.withUnsafeMutableBufferPointer(ofType: Float.self) { p, _ in p.update(repeating: 0) }
        }
        self.input = input
        self.hidden = hidden
        self.cell = cell
    }
}

/// Incremental analysis of a growing buffer (live mode): each call only
/// runs the frames added since the last one.
public final class SpeechStream {
    private let detector: SpeechDetector
    private let state: StreamState?
    public private(set) var probabilities = SpeechProbabilities(probabilities: [])

    public init(detector: SpeechDetector) {
        self.detector = detector
        state = StreamState()
    }

    /// `samples` must start with everything passed before (a growing buffer).
    public func extend(_ samples: [Float]) {
        let done = probabilities.probabilities.count
        let total = samples.count / SpeechDetector.frameSamples
        guard total > done else { return }
        guard let state else {
            probabilities = SpeechProbabilities(probabilities: probabilities.probabilities + [Float](repeating: 1, count: total - done))
            return
        }
        let new = detector.run(samples, from: done, frames: total - done, state: state)
        probabilities = SpeechProbabilities(probabilities: probabilities.probabilities + new)
    }
}

/// Per-frame speech probabilities from `SpeechDetector`.
public struct SpeechProbabilities: Sendable {
    public static let frameSeconds = Float(SpeechDetector.frameSamples) / 16000
    public let probabilities: [Float]

    public init(probabilities: [Float]) {
        self.probabilities = probabilities
    }

    private func range(from start: Float, to end: Float?) -> Range<Int> {
        let n = probabilities.count
        let lo = max(0, min(n, Int((start / Self.frameSeconds).rounded(.down))))
        let hi = end.map { max(lo, min(n, Int(($0 / Self.frameSeconds).rounded(.up)))) } ?? n
        return lo..<hi
    }

    /// Time in [start, end) with speech probability >= `threshold`.
    public func speechSeconds(threshold: Float, from start: Float = 0, to end: Float? = nil) -> Float {
        Float(probabilities[range(from: start, to: end)].filter { $0 >= threshold }.count) * Self.frameSeconds
    }

    public func maxProbability(from start: Float = 0, to end: Float? = nil) -> Float {
        probabilities[range(from: start, to: end)].max() ?? 0
    }
}
