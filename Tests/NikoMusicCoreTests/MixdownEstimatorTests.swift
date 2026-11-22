import AVFoundation
import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// `MixdownBPMEstimator` and `MixdownKeyEstimator` over the fixture WAV and synthetic click, kick and tone files.
final class MixdownEstimatorTests: XCTestCase {
    // MARK: BPM

    func testEstimateDoesNotTrapOnFixtureWav() throws {
        try CubaseFixtures.ensureGenerated()
        let url = CubaseFixtures.archiveRoot
            .appendingPathComponent("90s Rave/Mixdown/Graffiti master.wav")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "Required fixture WAV is missing")
        guard FileManager.default.fileExists(atPath: url.path) else { return }

        _ = MixdownBPMEstimator.estimate(url: url)
    }

    func testSlowClickTracksReturnTempo() throws {
        for bpm in [60.0, 45.0] {
            let url = try writeClickTrack(bpm: bpm, firstOnset: 0.5, seconds: 12)
            defer { try? FileManager.default.removeItem(at: url) }
            let estimate = try XCTUnwrap(MixdownBPMEstimator.estimate(url: url), "No BPM for \(bpm)")
            XCTAssertEqual(estimate.bpm, bpm, accuracy: 0.5)
        }
    }

    func testDecayingKickTrackReturnsTempo() throws {
        let url = try writeClickTrack(bpm: 100, firstOnset: 0.5, seconds: 12, kick: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let estimate = try XCTUnwrap(MixdownBPMEstimator.estimate(url: url), "No BPM for decaying kicks")
        XCTAssertEqual(estimate.bpm, 100, accuracy: 1.0)
    }

    // MARK: Key

    func testEstimatesKeyForHighSampleRateMixdown() throws {
        // At 96 kHz the 70 Hz autocorrelation lag (1371 frames) exceeds the 1024-frame
        // analysis window; the estimator used to return nil for every such file.
        for sampleRate in [48_000.0, 96_000.0] {
            let url = try writeSineWAV(frequency: 440, sampleRate: sampleRate, seconds: 4)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertNotNil(MixdownKeyEstimator.estimate(url: url), "no key at \(Int(sampleRate)) Hz")
        }
    }

    func testKeyLabelMatchesTonicOfPureTone() throws {
        // The key profile was rotated the wrong way, so a pure A came out as "D# major"
        // and a pure D as "A# major".
        for (frequency, expected) in [(440.0, "A major"), (293.66, "D major"), (392.0, "G major")] {
            let url = try writeSineWAV(frequency: frequency, sampleRate: 48_000, seconds: 4)
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertEqual(MixdownKeyEstimator.estimate(url: url)?.key, expected, "\(frequency) Hz")
        }
    }

    func testDiatonicMajorScaleIsNotReportedAsRelativeMinor() throws {
        // The profile match was a raw dot product, so the larger minor profile won and a
        // flat C-major scale came out as "A minor".
        let scale = [261.63, 293.66, 329.63, 349.23, 392.0, 440.0, 493.88]
        let url = try writeToneSequenceWAV(frequencies: scale, sampleRate: 48_000, seconds: 4)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(MixdownKeyEstimator.estimate(url: url)?.key, "C major")
    }

    // MARK: Synthetic files

    private func writeClickTrack(bpm: Double, firstOnset: Double, seconds: Double, kick: Bool = false) throws -> URL {
        let sampleRate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let frames = Int(sampleRate * seconds)
        // Kick: 55 Hz sine with a 30 ms decay, 150 ms long.
        let clickLength = Int(sampleRate * (kick ? 0.15 : 0.005))
        var samples = [Float](repeating: 0, count: frames)
        var beat = firstOnset
        while beat < seconds {
            let start = Int(beat * sampleRate)
            for index in start..<min(start + clickLength, frames) {
                if kick {
                    let time = Double(index - start) / sampleRate
                    samples[index] = Float(0.8 * exp(-time / 0.03) * sin(2 * .pi * 55 * time + .pi / 2))
                } else {
                    samples[index] = 0.8
                }
            }
            beat += 60.0 / bpm
        }
        let url = TestAudio.temporaryURL("click")
        try TestAudio.writeMono(to: url, settings: format.settings, seconds: seconds) { frame, _ in samples[frame] }
        return url
    }

    private func writeToneSequenceWAV(frequencies: [Double], sampleRate: Double, seconds: Double) throws -> URL {
        let url = TestAudio.temporaryURL("key-estimator")
        let framesPerTone = Int(sampleRate * seconds) / frequencies.count
        var phase = 0.0
        try TestAudio.writeMono(to: url, settings: TestAudio.pcm16Settings(sampleRate: sampleRate), seconds: seconds) { frame, _ in
            let frequency = frequencies[min(frame / framesPerTone, frequencies.count - 1)]
            defer { phase += 2 * Double.pi * frequency / sampleRate }
            return Float(0.5 * sin(phase))
        }
        return url
    }

    private func writeSineWAV(frequency: Double, sampleRate: Double, seconds: Double) throws -> URL {
        let url = TestAudio.temporaryURL("key-estimator")
        try TestAudio.writeMono(to: url, settings: TestAudio.pcm16Settings(sampleRate: sampleRate), seconds: seconds) { frame, _ in
            Float(0.5 * sin(2 * Double.pi * frequency * Double(frame) / sampleRate))
        }
        return url
    }
}
