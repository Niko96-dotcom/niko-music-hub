import AVFoundation
import NikoMusicHubKit
import XCTest

final class NativeAudioConverterTests: XCTestCase {
    func testConvertsGeneratedWAVWithNativePath() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("Short Source.wav")
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try writeTestWAV(
            to: sourceURL,
            sampleRate: 48000,
            bitDepth: 16,
            channelCount: 2
        )

        let converter = NativeAudioConverter()
        let result = try await converter.convert(
            ConversionRequest(
                sourceURL: sourceURL,
                outputDirectory: outputDirectory,
                preset: .cubaseDefault,
                sourceType: .wav
            )
        )

        XCTAssertEqual(result.converterPath, .native)
        XCTAssertEqual(result.spec, WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertEqual(result.outputURL.lastPathComponent, "Short Source - 44100Hz 24bit.wav")
        XCTAssertFalse(try outputDirectoryContainsTemporaryWAV(outputDirectory))
    }

    func testRemovesTemporaryFileOnFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("Short Source.wav")
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try writeTestWAV(
            to: sourceURL,
            sampleRate: 48000,
            bitDepth: 16,
            channelCount: 2
        )

        let converter = NativeAudioConverter(
            verifier: WAVOutputVerifier(fileExists: { _ in false })
        )

        do {
            _ = try await converter.convert(
                ConversionRequest(
                    sourceURL: sourceURL,
                    outputDirectory: outputDirectory,
                    preset: .cubaseDefault,
                    sourceType: .wav
                )
            )
            XCTFail("Expected verification failure")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
            XCTAssertFalse(try outputDirectoryContainsTemporaryWAV(outputDirectory))
            XCTAssertFalse(
                FileManager.default.fileExists(
                    atPath: outputDirectory
                        .appendingPathComponent("Short Source - 44100Hz 24bit.wav")
                        .path
                )
            )
        }
    }

    func testMonoConversionMixesBothStereoChannels() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        let preset = AudioPreset(
            sampleRate: 48000,
            bitDepth: 24,
            channelCount: 1,
            channelMode: .mono
        )
        let converter = NativeAudioConverter()

        for (name, activeChannel) in [("Left Only", 0), ("Right Only", 1)] {
            let sourceURL = directory.appendingPathComponent("\(name).wav")
            try writeSingleChannelStereoWAV(to: sourceURL, activeChannel: activeChannel)

            let result = try await converter.convert(
                ConversionRequest(
                    sourceURL: sourceURL,
                    outputDirectory: outputDirectory,
                    preset: preset,
                    sourceType: .wav
                )
            )

            XCTAssertEqual(result.spec.channelCount, 1)
            XCTAssertGreaterThan(
                try peakAmplitude(of: result.outputURL),
                0.1,
                "\(name) source must contribute to the mono mix"
            )
        }
    }

    /// The step size is speed only: every size writes the file that 4096-frame steps write, sample
    /// for sample, also where the step ends inside a resampler or decoder block.
    func testBufferSizeDoesNotChangeTheOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func pcm(_ sampleRate: Double, _ bitDepth: Int, _ channels: Int, isFloat: Bool = false) -> [String: Any] {
            [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: bitDepth,
                AVLinearPCMIsFloatKey: isFloat,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ]
        }
        let sources: [(name: String, settings: [String: Any])] = [
            ("stereo16.wav", pcm(44_100, 16, 2)),
            ("mono24.wav", pcm(48_000, 24, 1)),
            ("float.wav", pcm(48_000, 32, 2, isFloat: true)),
            ("high.wav", pcm(96_000, 24, 2)),
            // To 96 kHz the resampler's last bit depends on the size of the output buffer.
            ("low.wav", pcm(11_025, 24, 2)),
            ("aac.m4a", [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100.0, AVNumberOfChannelsKey: 2])
        ]
        let presets = [
            AudioPreset(sampleRate: 44_100, bitDepth: 16),
            AudioPreset(sampleRate: 48_000, bitDepth: 24, channelCount: 1, channelMode: .mono),
            AudioPreset(sampleRate: 96_000, bitDepth: 32, channelMode: .stereo)
        ]

        for source in sources {
            let sourceURL = directory.appendingPathComponent(source.name)
            // Longer than two of the largest steps, and no multiple of any step.
            try writeNoise(to: sourceURL, settings: source.settings, frameCount: 150_001)
            for (index, preset) in presets.enumerated() {
                func output(framesPerBuffer: AVAudioFrameCount?) async throws -> Data {
                    let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                    let converter = framesPerBuffer.map { NativeAudioConverter(framesPerBuffer: $0) } ?? NativeAudioConverter()
                    let result = try await converter.convert(
                        ConversionRequest(sourceURL: sourceURL, outputDirectory: folder, preset: preset, sourceType: .wav)
                    )
                    defer { try? FileManager.default.removeItem(at: folder) }
                    return try Data(contentsOf: result.outputURL)
                }
                let reference = try await output(framesPerBuffer: 4_096)
                XCTAssertGreaterThan(reference.count, 100_000)
                for framesPerBuffer in [nil, 1_000, 65_536] as [AVAudioFrameCount?] {
                    let candidate = try await output(framesPerBuffer: framesPerBuffer)
                    XCTAssertTrue(
                        candidate == reference,
                        "\(source.name), preset \(index), \(framesPerBuffer.map(String.init) ?? "default") frames"
                    )
                }
            }
        }
    }

    private func writeNoise(to url: URL, settings: [String: Any], frameCount: AVAudioFrameCount) throws {
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount))
        buffer.frameLength = frameCount
        let channels = try XCTUnwrap(buffer.floatChannelData)
        var state: UInt32 = 1
        for channel in 0..<Int(buffer.format.channelCount) {
            for frame in 0..<Int(frameCount) {
                state = state &* 1_664_525 &+ 1_013_904_223
                channels[channel][frame] = Float(Int32(bitPattern: state)) / Float(Int32.max) * 0.5
            }
        }
        try file.write(from: buffer)
    }

    private func writeSingleChannelStereoWAV(to url: URL, activeChannel: Int) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000.0,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frameCount: AVAudioFrameCount = 4_800
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount)
        )
        buffer.frameLength = frameCount
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for frame in 0..<Int(frameCount) {
            let sample = Float(0.5 * sin(2.0 * Double.pi * 440.0 * Double(frame) / 48000.0))
            channels[0][frame] = activeChannel == 0 ? sample : 0
            channels[1][frame] = activeChannel == 1 ? sample : 0
        }
        try file.write(from: buffer)
    }

    private func peakAmplitude(of url: URL) throws -> Float {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)
            )
        )
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            for frame in 0..<Int(buffer.frameLength) {
                peak = max(peak, abs(channels[channel][frame]))
            }
        }
        return peak
    }

    private func outputDirectoryContainsTemporaryWAV(_ outputDirectory: URL) throws -> Bool {
        guard FileManager.default.fileExists(atPath: outputDirectory.path) else {
            return false
        }

        return try FileManager.default.contentsOfDirectory(
            at: outputDirectory,
            includingPropertiesForKeys: nil
        )
        .contains { $0.lastPathComponent.hasSuffix(".tmp.wav") }
    }

    private func writeTestWAV(
        to url: URL,
        sampleRate: Int,
        bitDepth: Int,
        channelCount: AVAudioChannelCount
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: Int(channelCount),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frameCount: AVAudioFrameCount = 2_048
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: frameCount
        ) else {
            XCTFail("Could not create source audio buffer")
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
                    channels[channel][frame] = Float(frame % 64) / 64.0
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
