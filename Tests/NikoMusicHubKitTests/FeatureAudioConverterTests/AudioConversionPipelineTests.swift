import AVFoundation
import NikoMusicHubKit
import HubTestSupport
import XCTest

final class AudioConversionPipelineTests: XCTestCase {
    private func locator(executables: Set<String>) -> HelperToolLocator {
        HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [URL(fileURLWithPath: "/fixture/bin", isDirectory: true)],
            isExecutable: { executables.contains($0) }
        )
    }

    func testFailedHealthCheckIsNotCachedSoLaterFileCanRetry() async throws {
        let runner = FlakyHealthRunner()
        let fixtureURL = URL(fileURLWithPath: "/fixture/bin/ffmpeg")
        // First call fails (missing), second succeeds. Locator always resolves.
        let checker = HelperToolProbe(
            runner: runner,
            locator: locator(executables: [fixtureURL.path])
        )
        let ffmpegResult = ConversionResult(
            sourceURL: URL(fileURLWithPath: "/tmp/A.flac"),
            outputURL: URL(fileURLWithPath: "/tmp/out/A.wav"),
            spec: WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: 2),
            converterPath: .ffmpeg
        )
        let factory = RecordingFFmpegFactory(converter: RecordingConverter(result: .success(ffmpegResult)))
        let pipeline = AudioConversionPipeline(
            native: RecordingConverter(result: .failure(AudioConversionError.unsupportedSourceType(URL(fileURLWithPath: "/tmp/x")))),
            helperSettings: HelperToolSettings(ffmpeg: nil),
            ffmpegConverterFactory: factory.makeConverter,
            helperProbe: checker
        )
        do {
            _ = try await pipeline.convert(makeRequest(sourceName: "A.flac", sourceType: .flac))
            XCTFail("Expected FFmpeg unavailable")
        } catch let error as AudioConversionError {
            guard case .missingFFmpeg = error else {
                XCTFail("Expected missingFFmpeg, got \(error)")
                return
            }
            XCTAssertEqual(error.failureCategory, .helperUnavailable)
        }
        runner.shouldSucceed = true
        _ = try await pipeline.convert(makeRequest(sourceName: "B.flac", sourceType: .flac))
        XCTAssertEqual(runner.runCount, 2)
        XCTAssertEqual(factory.callCount, 1)
    }

    func testMissingFFmpegProducesRecoverableMessage() async throws {
        let request = makeRequest(sourceName: "Needs FFmpeg.mp3", sourceType: .mp3)
        let native = RecordingConverter(result: .failure(AudioConversionError.conversionFailed("native failed")))
        let pipeline = AudioConversionPipeline(
            native: native,
            helperSettings: HelperToolSettings(ffmpeg: nil),
            ffmpegConverterFactory: nil,
            helperProbe: HelperToolProbe(
                runner: ScriptedProcessRunner(.success(
                    ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
                )),
                locator: locator(executables: [])
            )
        )

        do {
            _ = try await pipeline.convert(request)
            XCTFail("Expected missing FFmpeg error")
        } catch let error as AudioConversionError {
            XCTAssertEqual(
                error,
                .missingFFmpeg(
                    message: "FFmpeg is required for this file. Choose FFmpeg, then convert this file again."
                )
            )
        }
    }

    func testUnreadableSourceErrorFallsBackToFFmpeg() async throws {
        let request = makeRequest(sourceName: "Read Error.wav")
        let readError = NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
        let native = RecordingConverter(result: .failure(readError))
        let factory = RecordingFFmpegFactory(
            converter: RecordingConverter(result: .failure(AudioConversionError.conversionFailed("ffmpeg ran")))
        )
        let pipeline = makePipeline(native: native, factory: factory)

        do {
            _ = try await pipeline.convert(request)
            XCTFail("Expected the FFmpeg result")
        } catch let error as AudioConversionError {
            XCTAssertEqual(error, .conversionFailed("ffmpeg ran"))
        }
        XCTAssertEqual(factory.callCount, 1)
    }

    func testReadOnlyOutputFolderKeepsNativeErrorWithoutFFmpegFallback() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubPipelineTests-\(UUID().uuidString)", isDirectory: true)
        let outputDirectory = directory.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outputDirectory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        let sourceURL = directory.appendingPathComponent("Read Only.wav")
        do {
            let sourceFile = try AVAudioFile(forWriting: sourceURL, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000.0,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: sourceFile.processingFormat, frameCapacity: 1_024))
            buffer.frameLength = 1_024
            try sourceFile.write(from: buffer)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: outputDirectory.path)

        let factory = RecordingFFmpegFactory(
            converter: RecordingConverter(result: .failure(AudioConversionError.conversionFailed("unused")))
        )
        let pipeline = AudioConversionPipeline(
            native: NativeAudioConverter(),
            helperSettings: HelperToolSettings(ffmpeg: nil),
            ffmpegConverterFactory: factory.makeConverter,
            helperProbe: HelperToolProbe(
                runner: ScriptedProcessRunner(.success(
                    ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
                )),
                locator: locator(executables: [])
            )
        )

        do {
            _ = try await pipeline.convert(ConversionRequest(
                sourceURL: sourceURL,
                outputDirectory: outputDirectory,
                preset: .cubaseDefault,
                sourceType: .wav
            ))
            XCTFail("Expected native write error")
        } catch {
            XCTAssertFalse(error is AudioConversionError, "Native write error was replaced: \(error)")
        }
        XCTAssertEqual(factory.callCount, 0)
    }

    private func makePipeline(
        native: RecordingConverter,
        factory: RecordingFFmpegFactory
    ) -> AudioConversionPipeline {
        let ffmpegURL = URL(fileURLWithPath: "/fixture/bin/ffmpeg")
        return AudioConversionPipeline(
            native: native,
            helperSettings: HelperToolSettings(ffmpeg: ffmpegURL),
            ffmpegConverterFactory: factory.makeConverter,
            helperProbe: HelperToolProbe(
                runner: ScriptedProcessRunner(.success(
                    ExternalProcessResult(
                        exitCode: 0,
                        standardOutput: "ffmpeg version 8.1",
                        standardError: ""
                    )
                )),
                locator: locator(executables: [ffmpegURL.path])
            )
        )
    }

    private func makeRequest(
        sourceName: String,
        sourceType: SupportedAudioFileType = .wav
    ) -> ConversionRequest {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubPipelineTests", isDirectory: true)
        return ConversionRequest(
            sourceURL: directory.appendingPathComponent(sourceName),
            outputDirectory: directory.appendingPathComponent("out", isDirectory: true),
            preset: .cubaseDefault,
            sourceType: sourceType
        )
    }
}

private final class RecordingFFmpegFactory: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: any AudioConverting
    private var urls: [URL] = []

    var callCount: Int {
        lock.withLock { urls.count }
    }

    init(converter: any AudioConverting) {
        self.converter = converter
    }

    func makeConverter(ffmpegURL: URL) -> any AudioConverting {
        lock.withLock {
            urls.append(ffmpegURL)
        }
        return converter
    }
}

private final class FlakyHealthRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var succeed = false

    var shouldSucceed: Bool {
        get { lock.withLock { succeed } }
        set { lock.withLock { succeed = newValue } }
    }

    var runCount: Int { lock.withLock { count } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { count += 1 }
        let shouldSucceed: Bool = lock.withLock { self.succeed }
        if shouldSucceed {
            return ExternalProcessResult(exitCode: 0, standardOutput: "ffmpeg version 8.1", standardError: "")
        }
        return ExternalProcessResult(exitCode: 1, standardOutput: "", standardError: "missing")
    }
}
