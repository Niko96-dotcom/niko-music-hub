import Accelerate
import Foundation

/// How sure the mixdown is of each tempo it could have.
///
/// A song made in a DAW keeps one exact tempo, so one Fourier transform over the attacks of the whole
/// song shows the pulse as a line sharper than 0.1 BPM. The lines do not say which of them is the beat:
/// half, double and dotted tempos are there too. Fixed weights, learned from songs whose project file
/// gives the tempo, compare the lines around each candidate (`docs/architecture.md`, "Tempo and key").
struct MixdownTempo {
    struct Candidate: Equatable {
        let bpm: Double
        /// 0 to 1. All candidates of a song add up to 1.
        let probability: Double
    }

    /// Below this the answer is a guess, and the app shows nothing.
    static let sureProbability = 0.75
    static let range = 60.0..<200.0

    /// Never empty; in order of tempo.
    let candidates: [Candidate]

    var best: Candidate { candidates.max { $0.probability < $1.probability } ?? candidates[0] }

    init(candidates: [Candidate]) {
        self.candidates = candidates
    }

    /// `nil` for a mixdown shorter than ten seconds or without attacks, and for a cancelled task.
    init?(_ onsets: MixdownOnsets) {
        guard let pulses = PulseSpectrum(onsets), !Task.isCancelled else { return nil }
        let tempos = Self.candidateTempos(in: pulses)
        guard !tempos.isEmpty else { return nil }
        let scores = tempos.map { Self.score(of: $0, in: pulses) }
        let highest = scores.max() ?? 0
        let odds = scores.map { exp($0 - highest) }
        let sum = odds.reduce(0, +)
        self.init(candidates: zip(tempos, odds).map { Candidate(bpm: $0, probability: $1 / sum) })
    }

    // MARK: - Candidates

    /// The six strongest pulses, and every tempo that shares its lines with one of them.
    private static func candidateTempos(in pulses: PulseSpectrum) -> [Double] {
        let grid = Array(stride(from: range.lowerBound, to: range.upperBound, by: 0.05))
        let harmonics: [(multiple: Double, weight: Double)] = [(1, 1), (2, 1), (4, 0.7), (0.5, 0.5)]
        let strengths = grid.map { tempo in
            harmonics.reduce(0) { $0 + $1.weight * pulses.line(at: tempo * $1.multiple, reach: 1).sum() }
        }
        var strongest: [Double] = []
        for index in grid.indices.sorted(by: { strengths[$0] > strengths[$1] }) {
            if strongest.allSatisfy({ abs(grid[index] - $0) > 1.5 }) { strongest.append(grid[index]) }
            if strongest.count == 6 { break }
        }
        let relatives = [1, 2, 0.5, 1.5, 2.0 / 3, 4.0 / 3, 0.75, 3, 1.0 / 3]
        var tempos: [Double] = []
        for tempo in strongest.flatMap({ tempo in relatives.map { tempo * $0 } }).filter(range.contains).sorted() {
            let exact = sharpen(tempo, in: pulses)
            if tempos.allSatisfy({ abs(exact - $0) > 0.4 }) { tempos.append(exact) }
        }
        return tempos
    }

    /// The tempo within 0.3 BPM whose own lines are strongest.
    private static func sharpen(_ tempo: Double, in pulses: PulseSpectrum) -> Double {
        var best = (tempo: tempo, strength: -Double.infinity)
        for step in -15...15 {
            let near = tempo + Double(step) * 0.02
            let strength = [1.0, 2, 4].reduce(0) { $0 + $1 * pulses.line(at: near * $1, reach: 0).sum() }
            if strength > best.strength { best = (near, strength) }
        }
        return best.tempo
    }

    // MARK: - Score

