import AVFoundation
import Foundation

public struct MixdownKeyEstimate: Equatable, Sendable {
    public let key: String
    public let confidence: String

    public init(key: String, confidence: String) {
        self.key = key
        self.confidence = confidence
    }
}

/// Display-only musical key estimate from a mixdown file.
public enum MixdownKeyEstimator {
    private static let pitchClasses = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    private static let majorProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]

    public static func estimate(url: URL) -> MixdownKeyEstimate? {
        guard !Task.isCancelled else { return nil }
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { return nil }
        let windowFrames = AVAudioFrameCount(min(file.length, AVAudioFramePosition(sampleRate * 4)))
        guard windowFrames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: windowFrames) else {
            return nil
        }
        do {
            try file.read(into: buffer)
        } catch {
            return nil
        }
        guard let channelData = buffer.floatChannelData?[0] else { return nil }
        let frameCount = Int(buffer.frameLength)
        guard frameCount > 512 else { return nil }

        var histogram = Array(repeating: 0.0, count: 12)
        let hop = max(512, frameCount / 200)
        var index = 0
        while index + 1024 < frameCount {
            guard !Task.isCancelled else { return nil }
            let pitch = estimatePitchClass(
                samples: channelData,
                start: index,
                count: 1024,
                sampleRate: sampleRate
            )
            if let pitch {
                histogram[pitch] += 1
            }
            index += hop
        }
        guard histogram.reduce(0, +) >= 8 else { return nil }

        guard let best = bestKeyMatch(histogram: histogram) else { return nil }
        return MixdownKeyEstimate(key: best, confidence: "estimated")
    }

    private static func estimatePitchClass(
        samples: UnsafePointer<Float>,
        start: Int,
        count: Int,
        sampleRate: Double
    ) -> Int? {
        // The window is fixed at 1024 frames; at 88.2/96 kHz the 70 Hz lag would
        // exceed it, so clamp instead of skipping every window (which returned
        // nil for every high-sample-rate mixdown).
        let minLag = max(1, Int(sampleRate / 400))
        let maxLag = min(Int(sampleRate / 70), count - 1)
        guard minLag <= maxLag,
              let best = strongestLag(in: samples + start, count: count, lags: minLag...maxLag) else { return nil }
        let frequency = sampleRate / Double(best.lag)
        guard (65...900).contains(frequency) else { return nil }
        let midi = 69 + 12 * log2(frequency / 440)
        let pitchClass = (Int(midi.rounded()) % 12 + 12) % 12
        return pitchClass
    }

    /// The lag with the largest positive autocorrelation, the smallest such lag on a tie; `nil` when
    /// there is none or the task is cancelled.
    ///
    /// Eight lags run side by side. Each one still adds its own products in order, so every sum is
    /// bit for bit the sum of a plain loop over that lag.
    static func strongestLag(
        in samples: UnsafePointer<Float>,
        count: Int,
        lags: ClosedRange<Int>
    ) -> (lag: Int, correlation: Double)? {
        var best = (lag: 0, correlation: 0.0)
        var firstLag = lags.lowerBound
        while firstLag <= lags.upperBound {
            guard !Task.isCancelled else { return nil }
            let lagCount = min(8, lags.upperBound - firstLag + 1)
            // The indices all eight lags can read; each lag adds its few remaining products below.
            let sharedCount = lagCount == 8 ? max(0, count - firstLag - 7) : 0
            let delayed = UnsafeRawPointer(samples + firstLag)
            var sums = SIMD8<Double>.zero
            for index in 0..<sharedCount {
                let delayedSamples = delayed.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<Float>.stride,
                    as: SIMD8<Float>.self
                )
                sums += SIMD8<Double>(samples[index] * delayedSamples)
            }
            for offset in 0..<lagCount {
                let lag = firstLag + offset
                var sum = sums[offset]
                var index = sharedCount
                while index + lag < count {
                    sum += Double(samples[index] * samples[index + lag])
                    index += 1
                }
                if sum > best.correlation {
                    best = (lag, sum)
                }
            }
            firstLag += lagCount
        }
        return best.lag > 0 ? best : nil
    }

    private static func bestKeyMatch(histogram: [Double]) -> String? {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return nil }
        let normalized = histogram.map { $0 / total }
        var bestScore = -Double.infinity
        var bestLabel: String?
        for root in 0..<12 {
            let majorScore = correlation(normalized, profile: majorProfile, root: root)
            let minorScore = correlation(normalized, profile: minorProfile, root: root)
            if majorScore > bestScore {
                bestScore = majorScore
                bestLabel = "\(pitchClasses[root]) major"
            }
            if minorScore > bestScore {
                bestScore = minorScore
                bestLabel = "\(pitchClasses[root]) minor"
            }
        }
        return bestLabel
    }

    /// Pearson correlation (Krumhansl–Schmuckler). A raw dot product favors the minor
    /// profile, whose weights add up to more than the major profile's.
    private static func correlation(_ histogram: [Double], profile: [Double], root: Int) -> Double {
        let histogramMean = histogram.reduce(0, +) / 12
        let profileMean = profile.reduce(0, +) / 12
        var covariance = 0.0
        var histogramVariance = 0.0
        var profileVariance = 0.0
        for index in 0..<12 {
            let histogramDelta = histogram[index] - histogramMean
            let profileDelta = profile[(index - root + 12) % 12] - profileMean
            covariance += histogramDelta * profileDelta
            histogramVariance += histogramDelta * histogramDelta
            profileVariance += profileDelta * profileDelta
        }
        let denominator = (histogramVariance * profileVariance).squareRoot()
        guard denominator > 0 else { return 0 }
        return covariance / denominator
    }
}
