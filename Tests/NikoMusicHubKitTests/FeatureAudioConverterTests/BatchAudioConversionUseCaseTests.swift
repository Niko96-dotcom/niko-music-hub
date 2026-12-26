import NikoMusicHubKit
import CoreTestSupport
import HubTestSupport
import NikoMusicCore
import XCTest

final class BatchAudioConversionUseCaseTests: XCTestCase {
    func testMissingFFmpegAffectsOnlyOneRow() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let missingHelperFile = makeBatchFile(named: "Needs Helper.flac", type: .flac, in: directory)
        let nativeFile = makeBatchFile(named: "Native.wav", type: .wav, in: directory)
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingConverter { request in
            if request.sourceURL == missingHelperFile.sourceURL {
                throw AudioConversionError.missingFFmpeg(
                    message: "FFmpeg is required for this file. Choose FFmpeg, then convert this file again."
                )
            }
            return makeResult(for: request, converterPath: .native)
        }
        let useCase = makeUseCase(directory: directory, inbox: inbox, converter: converter)

        let outcomes = try await useCase.convert(
            files: [missingHelperFile, nativeFile],
            settings: Self.settings(in: directory),
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(Set(converter.requests.map(\.sourceURL)), [missingHelperFile.sourceURL, nativeFile.sourceURL])
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertEqual(
            outcomes[0].status,
            .failed(
                message: "FFmpeg is required for this file. Choose FFmpeg, then convert this file again.",
                category: .helperUnavailable
            )
        )
        guard case .verified = outcomes[1].status else {
            return XCTFail("Expected native file to continue and verify")
        }
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.metadata["converter"], "Native")
    }

    func testStopAfterCurrentSkipsRemainingRows() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = makeBatchFile(named: "First.wav", type: .wav, in: directory)
        let second = makeBatchFile(named: "Second.wav", type: .wav, in: directory)
        let third = makeBatchFile(named: "Third.wav", type: .wav, in: directory)
        let controller = StopAfterCurrentController()
        let converter = RecordingConverter { request in
            controller.requestStopAfterCurrent()
            let result = makeResult(for: request, converterPath: .native)
            try Data("verified-wav-fixture".utf8).write(to: result.outputURL)
            return result
        }
        let useCase = makeUseCase(
            directory: directory,
            inbox: RecordingOutputInboxStore(),
            converter: converter,
            maximumConcurrentFiles: 1
        )

        let outcomes = try await useCase.convert(
            files: [first, second, third],
            settings: Self.settings(in: directory),
            stopController: controller
        )

        XCTAssertEqual(converter.requests.map(\.sourceURL), [first.sourceURL])
        guard case let .verified(result) = outcomes[0].status else {
            return XCTFail("Expected active row to finish before stopping")
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: result.outputURL.path),
            "Verified WAV must remain after stop-after-current"
        )
        XCTAssertEqual(outcomes[1].status, .skipped)
        XCTAssertEqual(outcomes[2].status, .skipped)
    }

    /// Files finish in reverse order here; everything the user can see keeps the input order.
    func testFilesConvertFourAtATimeAndKeepTheInputOrder() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (1...6).map { makeBatchFile(named: "Song \($0).wav", type: .wav, in: directory) }
        let started = files.map { _ in TestEvent() }
        let release = files.map { _ in TestEvent() }
        let converter = RecordingConverter { request in
            let index = files.firstIndex { $0.sourceURL == request.sourceURL }!
            started[index].signal()
            await release[index].parkUntilSignaled()
            return makeResult(for: request, converterPath: .native)
        }
        let inbox = RecordingOutputInboxStore()
        let updates = UpdateLog()
        let useCase = makeUseCase(directory: directory, inbox: inbox, converter: converter)

        let run = Task {
            try await useCase.convert(files: files, settings: Self.settings(in: directory),
                                      stopController: StopAfterCurrentController(), progress: { updates.append($0) })
        }
        for index in 0..<4 { try await started[index].wait("file \(index + 1) to start") }
        release[3].signal()
        try await started[4].wait("file 5 to take the free place")
        XCTAssertEqual(converter.requests.count, 5)
        release[4].signal()
        try await started[5].wait("file 6 to start")
        for index in [5, 2, 1, 0] { release[index].signal() }
        let outcomes = try await run.value

        XCTAssertEqual(outcomes.map(\.file), files)
        XCTAssertTrue(outcomes.allSatisfy { if case .verified = $0.status { true } else { false } })
        XCTAssertEqual(
            inbox.items.sorted { $0.createdAt < $1.createdAt }.map { $0.metadata["sourceFile"] },
            files.map(\.sourceURL.path)
        )
        let progress = updates.values.map(\.overallProgress)
        XCTAssertEqual(progress, progress.sorted(), "progress never goes back")
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(updates.values.count, 12)
        var inFlight = 0
        let inFlightCounts = updates.values.map { update -> Int in
            inFlight += update.status == .converting ? 1 : -1
            return inFlight
        }
        XCTAssertEqual(inFlightCounts.max(), 4)
    }

    /// Several sources with one name: the same names for the same sources, and the same bytes, as one by one.
    func testNamesAndBytesAreTheSameAsOneByOne() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var files: [BatchAudioConversionFile] = []
        for (folder, name, rate) in [
            ("a", "Take", 44_100), ("b", "Take", 48_000), ("c", "TAKE", 96_000), ("a", "Other", 48_000), ("d", "Take", 88_200),
        ] {
            let parent = directory.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let url = parent.appendingPathComponent("\(name).wav")
            try TestWAV.write(to: url, sampleRate: rate, bitDepth: 24, channelCount: 2)
            files.append(BatchAudioConversionFile(sourceURL: url, sourceType: .wav))
        }

        var results: [[(name: String, bytes: Data)]] = []
        for width in [1, 4] {
            let output = directory.appendingPathComponent("out \(width)", isDirectory: true)
            let useCase = makeUseCase(directory: output, inbox: RecordingOutputInboxStore(),
                                      converter: NativeAudioConverter(), maximumConcurrentFiles: width)
            let outcomes = try await useCase.convert(files: files, settings: Self.settings(in: output),
                                                     stopController: StopAfterCurrentController())
            results.append(try outcomes.map { outcome in
                guard case let .verified(result) = outcome.status else {
                    throw AudioConversionError.conversionFailed("width \(width): \(outcome.status)")
                }
                return (result.outputURL.lastPathComponent, try Data(contentsOf: result.outputURL))
            })
        }
        XCTAssertEqual(results[0].map(\.name), results[1].map(\.name))
        XCTAssertEqual(results[0].map(\.bytes), results[1].map(\.bytes))
        XCTAssertEqual(Set(results[1].map(\.name)).count, files.count)
    }

    func testStopFinishesEveryFileInFlightAndSkipsTheRest() async throws {
        try await assertEndOfRun(expected: [.verified, .verified, .skipped, .skipped]) { controller, _ in
            controller.requestStopAfterCurrent()
        }
    }

    func testCancelEndsEveryFileInFlightAndTheRest() async throws {
        try await assertEndOfRun(expected: [.canceled, .canceled, .canceled, .canceled]) { _, run in run.cancel() }
    }

    private enum End: Equatable { case verified, skipped, canceled, other }

    private func assertEndOfRun(
        expected: [End],
        end: (StopAfterCurrentController, Task<[BatchAudioConversionOutcome], any Error>) -> Void,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = (1...4).map { makeBatchFile(named: "Song \($0).wav", type: .wav, in: directory) }
        let started = TestEvent()
        let release = TestEvent()
        let converter = RecordingConverter { request in
            started.signal()
            await release.parkUntilSignaled()
            try Task.checkCancellation()
            return makeResult(for: request, converterPath: .native)
        }
        let inbox = RecordingOutputInboxStore()
        let useCase = makeUseCase(directory: directory, inbox: inbox, converter: converter, maximumConcurrentFiles: 2)
        let controller = StopAfterCurrentController()
        let run = Task {
            try await useCase.convert(files: files, settings: Self.settings(in: directory), stopController: controller)
        }
        try await started.wait("the first two files to start", times: 2)
        end(controller, run)
        release.signal()
        let ends = try await run.value.map { outcome -> End in
            switch outcome.status {
            case .verified: .verified
            case .skipped: .skipped
            case .canceled: .canceled
            default: .other
            }
        }
        XCTAssertEqual(ends, expected, file: file, line: line)
        XCTAssertEqual(converter.requests.count, 2, "no file starts after the end was asked for", file: file, line: line)
        XCTAssertEqual(inbox.items.count, expected.filter { $0 == .verified }.count, file: file, line: line)
    }

    func testOnlyVerifiedOutputsAreAddedToInbox() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let verified = makeBatchFile(named: "Verified.m4a", type: .m4a, in: directory)
        let failed = makeBatchFile(named: "Failed.mp3", type: .mp3, in: directory)
        let unverified = makeBatchFile(named: "Unverified.wav", type: .wav, in: directory)
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingConverter { request in
            switch request.sourceURL {
            case verified.sourceURL:
                return makeResult(for: request, converterPath: .ffmpeg, channelCount: 1)
            case failed.sourceURL:
                throw AudioConversionError.conversionFailed("decode failed")
            default:
                throw AudioConversionError.verificationFailed("metadata mismatch")
            }
        }
        let useCase = makeUseCase(directory: directory, inbox: inbox, converter: converter)

        _ = try await useCase.convert(
            files: [verified, failed, unverified],
            settings: Self.settings(in: directory),
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(inbox.items.count, 1)
        let item = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual(item.status, .available)
        XCTAssertEqual(item.tool, .wavConverter)
        XCTAssertEqual(item.metadata["sourceFile"], verified.sourceURL.path)
        XCTAssertEqual(item.metadata["sampleRate"], "44100")
        XCTAssertEqual(item.metadata["bitDepth"], "24")
        XCTAssertEqual(item.metadata["channels"], "1")
        XCTAssertEqual(item.metadata["converter"], "FFmpeg")
        XCTAssertEqual(item.metadata["sourceType"], "m4a")
    }

    // B-002: every configured music root stays write-protected for the converter's
    // output while the Vault switch is OFF (browsing hides the Vault roots then).
    func testVaultOffRefusesArchiveOutputAndAliasBeforeAnyConversion() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()

        for destination in fixture.refusedDestinations {
            let inbox = RecordingOutputInboxStore()
            let converter = RecordingConverter { request in
                makeResult(for: request, converterPath: .native)
            }
            let factoryCalls = TestEvent()
            let useCase = BatchAudioConversionUseCase(
                outputInboxStore: inbox,
                converterFactory: { _ in
                    factoryCalls.signal()
                    return converter
                }
            )
            let file = BatchAudioConversionFile(sourceURL: fixture.input, sourceType: .wav)

            do {
                _ = try await useCase.convert(
                    files: [file],
                    settings: fixture.settings(outputFolder: destination.url),
                    stopController: StopAfterCurrentController()
                )
                XCTFail("\(destination.label): conversion into the retained archive must be refused")
            } catch OutputWriteGuardError.outputInsideArchiveRoot {
                // Expected: refused at admission.
            }

            XCTAssertEqual(converter.requests.count, 0, destination.label)
            XCTAssertEqual(factoryCalls.count, 0, destination.label)
            XCTAssertEqual(inbox.items.count, 0, destination.label)
            XCTAssertEqual(try fixture.archiveSnapshot(), before, destination.label)
        }
    }

    func testVaultOffAdmitsOrdinaryOutputFolderNextToProtectedArchive() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingConverter { request in
            makeResult(for: request, converterPath: .native)
        }
        let useCase = BatchAudioConversionUseCase(
            outputInboxStore: inbox,
            converterFactory: { _ in converter }
        )

        let outcomes = try await useCase.convert(
            files: [BatchAudioConversionFile(sourceURL: fixture.input, sourceType: .wav)],
            settings: fixture.settings(outputFolder: fixture.ordinaryOutput),
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(converter.requests.count, 1)
        XCTAssertEqual(
            converter.requests.first?.outputDirectory.standardizedFileURL.path,
            fixture.ordinaryOutput.standardizedFileURL.path
        )
        guard case .verified = outcomes.first?.status else {
            return XCTFail("Expected the ordinary output folder to be admitted")
        }
        XCTAssertEqual(try fixture.archiveSnapshot(), before)
    }

    private func makeUseCase(
        directory: URL,
        inbox: RecordingOutputInboxStore,
        converter: any AudioConverting,
        maximumConcurrentFiles: Int = BatchAudioConversionUseCase.defaultMaximumConcurrentFiles
    ) -> BatchAudioConversionUseCase {
        BatchAudioConversionUseCase(
            outputInboxStore: inbox,
            maximumConcurrentFiles: maximumConcurrentFiles,
            converterFactory: { _ in converter }
        )
    }

    private static func settings(in directory: URL) -> AppSettings {
        AppSettings(outputFolder: StoredFolderLocation(url: directory))
    }

    private func makeBatchFile(
        named name: String,
        type: SupportedAudioFileType,
        in directory: URL
    ) -> BatchAudioConversionFile {
        BatchAudioConversionFile(
            sourceURL: directory.appendingPathComponent(name, isDirectory: false),
            sourceType: type
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubBatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// `@unchecked`: `stored` is read and written only under `lock`.
private final class UpdateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [BatchAudioConversionUpdate] = []

    var values: [BatchAudioConversionUpdate] { lock.withLock { stored } }
    func append(_ update: BatchAudioConversionUpdate) { lock.withLock { stored.append(update) } }
}
