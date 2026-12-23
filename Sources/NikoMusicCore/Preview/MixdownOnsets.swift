import Accelerate
import Foundation

/// When something new sounds in a mixdown: the rise in level about 100 times a second, once for the
/// kick and bass and once for everything above.
struct MixdownOnsets {
    /// Bands in Hz. Every band of a curve counts the same, however many partials it holds.
    private static let lowBands: [ClosedRange<Double>] = [25...130, 130...300]
    private static let highBands: [ClosedRange<Double>] = [300...800, 800...2_000, 2_000...5_000, 5_000...10_500]

    /// The low and the high curve, one value per frame.
    let curves: [[Float]]
    let framesPerSecond: Double

    init?(_ audio: MixdownAudio) {
        let hop = Int((audio.sampleRate / 100).rounded())
        guard let spectrum = MixdownSpectrum(audio.samples, windowSize: 1_024, hop: hop) else { return nil }
        framesPerSecond = audio.sampleRate / Double(hop)
        let half = spectrum.windowSize / 2
        let bin = { (hertz: Double) in min(half, Int((hertz * Double(spectrum.windowSize) / audio.sampleRate).rounded())) }
        let bands = [Self.lowBands, Self.highBands].map { $0.map { bin($0.lowerBound)..<bin($0.upperBound) } }
        // The same mix at another level gives the same attacks.
        var level: Float = 0
        vDSP_rmsqv(audio.samples, 1, &level, vDSP_Length(audio.samples.count))
        guard level > 1e-5 else { return nil }
        var gain = 1 / level
        var one: Float = 1
        var zero: Float = 0
        var count = Int32(half)

        var curves = Array(repeating: [Float](repeating: 0, count: spectrum.frameCount), count: bands.count)
        var previous = [Float](repeating: 0, count: half)
        var current = previous
        var rise = previous
        let finished = spectrum.forEachFrame { frame, magnitudes in
            vDSP_vsmsa(magnitudes, 1, &gain, &one, &current, 1, vDSP_Length(half))
            vvlogf(&current, current, &count)
            if frame > 0 {
                vDSP_vsub(previous, 1, current, 1, &rise, 1, vDSP_Length(half))
                vDSP_vthr(rise, 1, &zero, &rise, 1, vDSP_Length(half))
                for curve in bands.indices {
                    let means = bands[curve].map { $0.isEmpty ? 0 : vDSP.mean(rise[$0]) }
                    curves[curve][frame] = means.reduce(0, +) / Float(means.count)
                }
            }
            swap(&previous, &current)
        }
        guard finished else { return nil }
        self.curves = curves
    }
}
