import AVFoundation
import Foundation

/// Finds a sensible playback start near the loudest section (hook) of a preview file.
///
/// Tuned for interactive song-select: sparse hops over a capped analysis window so we never
/// fully decode multi-minute mixdowns on every prepare.
public enum PreviewHookLocator: Sendable {
    /// Sliding energy window.
    public static let analysisWindowSeconds: Double = 2
    /// Hop between windows — sparse enough for interactive UI.
    public static let sampleIntervalSeconds: Double = 1.0
    /// Start playback slightly before the loudest window.
    public static let hookLeadInSeconds: Double = 1.5
    /// Only scan the first N seconds (hooks live early in most mixdowns).
    public static let maxAnalysisSeconds: Double = 90

    public static func hookStartSeconds(for url: URL) async -> TimeInterval? {
        let search = Task.detached(priority: .utility) { hookStartSecondsSync(for: url) }
        return await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
    }

    /// `nil` also when the task was cancelled.
    public static func hookStartSecondsSync(for url: URL) -> TimeInterval? {
        guard let audioFile = try? AVAudioFile(forReading: url) else { return nil }
        let format = audioFile.processingFormat
        let sampleRate = format.sampleRate
        let totalFrames = audioFile.length
        guard totalFrames > 0, sampleRate > 0 else { return nil }

        let windowFrames = AVAudioFrameCount(sampleRate * analysisWindowSeconds)
        let hopFrames = AVAudioFrameCount(sampleRate * sampleIntervalSeconds)
        let maxFrames = AVAudioFramePosition(sampleRate * maxAnalysisSeconds)
        let framesToScan = min(totalFrames, maxFrames)
        guard windowFrames > 0, hopFrames > 0, framesToScan > AVAudioFramePosition(windowFrames) else {
            return nil
        }
        // Neighbouring windows overlap by half. The file is read once from front to back and the overlap is kept:
        // seeking back for it would decode every second twice.
        guard let window = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames),
              let fresh = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: windowFrames),
              let windowChannels = window.floatChannelData, let freshChannels = fresh.floatChannelData else { return nil }
        let channels = Int(format.channelCount)

        var bestEnergy = -Double.infinity
        var bestStartFrame: AVAudioFramePosition = 0
        var position: AVAudioFramePosition = 0

        while position + AVAudioFramePosition(windowFrames) <= framesToScan {
            guard !Task.isCancelled else { return nil }
            let kept = window.frameLength > hopFrames ? window.frameLength - hopFrames : 0
            do {
                try audioFile.read(into: fresh, frameCount: windowFrames - kept)
            } catch {
                break
            }
            for channel in 0..<channels {
                let samples = windowChannels[channel]
                samples.update(from: samples + Int(hopFrames), count: Int(kept))
                (samples + Int(kept)).update(from: freshChannels[channel], count: Int(fresh.frameLength))
            }
            window.frameLength = kept + fresh.frameLength
            let energy = meanSquare(windowChannels, channels: channels, frameLength: Int(window.frameLength))
            if energy > bestEnergy {
                bestEnergy = energy
                bestStartFrame = position
            }
            position += AVAudioFramePosition(hopFrames)
        }

        guard bestEnergy.isFinite, bestEnergy > 0 else { return nil }
        let hookStart = Double(bestStartFrame) / sampleRate
        return max(0, hookStart - hookLeadInSeconds)
    }

    private static func meanSquare(_ samples: UnsafePointer<UnsafeMutablePointer<Float>>, channels: Int, frameLength: Int) -> Double {
        // Subsample frames inside the window — energy ranking does not need every sample.
        let frameStride = max(1, frameLength / 512)
        var sum: Double = 0
        var count = 0
        for channel in 0..<channels {
            for frame in stride(from: 0, to: frameLength, by: frameStride) {
                let sample = Double(samples[channel][frame])
                sum += sample * sample
                count += 1
            }
        }
        return count > 0 ? sum / Double(count) : 0
    }
}
