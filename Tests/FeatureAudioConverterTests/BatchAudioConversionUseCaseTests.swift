import AppCore
import FeatureAudioConverter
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
        let converter = RecordingBatchConverter { request in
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
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(converter.requests.map(\.sourceURL), [missingHelperFile.sourceURL, nativeFile.sourceURL])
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
        let converter = RecordingBatchConverter { request in
            controller.requestStopAfterCurrent()
            let result = makeResult(for: request, converterPath: .native)
            try Data("verified-wav-fixture".utf8).write(to: result.outputURL)
            return result
        }
        let useCase = makeUseCase(
            directory: directory,
            inbox: RecordingOutputInboxStore(),
            converter: converter
        )

        let outcomes = try await useCase.convert(
            files: [first, second, third],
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

    func testOnlyVerifiedOutputsAreAddedToInbox() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let verified = makeBatchFile(named: "Verified.m4a", type: .m4a, in: directory)
        let failed = makeBatchFile(named: "Failed.mp3", type: .mp3, in: directory)
        let unverified = makeBatchFile(named: "Unverified.wav", type: .wav, in: directory)
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingBatchConverter { request in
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
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(inbox.items.count, 1)
        let item = try XCTUnwrap(inbox.items.first)
        XCTAssertEqual(item.status, .available)
        XCTAssertEqual(item.sourceToolID, "wav-converter")
        XCTAssertEqual(item.metadata["sourceFile"], verified.sourceURL.path)
        XCTAssertEqual(item.metadata["sampleRate"], "44100")
        XCTAssertEqual(item.metadata["bitDepth"], "24")
        XCTAssertEqual(item.metadata["channels"], "1")
        XCTAssertEqual(item.metadata["converter"], "FFmpeg")
        XCTAssertEqual(item.metadata["sourceType"], "m4a")
    }

    func testMissingFFmpegChangedWordingStillMapsHelperUnavailable() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = makeBatchFile(named: "Needs Helper.flac", type: .flac, in: directory)
        let customWording = "custom helper blown up (code 9) XYZ"
        let converter = RecordingBatchConverter { _ in
            throw AudioConversionError.missingFFmpeg(message: customWording)
        }
        let useCase = makeUseCase(directory: directory, inbox: RecordingOutputInboxStore(), converter: converter)

        let outcomes = try await useCase.convert(
            files: [file],
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(outcomes.count, 1)
        guard case let .failed(message, category) = outcomes[0].status else {
            return XCTFail("Expected failed status, got \(outcomes[0].status)")
        }
        XCTAssertEqual(message, customWording)
        XCTAssertEqual(category, .helperUnavailable)
    }

    func testVerificationFailedMapsSemanticCategory() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = makeBatchFile(named: "Verify.wav", type: .wav, in: directory)
        let converter = RecordingBatchConverter { _ in
            throw AudioConversionError.verificationFailed("checksum drift XYZ")
        }
        let useCase = makeUseCase(directory: directory, inbox: RecordingOutputInboxStore(), converter: converter)

        let outcomes = try await useCase.convert(
            files: [file],
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(outcomes.count, 1)
        guard case let .failed(_, category) = outcomes[0].status else {
            return XCTFail("Expected failed status, got \(outcomes[0].status)")
        }
        XCTAssertEqual(category, .verificationFailed)
    }

    func testGenericFailureWithHelperLookingTextHasNoHelperRecovery() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = makeBatchFile(named: "Generic.wav", type: .wav, in: directory)
        let second = makeBatchFile(named: "HelperLook.wav", type: .wav, in: directory)
        let converter = RecordingBatchConverter { request in
            if request.sourceURL == first.sourceURL {
                throw AudioConversionError.conversionFailed("verification stage exploded XYZ")
            }
            throw AudioConversionError.conversionFailed("FFmpeg is required — choose ffmpeg XYZ")
        }
        let useCase = makeUseCase(directory: directory, inbox: RecordingOutputInboxStore(), converter: converter)

        let outcomes = try await useCase.convert(
            files: [first, second],
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(outcomes.count, 2)
        for outcome in outcomes {
            guard case let .failed(_, category) = outcome.status else {
                return XCTFail("Expected failed status, got \(outcome.status)")
            }
            XCTAssertNil(category, "Text-matched generic failure must not gain helper recovery")
        }
    }

    func testInboxAddFailureReturnsVerifiedHandoffWarning() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let file = makeBatchFile(named: "Verified.m4a", type: .m4a, in: directory)
        let inbox = RecordingOutputInboxStore(addError: FixtureOutputInboxError.forced)
        let converter = RecordingBatchConverter { request in
            makeResult(for: request, converterPath: .ffmpeg)
        }
        let useCase = makeUseCase(directory: directory, inbox: inbox, converter: converter)

        let outcomes = try await useCase.convert(
            files: [file],
            stopController: StopAfterCurrentController()
        )

        XCTAssertEqual(outcomes.count, 1)
        guard case let .verifiedWithHandoffWarning(result, message) = outcomes[0].status else {
            return XCTFail("Expected verified handoff warning, got \(outcomes[0].status)")
        }
        XCTAssertEqual(result.outputURL.pathExtension, "wav")
        XCTAssertTrue(message.contains("Output Inbox"))
        XCTAssertEqual(inbox.items.count, 0)
    }

    // B-002: every configured music root stays write-protected for the converter's
    // output while the Vault switch is OFF (browsing hides the Vault roots then).
    func testVaultOffRefusesArchiveOutputAndAliasBeforeAnyConversion() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()

        for destination in fixture.refusedDestinations {
            let inbox = RecordingOutputInboxStore()
            let converter = RecordingBatchConverter { request in
                makeResult(for: request, converterPath: .native)
            }
            let factoryCalls = VaultOffCallCounter()
            let useCase = BatchAudioConversionUseCase(
                settingsStore: FixtureSettingsStore(settings: fixture.settings(outputFolder: destination.url)),
                outputInboxStore: inbox,
                converterFactory: { _ in
                    factoryCalls.increment()
                    return converter
                }
            )
            let file = BatchAudioConversionFile(sourceURL: fixture.input, sourceType: .wav)

            do {
                _ = try await useCase.convert(files: [file], stopController: StopAfterCurrentController())
                XCTFail("\(destination.label): conversion into the retained archive must be refused")
            } catch OutputWriteGuardError.outputInsideArchiveRoot {
                // Expected: refused at admission.
            }

            XCTAssertEqual(converter.requests.count, 0, destination.label)
            XCTAssertEqual(factoryCalls.value, 0, destination.label)
            XCTAssertEqual(inbox.items.count, 0, destination.label)
            XCTAssertEqual(try fixture.archiveSnapshot(), before, destination.label)
        }
    }

    func testUnreadableSettingsRefuseTheRunWithThePlainSentence() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "BatchAudioConversionUseCaseTests.unreadable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8), forKey: "nikoMusicHub.settings")
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingBatchConverter { request in
            makeResult(for: request, converterPath: .native)
        }
        let useCase = BatchAudioConversionUseCase(
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            outputInboxStore: inbox,
            converterFactory: { _ in converter }
        )

        do {
            _ = try await useCase.convert(
                files: [makeBatchFile(named: "Loop.wav", type: .wav, in: directory)],
                stopController: StopAfterCurrentController()
            )
            XCTFail("a run must never start on default settings")
        } catch {
            XCTAssertEqual(error as? AudioConverterSettingsError, .unreadable)
            XCTAssertEqual(error.localizedDescription, AudioConverterCopy.settingsUnreadable)
        }
        XCTAssertTrue(converter.requests.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testVaultOffAdmitsOrdinaryOutputFolderNextToProtectedArchive() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()
        let inbox = RecordingOutputInboxStore()
        let converter = RecordingBatchConverter { request in
            makeResult(for: request, converterPath: .native)
        }
        let useCase = BatchAudioConversionUseCase(
            settingsStore: FixtureSettingsStore(settings: fixture.settings(outputFolder: fixture.ordinaryOutput)),
            outputInboxStore: inbox,
            converterFactory: { _ in converter }
        )

        let outcomes = try await useCase.convert(
            files: [BatchAudioConversionFile(sourceURL: fixture.input, sourceType: .wav)],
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
        converter: RecordingBatchConverter
    ) -> BatchAudioConversionUseCase {
        BatchAudioConversionUseCase(
            settingsStore: FixtureSettingsStore(
                settings: AppSettings(outputFolder: StoredFolderLocation(url: directory))
            ),
            outputInboxStore: inbox,
            converterFactory: { _ in converter }
        )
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

private func makeResult(
    for request: ConversionRequest,
    converterPath: AudioConverterPath,
    channelCount: Int = 2
) -> ConversionResult {
    ConversionResult(
        sourceURL: request.sourceURL,
        outputURL: request.outputDirectory
            .appendingPathComponent(request.sourceURL.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("wav"),
        spec: WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: channelCount),
        converterPath: converterPath
    )
}

private struct FixtureSettingsStore: SettingsStore {
    var settings: AppSettings

    func loadSettings() throws -> AppSettings {
        settings
    }

    func saveSettings(_ settings: AppSettings) throws {}

    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {}
}

private final class RecordingOutputInboxStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private let addError: Error?
    private var storedItems: [OutputInboxItem] = []

    init(addError: Error? = nil) {
        self.addError = addError
    }

    var items: [OutputInboxItem] {
        lock.withLock { storedItems }
    }

    func listItems() throws -> [OutputInboxItem] {
        items
    }

    func addItem(_ item: OutputInboxItem) throws {
        if let addError {
            throw addError
        }
        lock.withLock {
            storedItems.append(item)
        }
    }

    func updateItem(_ item: OutputInboxItem) throws {}

    func refreshAvailability() throws {}
}

private enum FixtureOutputInboxError: LocalizedError {
    case forced

    var errorDescription: String? {
        "forced inbox failure"
    }
}

private final class RecordingBatchConverter: AudioConverting, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (ConversionRequest) async throws -> ConversionResult
    private var storedRequests: [ConversionRequest] = []

    var requests: [ConversionRequest] {
        lock.withLock { storedRequests }
    }

    init(handler: @escaping @Sendable (ConversionRequest) async throws -> ConversionResult) {
        self.handler = handler
    }

    func convert(_ request: ConversionRequest) async throws -> ConversionResult {
        lock.withLock {
            storedRequests.append(request)
        }
        return try await handler(request)
    }
}
