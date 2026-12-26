import AVFoundation
import NikoMusicHubKit
import HubTestSupport
import XCTest

final class FFmpegAudioConverterTests: XCTestCase {
    func testBuildsSafeArgumentsForTwentyFourBitWAV() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("Source File.wav")
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try writeTestWAV(to: sourceURL, sampleRate: 44100, bitDepth: 16, channelCount: 2)

        let runner = ScriptedProcessRunner { request in
            try writeTestWAV(
                to: URL(fileURLWithPath: request.arguments.last ?? ""),
                sampleRate: 44100,
                bitDepth: 24,
                channelCount: 2
            )
            return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
        }
        let ffmpegURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        let converter = FFmpegAudioConverter(ffmpegURL: ffmpegURL, runner: runner)

        let result = try await converter.convert(
            ConversionRequest(
                sourceURL: sourceURL,
                outputDirectory: outputDirectory,
                preset: .cubaseDefault,
                sourceType: .wav
            )
        )

        let request = try XCTUnwrap(runner.requests.first)
        XCTAssertEqual(request.executableURL, ffmpegURL)
        XCTAssertEqual(
            request.arguments,
            [
                "-hide_banner",
                "-nostdin",
                "-y",
                "-i",
                sourceURL.path,
                "-vn",
                "-ar",
                "44100",
                "-ac",
                "2",
                "-c:a",
                "pcm_s24le",
                request.arguments.last ?? ""
            ]
        )
        XCTAssertTrue((request.arguments.last ?? "").hasSuffix(".tmp.wav"))
        XCTAssertEqual(result.converterPath, .ffmpeg)
        XCTAssertEqual(result.spec, WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2))
        XCTAssertEqual(result.outputURL.lastPathComponent, "Source File - 44100Hz 24bit.wav")
    }

    func testNonZeroExitThrowsConversionError() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("Broken.mp3")
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try Data("source".utf8).write(to: sourceURL)
        let converter = FFmpegAudioConverter(
            ffmpegURL: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            runner: ScriptedProcessRunner { _ in
                ExternalProcessResult(exitCode: 2, standardOutput: "", standardError: "decode failed")
            }
        )
        var preset = AudioPreset.cubaseDefault
        preset.channelMode = .stereo

        do {
            _ = try await converter.convert(
                ConversionRequest(
                    sourceURL: sourceURL,
                    outputDirectory: outputDirectory,
                    preset: preset,
                    sourceType: .mp3
                )
            )
            XCTFail("Expected FFmpeg failure")
        } catch let error as AudioConversionError {
            XCTAssertEqual(
                error,
                .conversionFailed("FFmpeg exited with code 2: decode failed")
            )
        }
    }

    func testVerificationCallAfterSuccessMovesFinalOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let sourceURL = directory.appendingPathComponent("Verified.m4a")
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try Data("source".utf8).write(to: sourceURL)
        let runner = ScriptedProcessRunner { request in
            try writeTestWAV(
                to: URL(fileURLWithPath: request.arguments.last ?? ""),
                sampleRate: 44100,
                bitDepth: 24,
                channelCount: 2
            )
            return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
        }
        let converter = FFmpegAudioConverter(
            ffmpegURL: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
            runner: runner
        )
        var preset = AudioPreset.cubaseDefault
        preset.channelMode = .stereo

        let result = try await converter.convert(
            ConversionRequest(
                sourceURL: sourceURL,
                outputDirectory: outputDirectory,
                preset: preset,
                sourceType: .m4a
            )
        )

        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertFalse(try outputDirectoryContainsTemporaryWAV(outputDirectory))
    }

    func testUsesTheMatchingPCMCodecForEachBitDepthTheConverterOffers() async throws {
        for (bitDepth, codec) in [(16, "pcm_s16le"), (32, "pcm_s32le")] {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }

            let sourceURL = directory.appendingPathComponent("Source File.wav")
            let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
            try writeTestWAV(to: sourceURL, sampleRate: 44100, bitDepth: 16, channelCount: 1)
            var preset = AudioPreset.cubaseDefault
            preset.bitDepth = bitDepth

            let runner = ScriptedProcessRunner { request in
                try writeTestWAV(
                    to: URL(fileURLWithPath: request.arguments.last ?? ""),
                    sampleRate: 44100,
                    bitDepth: bitDepth,
                    channelCount: 1
                )
                return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
            }
            let converter = FFmpegAudioConverter(
                ffmpegURL: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
                runner: runner
            )

            let result = try await converter.convert(
                ConversionRequest(
                    sourceURL: sourceURL,
                    outputDirectory: outputDirectory,
                    preset: preset,
                    sourceType: .wav
                )
            )

            XCTAssertEqual(runner.requests.first?.arguments.dropLast().last, codec)
            XCTAssertEqual(result.spec.bitDepth, bitDepth)
        }
    }

    func testPreserveMonoStereoProbesFFmpegWhenNativeCannotReadSource() async throws {
        let cases: [(name: String, probeLine: String, channels: UInt32)] = [
            ("Mono Source", "44100 Hz, mono, fltp", 1),
            ("Quad Source", "48000 Hz, quad, fltp", 2),
        ]
        for testCase in cases {
            let directory = try makeTemporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }

            let sourceURL = directory.appendingPathComponent("\(testCase.name).mp3")
            let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
            try Data("source".utf8).write(to: sourceURL)
            let runner = ScriptedProcessRunner { request in
                if request.arguments.last == sourceURL.path {
                    return ExternalProcessResult(
                        exitCode: 1,
                        standardOutput: "",
                        standardError: "Input #0, mp3, from '\(testCase.name).mp3':\n  Stream #0:0: Audio: mp3, \(testCase.probeLine)"
                    )
                }

                try writeTestWAV(
                    to: URL(fileURLWithPath: request.arguments.last ?? ""),
                    sampleRate: 44100,
                    bitDepth: 24,
                    channelCount: testCase.channels
                )
                return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
            }
            let converter = FFmpegAudioConverter(
                ffmpegURL: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
                runner: runner
            )

            let result = try await converter.convert(
                ConversionRequest(
                    sourceURL: sourceURL,
                    outputDirectory: outputDirectory,
                    preset: .cubaseDefault,
                    sourceType: .mp3
                )
            )

            XCTAssertEqual(runner.requests.count, 2, testCase.name)
            XCTAssertEqual(
                runner.requests[0].arguments, ["-hide_banner", "-nostdin", "-i", sourceURL.path], testCase.name
            )
            let channelArgumentIndex = try XCTUnwrap(runner.requests[1].arguments.firstIndex(of: "-ac"))
            XCTAssertEqual(runner.requests[1].arguments[channelArgumentIndex + 1], "\(testCase.channels)", testCase.name)
            XCTAssertEqual(result.spec.channelCount, Int(testCase.channels), testCase.name)
        }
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

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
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
