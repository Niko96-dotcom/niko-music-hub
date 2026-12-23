import Accelerate
import Foundation

/// Which pitches sound in a mixdown, in fifths of a semitone, block by block.
struct MixdownPitches {
    static let binsPerSemitone = 5
    /// MIDI note of the lowest and highest pitch heard.
    static let lowestNote = 31.0
    static let highestNote = 96.0
    static let binCount = Int(highestNote - lowestNote) * binsPerSemitone
    static let secondsPerBlock = 2.0

    /// One row per block, `binCount` values each.
    let blocks: [[Float]]

    init?(_ audio: MixdownAudio) {
        guard let spectrum = MixdownSpectrum(audio.samples, windowSize: 8_192, hop: 2_048) else { return nil }
        let half = spectrum.windowSize / 2
        let hertzPerBin = audio.sampleRate / Double(spectrum.windowSize)
        let framesPerBlock = max(1, Int((Self.secondsPerBlock * audio.sampleRate / Double(spectrum.hop)).rounded()))
        var blocks = Array(repeating: [Float](repeating: 0, count: Self.binCount),
                           count: (spectrum.frameCount + framesPerBlock - 1) / framesPerBlock)
        let firstBin = max(2, Int(Self.frequency(ofNote: Self.lowestNote) / hertzPerBin))
        let lastBin = min(half - 2, Int(Self.frequency(ofNote: Self.highestNote) / hertzPerBin) + 1)
        let finished = spectrum.forEachFrame { frame, magnitudes in
            for bin in firstBin...lastBin {
                let magnitude = magnitudes[bin]
                let below = magnitudes[bin - 1], above = magnitudes[bin + 1]
                guard magnitude > below, magnitude >= above, magnitude > 1e-4 else { continue }
                // The top of the parabola through three log magnitudes is the true frequency of the partial.
                let left = log(max(below, 1e-9)), middle = log(magnitude), right = log(max(above, 1e-9))
                let bend = left - 2 * middle + right
                let shift = bend < 0 ? Double(0.5 * (left - right) / bend) : 0
                let note = 69 + 12 * log2((Double(bin) + shift) * hertzPerBin / 440)
                let index = Int(((note - Self.lowestNote) * Double(Self.binsPerSemitone)).rounded())
                guard index >= 0, index < Self.binCount else { continue }
                blocks[frame / framesPerBlock][index] += magnitude.squareRoot()
            }
        }
        guard finished else { return nil }
        self.blocks = blocks
    }

    private static func frequency(ofNote note: Double) -> Double { 440 * pow(2, (note - 69) / 12) }
}
