import Accelerate

/// Frame-level voice activity estimate from short-time energy, adaptive to the
/// buffer's own noise floor. Cheap (one RMS per 30 ms frame) and dependency
/// free. It does not tell speech from other sounds; it only tells "something
/// sustained above the room tone" from "room tone, clicks and silence".
public struct VoiceActivity: Sendable {
    public struct Params: Codable, Sendable, Equatable {
        /// Analysis frame length.
        public var frameSeconds: Float = 0.03
        /// A frame is never voiced below this RMS (~-48 dBFS), however quiet the room.
        public var absoluteFloor: Float = 0.004
        /// A frame is voiced when its RMS is at least this multiple of the noise floor.
        public var floorMultiplier: Float = 4
        /// Noise floor = this percentile of frame RMS values in the buffer.
        public var floorPercentile: Float = 0.1
        /// Minimum total voiced time for a buffer (or region) to be transcribed.
        public var minVoicedSeconds: Float = 0.25
        /// Minimum longest run of consecutive voiced frames. Rejects isolated
        /// clicks and taps, which are loud but only a frame or two long.
        public var minRunSeconds: Float = 0.15

        public init() {}
    }

    public let frameSeconds: Float
    public let voiced: [Bool]
    public let threshold: Float
    public let noiseFloor: Float

    /// Analyze `samples`. Frames shorter than a full frame at the end are ignored.
    public init(_ samples: [Float], sampleRate: Float, params: Params) {
        frameSeconds = params.frameSeconds
        let frameLength = max(1, Int(params.frameSeconds * sampleRate))
        let frameCount = samples.count / frameLength
        var rms = [Float](repeating: 0, count: frameCount)
        samples.withUnsafeBufferPointer { buf in
            for i in 0..<frameCount {
                var value: Float = 0
                vDSP_rmsqv(buf.baseAddress! + i * frameLength, 1, &value, vDSP_Length(frameLength))
                rms[i] = value
            }
        }
        if frameCount == 0 {
            noiseFloor = 0
        } else {
            let sorted = rms.sorted()
            let index = min(frameCount - 1, Int(Float(frameCount - 1) * params.floorPercentile))
            noiseFloor = sorted[index]
        }
        threshold = max(params.absoluteFloor, params.floorMultiplier * noiseFloor)
        let t = threshold
        voiced = rms.map { $0 >= t }
    }

    private func frameRange(from start: Float, to end: Float?) -> Range<Int> {
        let lo = max(0, min(voiced.count, Int((start / frameSeconds).rounded(.down))))
        let hi = end.map { max(lo, min(voiced.count, Int(($0 / frameSeconds).rounded(.up)))) } ?? voiced.count
        return lo..<hi
    }

    /// Total voiced time in [start, end).
    public func voicedSeconds(from start: Float = 0, to end: Float? = nil) -> Float {
        Float(voiced[frameRange(from: start, to: end)].filter { $0 }.count) * frameSeconds
    }

    /// Longest run of consecutive voiced frames in [start, end), in seconds.
    public func longestRunSeconds(from start: Float = 0, to end: Float? = nil) -> Float {
        var best = 0, current = 0
        for v in voiced[frameRange(from: start, to: end)] {
            current = v ? current + 1 : 0
            best = max(best, current)
        }
        return Float(best) * frameSeconds
    }

    /// End time of the last voiced frame, or nil if nothing is voiced.
    public var lastVoicedEnd: Float? {
        guard let i = voiced.lastIndex(of: true) else { return nil }
        return Float(i + 1) * frameSeconds
    }

    /// Whether [start, end) holds enough sustained energy to be worth decoding.
    public func passes(_ params: Params, from start: Float = 0, to end: Float? = nil) -> Bool {
        voicedSeconds(from: start, to: end) >= params.minVoicedSeconds
            && longestRunSeconds(from: start, to: end) >= params.minRunSeconds
    }
}
