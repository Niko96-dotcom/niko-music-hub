import Accelerate
import Foundation

/// How sure the mixdown is of each of the 24 keys.
///
/// The pitches of the whole song become three pictures of twelve notes each: the bass, everything above it,
/// and how much each major and minor triad sounds. Fixed weights, learned from songs and sample loops whose
/// key a person wrote down, compare them with every key (`docs/architecture.md`, "Tempo and key").
struct MixdownKey {
    /// Below this the answer is a guess, and the app shows nothing. Two people often name two keys for one song.
    static let sureProbability = 0.8

    /// Majors from C to B, then minors. They add up to 1.
    let probabilities: [Double]

    var best: (key: MusicalKey, probability: Double) {
        let index = probabilities.indices.max { probabilities[$0] < probabilities[$1] } ?? 0
        return (Self.key(at: index), probabilities[index])
    }

    /// `nil` for a mixdown without pitches.
    init?(_ pitches: MixdownPitches) {
        guard let notes = SoundingNotes(pitches) else { return nil }
        let scores = (0..<24).map { Self.score(of: Self.key(at: $0), notes: notes) }
        let highest = scores.max() ?? 0
        self.init(odds: scores.map { exp($0 - highest) })
    }

    /// One number per key, in any scale.
    init(odds: [Double]) {
        let sum = odds.reduce(0, +)
        probabilities = odds.map { $0 / sum }
    }

    /// The same mixdown when the project's key editor is set to `projectKey`. The shares are measured on songs
    /// with a known key: people set a minor key as it is, and often a major key for its relative minor.
    /// The rest is for projects whose setting says nothing about the song.
    func considering(projectKey: MusicalKey) -> MixdownKey {
        let (isKey, isRelative, saysNothing) = projectKey.mode == .minor ? (0.8, 0.05, 0.15) : (0.2, 0.5, 0.3)
        return MixdownKey(odds: probabilities.indices.map { index in
            let key = Self.key(at: index)
            let share = key == projectKey ? isKey : key == projectKey.relative ? isRelative : 0
            return probabilities[index] * (share + saysNothing / 24)
        })
    }

    private static func key(at index: Int) -> MusicalKey {
        MusicalKey(tonic: index % 12, mode: index < 12 ? .major : .minor)
    }

    private static func score(of key: MusicalKey, notes: SoundingNotes) -> Double {
        let pictures = [notes.bass, notes.upper, Array(notes.triads[0..<12]), Array(notes.triads[12..<24])]
        let fromTonic = pictures.flatMap { picture in (0..<12).map { picture[(key.tonic + $0) % 12] } }
        let weights = key.mode == .major ? majorWeights : minorWeights
        return zip(fromTonic, weights).reduce(key.mode == .major ? 0 : minorBias) { $0 + $1.0 * $1.1 }
    }

    // Twelve notes from the tonic upwards per row: bass, upper notes, major triads, minor triads.
    private static let majorWeights: [Double] = [
        0.2291, 0.02574, -0.204, -0.1837, -0.07195, 0.3164, -0.0377, -0.1076, 0.001038, 0.1068, 0.1054, -0.1849,
        0.1478, -0.7587, 0.2197, -0.2143, 0.4578, 0.176, -0.1773, -0.09815, 0.1333, 0.08292, -0.1891, 0.2478,
        0.6888, 0.7603, 0.02863, -0.6183, -0.3432, 0.3335, 0.3561, 0.5211, -0.409, -0.5689, -0.04538, -0.238,
        0.5778, -0.7194, -0.1175, -0.1102, 0.04255, -0.8669, -0.2815, -0.3311, -0.281, 0.1441, -0.5653, -0.2227,
    ]
    private static let minorWeights: [Double] = [
        0.2039, -0.09103, -0.05198, 0.03675, -0.2306, 0.006199, -0.0132, -0.01023, 0.1693, -0.06077, 0.06258, -0.04683,
        0.1188, -0.5755, 0.1352, 0.1789, 0.09014, -0.1873, 0.2284, 0.1288, -0.2587, -0.2263, 0.01746, 0.2827,
        0.3094, -0.4177, -0.03639, 0.345, 0.07582, -0.2898, -0.5706, 0.336, 0.1717, -0.6988, 0.3937, -0.1047,
        0.9935, 0.148, -0.1613, -0.3169, -0.5817, 0.8042, 0.9495, 0.1279, -0.1656, -0.1642, 0.1141, -0.2867,
    ]
    private static let minorBias = 2.335
}

/// Which notes a song is made of, without their overtones.
private struct SoundingNotes {
    private static let noteCount = Int(MixdownPitches.highestNote - MixdownPitches.lowestNote)
    private static let binCount = MixdownPitches.binCount
    /// Notes below E3 count as bass.
    private static let firstUpperRow = 52 - Int(MixdownPitches.lowestNote)

    /// C first; the average is 0 and the spread 1.
    let bass: [Double]
    let upper: [Double]
    /// Major triads from C to B, then minor triads.
    let triads: [Double]

    init?(_ pitches: MixdownPitches) {
        let rows = Self.removeOvertones(from: Self.tuned(pitches.blocks))
        guard !rows.isEmpty, rows.contains(where: { $0.contains { $0 > 1e-6 } }) else { return nil }
        let low = rows.map { Self.chroma($0, rows: 0..<Self.firstUpperRow) }
        let high = rows.map { Self.chroma($0, rows: Self.firstUpperRow..<Self.noteCount) }
        let all = zip(low, high).map { zip($0, $1).map(+) }
        bass = Self.standardized(Self.average(Self.evenLevel(low)))
        upper = Self.standardized(Self.average(Self.evenLevel(high)))
        triads = Self.triads(in: all)
    }

