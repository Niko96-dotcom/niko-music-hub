import AVFoundation
import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// Tempo and key from synthetic mixdowns. How often the answers are right on real songs is measured outside
/// the repository (`docs/architecture.md`, "Tempo and key"); these tests hold the parts together.
final class MixdownAnalysisTests: XCTestCase {
    private static let rate = 22_050.0

    // MARK: Tempo

    func testABeatGivesItsExactTempo() throws {
        for bpm in [110.5, 140] {
            let tempo = try XCTUnwrap(MixdownAnalysis(mixdown: try write(beat(bpm: bpm)))?.tempo, "\(bpm) BPM")
            XCTAssertEqual(tempo.value, bpm, accuracy: 0.05)
            XCTAssertFalse(tempo.isConfirmedByProject)
        }
    }

    func testTheTempoComesFromTheWholeFileAndFromBothChannels() throws {
        // The first estimate read ten seconds of the left channel.
        let rate = 48_000.0, song = beat(bpm: 118, rate: rate)
        let url = temporaryURL()
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let quiet = Int(12 * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(quiet + song.count)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<quiet + song.count {
            channels[0][frame] = 0
            channels[1][frame] = frame < quiet ? 0 : song[frame - quiet]
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        XCTAssertEqual(try XCTUnwrap(MixdownAnalysis(mixdown: url)?.tempo).value, 118, accuracy: 0.05)
    }

    func testWithoutABeatThereIsNoTempo() throws {
        var random = SeededGenerator(state: 7)
        let signals: [(String, [Float])] = [
            ("silence", [Float](repeating: 0, count: Int(20 * Self.rate))),
            ("noise", (0..<Int(20 * Self.rate)).map { _ in Float.random(in: -0.3...0.3, using: &random) }),
            ("a held note", tones([[220]], secondsPerChord: 20)),
            ("three seconds of a beat", Array(beat(bpm: 120).prefix(Int(3 * Self.rate)))),
        ]
        for (name, samples) in signals {
            let analysis = try XCTUnwrap(MixdownAnalysis(mixdown: try write(samples)), name)
            XCTAssertNil(analysis.tempo, name)
        }
    }

    func testTheMedianIsTheMiddleOfTheSortedValues() {
        var random = SystemRandomNumberGenerator()
        for count in [1, 2, 3, 4, 7, 100, 1_001, 4_096] {
            let mixed = (0..<count).map { _ in Float.random(in: 0...1, using: &random) }
            for values in [mixed, mixed.sorted(), mixed.sorted(by: >), mixed.map { ($0 * 4).rounded() }, [Float](repeating: 0.5, count: count)] {
                XCTAssertEqual(values.upperMedian, values.sorted()[count / 2], "\(values.count) values")
            }
        }
    }

    func testTheProjectTempoCountsOnlyWhenItFitsThePulse() {
        func finding(heard: Double, sure: Double, project: Double?) -> MixdownAnalysis.Finding<Double>? {
            MixdownAnalysis.finding(MixdownTempo(candidates: [.init(bpm: heard, probability: sure), .init(bpm: 61, probability: 0)]),
                                    projectTempo: project)
        }
        for heard in [70.01, 139.98, 280.1] {
            XCTAssertEqual(finding(heard: heard, sure: 0.3, project: 140), .init(140, isConfirmedByProject: true), "\(heard)")
        }
        // The project of another song, or this song's project after its tempo changed.
        XCTAssertEqual(finding(heard: 143, sure: 0.9, project: 142), .init(143, isConfirmedByProject: false))
        XCTAssertNil(finding(heard: 143, sure: 0.5, project: 142))
        XCTAssertNil(finding(heard: 143, sure: 0.5, project: nil))
    }

    // MARK: Key

    func testChordsGiveTheirKeyInAnyTransposition() throws {
        for shift in [0, 1, 6, 11] {
            // i iv V i: the leading note tells the minor key from its relative major.
            let minor = [[0, 3, 7], [5, 8, 12], [7, 11, 14], [0, 3, 7]], major = [[0, 4, 7], [5, 9, 12], [7, 11, 14], [0, 4, 7]]
            for (chords, mode) in [(minor, MusicalKey.Mode.minor), (major, .major)] {
                let heard = try XCTUnwrap(key(of: chords, shift: shift))
                XCTAssertEqual(heard.best.key, MusicalKey(tonic: shift, mode: mode), "\(shift) \(mode)")
            }
        }
    }

    func testASongOutOfTuneHasTheSameKey() throws {
        let chords = [[0, 3, 7], [5, 8, 12], [7, 11, 14], [0, 3, 7]]
        for cents in [-40.0, 40] {
            XCTAssertEqual(try XCTUnwrap(key(of: chords, shift: 2, cents: cents)).best.key, MusicalKey(tonic: 2, mode: .minor), "\(cents) cents")
        }
    }

    func testWithoutNotesThereIsNoKey() throws {
        XCTAssertNil(try XCTUnwrap(MixdownAnalysis(mixdown: try write([Float](repeating: 0, count: Int(20 * Self.rate))))).key)
        XCTAssertNil(MixdownAnalysis.finding(MixdownKey(odds: [Double](repeating: 1, count: 24)), projectKey: nil))
    }

    func testTheProjectKeyHelpsAnUnsureMixdownAndCannotOverruleASureOne() {
        let fSharpMinor = MusicalKey(tonic: 6, mode: .minor), aMajor = fSharpMinor.relative, cMinor = MusicalKey(tonic: 0, mode: .minor)
        func heard(_ odds: [(MusicalKey, Double)]) -> MixdownKey {
            var all = [Double](repeating: 0.01, count: 24)
            for (key, value) in odds { all[key.tonic + (key.mode == .minor ? 12 : 0)] = value }
            return MixdownKey(odds: all)
        }
        let unsure = heard([(fSharpMinor, 0.4), (aMajor, 0.3), (cMinor, 0.1)])
        XCTAssertNil(MixdownAnalysis.finding(unsure, projectKey: nil))
        XCTAssertEqual(MixdownAnalysis.finding(unsure, projectKey: fSharpMinor), .init(fSharpMinor, isConfirmedByProject: true))
        // A major key is often set for its relative minor, so it settles the notes but not the mode.
        XCTAssertNil(MixdownAnalysis.finding(unsure, projectKey: aMajor))
        XCTAssertEqual(MixdownAnalysis.finding(heard([(fSharpMinor, 0.4), (cMinor, 0.3)]), projectKey: aMajor),
                       .init(fSharpMinor, isConfirmedByProject: true))
        // The scale of a template or of another song.
        XCTAssertNil(MixdownAnalysis.finding(heard([(fSharpMinor, 0.4), (cMinor, 0.02)]), projectKey: cMinor))
        XCTAssertEqual(MixdownAnalysis.finding(heard([(fSharpMinor, 40)]), projectKey: cMinor), .init(fSharpMinor, isConfirmedByProject: false))
    }

    // MARK: File

    func testAFileThatIsNotAudioAndACancelledTaskGiveNoAnalysis() async throws {
        let text = temporaryURL()
        try Data("not audio".utf8).write(to: text)
        XCTAssertNil(MixdownAnalysis(mixdown: text))

        let song = try write(beat(bpm: 120))
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            return MixdownAnalysis(mixdown: song)
        }
        task.cancel()
        let analysis = await task.value
        XCTAssertNil(analysis)
    }

    // MARK: Synthetic songs

    /// 20 seconds: kick on one and three, noise snare on two and four, hats in eighths.
    private func beat(bpm: Double, rate: Double = rate) -> [Float] {
        var random = SeededGenerator(state: 3)
        var samples = [Float](repeating: 0, count: Int(20 * rate))
        func add(at time: Double, seconds: Double, _ sound: (Double) -> Float) {
            let start = Int(time * rate)
            for frame in start..<min(samples.count, start + Int(seconds * rate)) { samples[frame] += sound(Double(frame - start) / rate) }
        }
        let beatLength = 60 / bpm
        for eighth in 0..<Int(20 / beatLength * 2) {
            let time = Double(eighth) * beatLength / 2
            add(at: time, seconds: 0.03) { Float(0.1 * exp(-$0 / 0.008)) * Float.random(in: -1...1, using: &random) }
            if eighth % 4 == 0 { add(at: time, seconds: 0.2) { Float(0.7 * exp(-$0 / 0.05) * sin(2 * .pi * 55 * $0)) } }
            if eighth % 4 == 2 { add(at: time, seconds: 0.15) { Float(0.4 * exp(-$0 / 0.04)) * Float.random(in: -1...1, using: &random) } }
        }
        return samples
    }

    /// Chords over their root as a bass note, semitones above C; every note has four partials.
    private func key(of chords: [[Int]], shift: Int, cents: Double = 0) -> MixdownKey? {
        func hertz(_ note: Int) -> Double { 440 * pow(2, (Double(note + shift - 69) + cents / 100) / 12) }
        let voiced = chords.map { chord in [hertz(chord[0] + 36)] + chord.map { hertz($0 + 60) } }
        let samples = tones(voiced, secondsPerChord: 2)
        return MixdownPitches(MixdownAudio(samples: samples, sampleRate: Self.rate)).flatMap(MixdownKey.init)
    }

    private func tones(_ chords: [[Double]], secondsPerChord: Double) -> [Float] {
        let rate = Self.rate, length = Int(secondsPerChord * rate)
        return chords.flatMap { chord in
            (0..<length).map { frame in
                let time = Double(frame) / rate
                return Float(chord.reduce(0) { sum, hertz in
                    sum + (1...4).reduce(0) { $0 + 0.05 / Double($1) * sin(2 * .pi * hertz * Double($1) * time) }
                })
            }
        }
    }

    private func temporaryURL() -> URL {
        let url = TestAudio.temporaryURL("mixdown-analysis")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func write(_ samples: [Float]) throws -> URL {
        let url = temporaryURL()
        try TestAudio.writeMono(to: url, settings: TestAudio.pcm16Settings(sampleRate: Self.rate), seconds: Double(samples.count) / Self.rate) { frame, _ in samples[frame] }
        return url
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}
