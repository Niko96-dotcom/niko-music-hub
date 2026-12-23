import Accelerate
import Foundation

/// The magnitude spectrum of short, overlapping windows of a mixdown.
struct MixdownSpectrum {
    let windowSize: Int
    let hop: Int
    private let samples: [Float]
    private let window: [Float]
    private let transform: RealTransform

    /// `windowSize` is a power of two.
    init?(_ samples: [Float], windowSize: Int, hop: Int) {
        guard hop > 0, samples.count >= windowSize, let transform = RealTransform(length: windowSize) else { return nil }
        self.samples = samples
        self.windowSize = windowSize
        self.hop = hop
        self.transform = transform
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: windowSize, isHalfWindow: false)
    }

    var frameCount: Int { (samples.count - windowSize) / hop + 1 }

    /// Calls `body` with each frame's index and its magnitudes, bin 0 to `windowSize / 2 - 1`.
    /// Returns `false` when the task was cancelled.
    func forEachFrame(_ body: (Int, [Float]) -> Void) -> Bool {
        var transform = transform
        var windowed = [Float](repeating: 0, count: windowSize)
        var magnitudes = [Float](repeating: 0, count: windowSize / 2)
        for frame in 0..<frameCount {
            if frame.isMultiple(of: 64), Task.isCancelled { return false }
            samples.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                vDSP_vmul(base + frame * hop, 1, window, 1, &windowed, 1, vDSP_Length(windowSize))
            }
            transform.magnitudes(of: windowed, into: &magnitudes)
            body(frame, magnitudes)
        }
        return true
    }
}
