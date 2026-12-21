import AVFoundation
import NikoMusicHubKit
import XCTest

final class WAVOutputVerifierTests: XCTestCase {
    func testVerifiesMatchingWAVSpec() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("verified.wav")
        try writeTestWAV(
            to: url,
            sampleRate: 44100,
            bitDepth: 24,
            channelCount: 2
        )

        let spec = try WAVOutputVerifier().verify(
            url: url,
            expectedSpec: WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2)
        )

        XCTAssertEqual(spec, WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2))
    }

    func testRejectsMissingFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingURL = directory.appendingPathComponent("missing.wav")

        XCTAssertThrowsError(
            try WAVOutputVerifier().verify(
                url: missingURL,
                expectedSpec: WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2)
            )
        ) { error in
            XCTAssertEqual(error as? WAVOutputVerificationError, .missingFile(missingURL))
        }
    }

    func testRejectsFloatWAVWhenIntegerPCMIsExpected() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("float.wav")
        try writeTestWAV(
            to: url,
            sampleRate: 44100,
            bitDepth: 32,
            channelCount: 2,
            isFloat: true
        )

        XCTAssertThrowsError(
            try WAVOutputVerifier().verify(
                url: url,
                expectedSpec: WAVOutputSpec(sampleRate: 44100, bitDepth: 32, channelCount: 2)
            )
        ) { error in
            XCTAssertEqual(error as? WAVOutputVerificationError, .nonWAVOrPCM(url))
        }
    }

    /// The recorder's one open: the length `AVAudioFile` reports, behind the same checks as `verify`.
    func testVerifiedFrameCountRunsTheSameChecksAsVerify() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("take.wav")
        try writeTestWAV(to: url, sampleRate: 48_000, bitDepth: 24, channelCount: 2)
        let floatURL = directory.appendingPathComponent("float.wav")
        try writeTestWAV(to: floatURL, sampleRate: 48_000, bitDepth: 32, channelCount: 2, isFloat: true)
        let brokenURL = directory.appendingPathComponent("broken.wav")
        try Data("not audio".utf8).write(to: brokenURL)
        let verifier = WAVOutputVerifier()

        let spec = WAVOutputSpec(sampleRate: 48_000, bitDepth: 24, channelCount: 2)
        XCTAssertEqual(try verifier.verifiedFrameCount(url: url, expectedSpec: spec), 512)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 512)

        let refused: [(URL, WAVOutputSpec)] = [
            (url, WAVOutputSpec(sampleRate: 44_100, bitDepth: 24, channelCount: 2)),
            (url, WAVOutputSpec(sampleRate: 48_000, bitDepth: 16, channelCount: 2)),
            (url, WAVOutputSpec(sampleRate: 48_000, bitDepth: 24, channelCount: 1)),
            (floatURL, WAVOutputSpec(sampleRate: 48_000, bitDepth: 32, channelCount: 2)),
            (brokenURL, spec),
            (directory.appendingPathComponent("missing.wav"), spec),
        ]
        for (url, spec) in refused {
            var refusal: WAVOutputVerificationError?
            XCTAssertThrowsError(try verifier.verify(url: url, expectedSpec: spec)) {
                refusal = $0 as? WAVOutputVerificationError
            }
            XCTAssertNotNil(refusal)
            XCTAssertThrowsError(try verifier.verifiedFrameCount(url: url, expectedSpec: spec)) {
                XCTAssertEqual($0 as? WAVOutputVerificationError, refusal)
            }
        }
    }

    private func writeTestWAV(
        to url: URL,
        sampleRate: Int,
        bitDepth: Int,
        channelCount: AVAudioChannelCount,
        isFloat: Bool = false
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: Int(channelCount),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frameCount: AVAudioFrameCount = 512
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: frameCount
        ) else {
            XCTFail("Could not create test WAV buffer")
            return
        }

        buffer.frameLength = frameCount
        fill(buffer)
        try file.write(from: buffer)
    }

    private func fill(_ buffer: AVAudioPCMBuffer) {
        let frameLength = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)

        if let channels = buffer.floatChannelData {
            for channel in 0..<channelCount {
                for frame in 0..<frameLength {
                    channels[channel][frame] = Float(frame % 32) / 32.0
                }
            }
        } else if let channels = buffer.int16ChannelData {
            for channel in 0..<channelCount {
                for frame in 0..<frameLength {
                    channels[channel][frame] = Int16(frame % Int(Int16.max))
                }
            }
        } else if let channels = buffer.int32ChannelData {
            for channel in 0..<channelCount {
                for frame in 0..<frameLength {
                    channels[channel][frame] = Int32(frame % Int(Int16.max))
                }
            }
        }
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