    private static func score(of tempo: Double, in pulses: PulseSpectrum) -> Double {
        let multiples = [0.25, 0.5, 2.0 / 3, 1, 1.5, 2, 3, 4]
        var evidence = multiples.flatMap { multiple in
            let line = pulses.line(at: tempo * multiple, reach: 1)
            return (0..<2).map { log(line[$0] + 1e-9) - pulses.logMedians[$0] }
        }
        let octaves = log2(tempo / 120)
        let offWhole = abs(tempo - tempo.rounded())
        evidence += [octaves, octaves * octaves, abs(octaves), offWhole < 0.06 ? 1 : 0, offWhole < 0.12 ? 1 : 0]
        return zip(evidence, weights).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// Two per multiple of the tempo (low and high attacks), then how usual the tempo is, then whole numbers.
    private static let weights: [Double] = [
        0.24544, 0.39029, 0.16729, -0.094455, -0.11577, -0.21315, -0.19278, 0.57874,
        0.13975, 0.44193, 0.40025, 0.48662, 0.0039262, 0.50677, 0.67682, 0.7577,
        -0.94402, -3.6157, -1.5302, 0.78749, 0.74616,
    ]
}

/// How strongly the attacks of a song repeat at each rate, for the low and the high attacks.
private struct PulseSpectrum {
    private static let length = 1 << 18
    private let magnitudes: [[Float]]
    private let binsPerBPM: Double
    let logMedians: SIMD2<Double>

    init?(_ onsets: MixdownOnsets) {
        let frameCount = onsets.curves[0].count
        guard Double(frameCount) >= 10 * onsets.framesPerSecond, frameCount <= Self.length,
              var transform = RealTransform(length: Self.length) else { return nil }
        let window = (0..<frameCount).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(frameCount - 1)) }
        // vDSP doubles the magnitudes.
        let scale = Float(0.5 / Double(frameCount).squareRoot())
        var magnitudes: [[Float]] = []
        var logMedians = SIMD2<Double>.zero
        for (index, curve) in onsets.curves.enumerated() {
            guard let level = Self.evenLevel(curve, reach: Int(onsets.framesPerSecond.rounded())) else { return nil }
            var signal = zip(level, window).map { Float($0 * $1) }
            signal += repeatElement(0, count: Self.length - frameCount)
            var spectrum = [Float](repeating: 0, count: Self.length / 2)
            transform.magnitudes(of: signal, into: &spectrum)
            spectrum = vDSP.multiply(scale, spectrum)
            logMedians[index] = log(Double(spectrum.upperMedian) + 1e-9)
            magnitudes.append(spectrum)
        }
        self.magnitudes = magnitudes
        self.logMedians = logMedians
        binsPerBPM = Double(Self.length) / onsets.framesPerSecond / 60
    }

    /// The strongest value within `reach` bins of a rate given in BPM.
    func line(at bpm: Double, reach: Int) -> SIMD2<Double> {
        let bin = Int((bpm * binsPerBPM).rounded())
        let bins = max(0, bin - reach)...min(magnitudes[0].count - 1, bin + reach)
        return SIMD2(Double(magnitudes[0][bins].max() ?? 0), Double(magnitudes[1][bins].max() ?? 0))
    }

    /// Takes out how loud and how busy each passage is, over a second to each side, so a chorus counts like a verse.
    /// `nil` for a curve without any attack.
    private static func evenLevel(_ curve: [Float], reach: Int) -> [Double]? {
        let values = curve.map(Double.init)
        let centered = zip(values, movingMean(values, reach: reach)).map { $0 - $1 }
        let spread = movingMean(centered.map { $0 * $0 }, reach: reach).map { max(0, $0).squareRoot() }
        let floor = 0.3 * spread.reduce(0, +) / Double(spread.count)
        guard floor > 0 else { return nil }
        return zip(centered, spread).map { $0 / ($1 + floor) }
    }

    private static func movingMean(_ values: [Double], reach: Int) -> [Double] {
        var sums = [0.0]
        sums.reserveCapacity(values.count + 1)
        for value in values { sums.append(sums[sums.count - 1] + value) }
        return values.indices.map { index in
            let start = max(0, index - reach), end = min(values.count, index + reach + 1)
            return (sums[end] - sums[start]) / Double(end - start)
        }
    }
}

extension [Float] {
    /// `sorted()[count / 2]` without sorting the rest (Hoare's quickselect). The array must not be empty or hold NaN.
    var upperMedian: Float {
        var values = self
        let target = count / 2
        var low = 0, high = count - 1
        while low < high {
            let pivot = values[low + (high - low) / 2]
            var left = low, right = high
            while left <= right {
                while values[left] < pivot { left += 1 }
                while pivot < values[right] { right -= 1 }
                if left <= right {
                    values.swapAt(left, right)
                    left += 1
                    right -= 1
                }
            }
            if target <= right { high = right } else if target >= left { low = left } else { break }
        }
        return values[target]
    }
}