    // MARK: - Pitches to notes

    /// Moves every pitch so that the song's own tuning lies on the middle bin of each semitone.
    private static func tuned(_ blocks: [[Float]]) -> [[Double]] {
        let perNote = MixdownPitches.binsPerSemitone
        var sums = [Double](repeating: 0, count: perNote)
        for block in blocks { for (bin, value) in block.enumerated() { sums[bin % perNote] += Double(value) } }
        let strongest = sums.indices.max { sums[$0] < sums[$1] } ?? 0
        let offset = strongest <= perNote / 2 ? strongest : strongest - perNote
        return blocks.map { block in
            block.indices.map { bin in block.indices.contains(bin + offset) ? Double(block[bin + offset]) : 0 }
        }
    }

    /// Explains each block as a sum of notes with eight fading partials each (non-negative least squares by
    /// repeated scaling), so the fifth above a loud bass note does not count as a note.
    private static func removeOvertones(from blocks: [[Double]]) -> [[Double]] {
        guard !blocks.isEmpty else { return [] }
        let partials = noteWithPartials
        let blockCount = blocks.count
        var transposed = [Double](repeating: 0, count: partials.count)
        vDSP_mtransD(partials, 1, &transposed, 1, vDSP_Length(binCount), vDSP_Length(noteCount))
        let overlap = product(partials, transposed, rows: noteCount, inner: binCount, columns: noteCount)
        let heard = product(blocks.flatMap { $0 }, transposed, rows: blockCount, inner: binCount, columns: noteCount)
        let floors = (0..<blockCount).map { row in 1e-6 + 0.02 * (heard[row * noteCount..<(row + 1) * noteCount].max() ?? 0) }
        var notes = heard.map { $0 + 1e-9 }
        for _ in 0..<40 {
            let explained = product(notes, overlap, rows: blockCount, inner: noteCount, columns: noteCount)
            for index in notes.indices { notes[index] *= heard[index] / (explained[index] + floors[index / noteCount]) }
        }
        return (0..<blockCount).map { Array(notes[$0 * noteCount..<($0 + 1) * noteCount]) }
    }

    /// One row per note: where its partials lie and how strong they are.
    private static let noteWithPartials: [Double] = (0..<noteCount).flatMap { note in
        var row = [Double](repeating: 0, count: binCount)
        for partial in 1...8 {
            let center = (Double(note) + 12 * log2(Double(partial))) * Double(MixdownPitches.binsPerSemitone)
            for bin in Int(center.rounded()) - 1...Int(center.rounded()) + 1 where row.indices.contains(bin) {
                row[bin] += pow(0.6, Double(partial - 1)) * exp(-0.5 * pow((Double(bin) - center) / 0.7, 2))
            }
        }
        let length = row.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return row.map { $0 / length }
    }

    private static func product(_ left: [Double], _ right: [Double], rows: Int, inner: Int, columns: Int) -> [Double] {
        var result = [Double](repeating: 0, count: rows * columns)
        vDSP_mmulD(left, 1, right, 1, &result, 1, vDSP_Length(rows), vDSP_Length(columns), vDSP_Length(inner))
        return result
    }

    // MARK: - Notes to pictures

    private static func chroma(_ notes: [Double], rows: Range<Int>) -> [Double] {
        var chroma = [Double](repeating: 0, count: 12)
        for row in rows { chroma[(row + Int(MixdownPitches.lowestNote)) % 12] += notes[row] }
        return chroma
    }

    /// Every block counts about the same, except near-silent ones.
    private static func evenLevel(_ blocks: [[Double]]) -> [[Double]] {
        let sums = blocks.map { $0.reduce(0, +) }
        let floor = 0.2 * sums.reduce(0, +) / Double(sums.count) + 1e-9
        return zip(blocks, sums).map { block, sum in block.map { $0 / (sum + floor) } }
    }

    private static func triads(in blocks: [[Double]]) -> [Double] {
        let shapes = [[0, 4, 7], [0, 3, 7]].flatMap { shape in
            (0..<12).map { root in standardized((0..<12).map { shape.contains(($0 - root + 12) % 12) ? 1 : 0 }) }
        }
        let level = evenLevel(blocks)
        var sums = [Double](repeating: 0, count: shapes.count)
        var total = 0.0
        for block in level {
            let weight = block.reduce(0, +)
            let picture = standardized(block)
            let odds = shapes.map { shape in exp(8 * zip(shape, picture).reduce(0) { $0 + $1.0 * $1.1 } / 12) }
            let sum = odds.reduce(0, +)
            for index in sums.indices { sums[index] += weight * odds[index] / sum }
            total += weight
        }
        return sums.map { ($0 / max(total, 1e-9)).squareRoot() * 5 - 1 }
    }

    private static func average(_ blocks: [[Double]]) -> [Double] {
        (0..<12).map { note in blocks.reduce(0) { $0 + $1[note] } / Double(blocks.count) }
    }

    private static func standardized(_ values: [Double]) -> [Double] {
        let mean = values.reduce(0, +) / Double(values.count)
        let spread = (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
        return values.map { ($0 - mean) / (spread + 1e-9) }
    }
}
