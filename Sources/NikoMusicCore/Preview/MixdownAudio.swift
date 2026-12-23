import Accelerate
import AVFoundation
import Foundation

/// A mixdown as the tempo and key estimates hear it: the whole song, mono, at 22 to 24 kHz.
struct MixdownAudio: Sendable {
    let samples: [Float]
    let sampleRate: Double

    var seconds: Double { Double(samples.count) / sampleRate }

    init(samples: [Float], sampleRate: Double) {
        self.samples = samples
        self.sampleRate = sampleRate
    }

    /// Decodes up to `maximumSeconds` of the file. `nil` for a file that cannot be read or a cancelled task.
    init?(url: URL, maximumSeconds: Double = 480) {
        guard !Task.isCancelled, let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let fileRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        guard fileRate >= 8_000, channelCount > 0, file.length > 0 else { return nil }
        let factor = max(1, Int((fileRate / 22_050).rounded(.down)))
        let filter = Self.lowPass(decimation: factor)
        let chunkFrames = 32_768 * factor
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(chunkFrames)) else { return nil }

        let framesToRead = min(Int(file.length), Int(maximumSeconds * fileRate))
        var decimated: [Float] = []
        decimated.reserveCapacity(framesToRead / factor + 1)
        // Input the filter still needs: it starts with half a filter of silence, so the output is not delayed.
        var pending = [Float](repeating: 0, count: filter.count / 2)
        var framesRead = 0
        while framesRead < framesToRead {
            guard !Task.isCancelled else { return nil }
            let wanted = AVAudioFrameCount(min(chunkFrames, framesToRead - framesRead))
            guard (try? file.read(into: buffer, frameCount: wanted)) != nil,
                  buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let count = Int(buffer.frameLength)
            framesRead += count
            let start = pending.count
            pending.append(contentsOf: repeatElement(0, count: count))
            var gain = 1 / Float(channelCount)
            pending.withUnsafeMutableBufferPointer { output in
                guard let base = output.baseAddress else { return }
                for channel in 0..<channelCount {
                    vDSP_vsma(channels[channel], 1, &gain, base + start, 1, base + start, 1, vDSP_Length(count))
                }
            }
            Self.decimate(&pending, by: factor, filter: filter, into: &decimated)
        }
        guard !decimated.isEmpty else { return nil }
        self.init(samples: decimated, sampleRate: fileRate / Double(factor))
    }

    /// Moves every output sample the filter can reach from `pending` to `output`.
    private static func decimate(_ pending: inout [Float], by factor: Int, filter: [Float], into output: inout [Float]) {
        guard pending.count >= filter.count else { return }
        let count = (pending.count - filter.count) / factor + 1
        var chunk = [Float](repeating: 0, count: count)
        vDSP_desamp(pending, vDSP_Stride(factor), filter, &chunk, vDSP_Length(count), vDSP_Length(filter.count))
        output.append(contentsOf: chunk)
        pending.removeFirst(count * factor)
    }

    /// A windowed-sinc low-pass that keeps what the lower sample rate can hold.
    private static func lowPass(decimation factor: Int) -> [Float] {
        guard factor > 1 else { return [1] }
        let half = 16 * factor
        let cutoff = 0.9 / Double(factor)
        let taps = (-half...half).map { offset -> Double in
            let position = Double(offset)
            let sinc = offset == 0 ? cutoff : sin(.pi * cutoff * position) / (.pi * position)
            return sinc * (0.5 + 0.5 * cos(.pi * position / Double(half + 1)))
        }
        let sum = taps.reduce(0, +)
        return taps.map { Float($0 / sum) }
    }
}
