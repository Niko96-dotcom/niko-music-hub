import AppCore
import CoreTestSupport
import FeatureStemSeparation
import Foundation
import HubTestSupport
import XCTest

final class StemSeparationServiceTests: XCTestCase {

    private func makeService(
        backend: MockStemSeparationBackend,
        inbox: FakeOutputInboxStore = FakeOutputInboxStore()
    ) -> (StemSeparationService, JobRunner, FakeOutputInboxStore) {
        let runner = JobRunner()
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: inbox,
            jobRunner: runner
        )
        return (service, runner, inbox)
    }

    func testStartJob_createsOutputFolderUnderConfiguredRoot() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let input = makeInputFile()
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        let outputFolder = backend.requests.first?.outputFolderURL
        XCTAssertEqual(outputFolder?.path.hasPrefix(root.path), true)
        XCTAssertEqual(outputFolder?.path.contains("Stems"), true)
    }

    func testStartJob_doesNotModifySourceFile() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let input = makeInputFile()
        let attributes = try FileManager.default.attributesOfItem(atPath: input.path)
        let modificationDate = attributes[.modificationDate] as? Date

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        _ = service.startJob(request: request)
        try await waitUntilEnded(runner.listJobs().first!, on: runner)

        let newAttributes = try FileManager.default.attributesOfItem(atPath: input.path)
        let newModificationDate = newAttributes[.modificationDate] as? Date
        XCTAssertEqual(newModificationDate, modificationDate)
    }

    func testStartJob_addsVerifiedStemsToOutputInbox() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = FakeOutputInboxStore()
        let (service, runner, _) = makeService(backend: backend, inbox: inbox)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(inbox.items.count, 4)
        XCTAssertEqual(Set(inbox.items.map(\.sourceToolID.rawValue)), ["stem-separation"])
        XCTAssertTrue(inbox.items.allSatisfy { $0.status == .available })
    }

    func testStartJob_prefixesStemFilenamesWithSourceTitle() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = FakeOutputInboxStore()
        let (service, runner, _) = makeService(backend: backend, inbox: inbox)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4, title: "Neon Hook")

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        let names = Set(inbox.items.map(\.fileURL.lastPathComponent))
        XCTAssertEqual(names, [
            "Neon Hook - Vocals.wav",
            "Neon Hook - Drums.wav",
            "Neon Hook - Bass.wav",
            "Neon Hook - Other.wav"
        ])
        XCTAssertTrue(inbox.items.allSatisfy { FileManager.default.fileExists(atPath: $0.fileURL.path) })
    }

    func testStartJob_longMultibyteTitle_keepsFolderAndStemNamesWithinAPFSLimit() async throws {
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = FakeOutputInboxStore()
        let (service, runner, _) = makeService(backend: backend, inbox: inbox)
        // About 237 bytes, like a long yt-dlp file name with a Japanese title and emoji.
        let title = String(repeating: "夜明けの歌", count: 14) + " 🎶🎶🎶 [dQw4w9WgXcQ]"
        let request = StemSeparationRequest(
            inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: .experimental6, title: title
        )
        backend.filesToWrite = StemSeparationPreset.experimental6.expectedStemRoles.map { ($0, "\($0.rawValue).wav") }

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .completed)
        let folder = try XCTUnwrap(backend.requests.first?.outputFolderURL)
        XCTAssertTrue(folder.lastPathComponent.utf8.count <= 255)
        XCTAssertTrue(folder.lastPathComponent.hasPrefix("夜明けの歌"))
        XCTAssertEqual(inbox.items.count, 6)
        XCTAssertTrue(inbox.items.allSatisfy { $0.fileURL.lastPathComponent.hasPrefix("夜明けの歌") })
        XCTAssertTrue(inbox.items.allSatisfy { $0.fileURL.lastPathComponent.utf8.count <= 255 })
    }

    func testStartJob_failedBackend_doesNotAddInboxItems() async throws {
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: "mock failure")

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = FakeOutputInboxStore()
        let (service, runner, _) = makeService(backend: backend, inbox: inbox)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(runner.job(id: job.id)?.state, .failed)
    }

    func testStartJob_canceledBackend_leavesNoRunFolder() async throws {
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .canceled

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, runner, inbox) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        let runFolder = try XCTUnwrap(backend.requests.first?.outputFolderURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runFolder.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: runFolder.deletingLastPathComponent().path).isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testStartJob_failedBackendThatLeftOnlyEmptySubfolders_leavesNoRunFolder() async throws {
        let backend = MockStemSeparationBackend()
        backend.foldersToCreate = ["htdemucs/input"]
        backend.requestedResult = .failed(message: "mock failure")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .failed)
        let runFolder = try XCTUnwrap(backend.requests.first?.outputFolderURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: runFolder.path))
    }

    func testStartJob_canceledBackendAfterWritingAStem_keepsRunFolderAndStem() async throws {
        let backend = MockStemSeparationBackend()
        backend.foldersToCreate = ["htdemucs/input"]
        backend.filesToWrite = [(.vocals, "vocals.wav")]
        backend.requestedResult = .canceled

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        let runFolder = try XCTUnwrap(backend.requests.first?.outputFolderURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: runFolder.appendingPathComponent("vocals.wav").path))
    }

    func testStartJob_publishesCompleteSetToRealInboxInOneWrite() async throws {
        for preset in [StemSeparationPreset.fast4, .experimental6] {
            let backend = MockStemSeparationBackend()
            backend.filesToWrite = preset.expectedStemRoles.map { ($0, "\($0.rawValue).wav") }
            backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
            let inbox = try makeRealInbox()
            let runner = JobRunner()
            let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

            let job = service.startJob(request: StemSeparationRequest(
                inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: preset, title: "Neon Hook"
            ))
            try await waitUntilEnded(job, on: runner)

            let finished = try XCTUnwrap(runner.job(id: job.id))
            XCTAssertEqual(finished.state, .completed)
            XCTAssertEqual(finished.outputFileURLs.count, preset.expectedStemRoles.count)
            let rows = try inbox.listItems()
            XCTAssertEqual(rows.count, preset.expectedStemRoles.count)
            XCTAssertEqual(Set(rows.map { $0.metadata["role"] ?? "" }), Set(preset.expectedStemRoles.map(\.rawValue)))
        }
    }

    func testStartJob_failedInboxWrite_leavesNoRowsKeepsFilesAndNamesFolder_thenRetryPublishesSetOnce() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let inbox = FailingBatchInboxStore(underlying: try makeRealInbox())
        let runner = JobRunner()
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let request = StemSeparationRequest(inputURL: makeInputFile(), destination: .noProtectedRoots(at: root), preset: .fast4)

        let failedJob = service.startJob(request: request)
        try await waitUntilEnded(failedJob, on: runner)

        let failed = try XCTUnwrap(runner.job(id: failedJob.id))
        let folder = try XCTUnwrap(backend.requests.first?.outputFolderURL)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.outputFileURLs.isEmpty)
        XCTAssertTrue(failed.message.contains(folder.path))
        XCTAssertEqual(inbox.singleAddCalls, 0)
        XCTAssertTrue(try inbox.listItems().isEmpty)
        let survivors = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(survivors.count, 4)

        inbox.failBatches = false
        for _ in 0..<2 {
            let job = service.startJob(request: request)
            try await waitUntilEnded(job, on: runner)
            XCTAssertEqual(runner.job(id: job.id)?.state, .completed)
        }
        // Each run separates into its own folder; the failed run left no rows behind,
        // so two successful runs hold exactly one row per stem each.
        let rows = try inbox.listItems()
        XCTAssertEqual(rows.count, 8)
        XCTAssertEqual(Set(rows.map(\.fileURL)).count, 8)
    }

    func testStartJob_typedHelperFailureWithChangedWording_marksJobFailedWithReason() async throws {
        let backend = MockStemSeparationBackend()
        let customWording = "custom demucs helper blown up (code 9) XYZ"
        backend.requestedResult = .failed(message: customWording, reason: .helperUnavailable)

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        let finished = try XCTUnwrap(runner.job(id: job.id))
        XCTAssertEqual(finished.state, .failed)
        XCTAssertEqual(finished.message, customWording)
        XCTAssertEqual(finished.failureReason, .helperUnavailable)
    }

    func testStartJob_untypedSameMissingBody_hasNilReason() async throws {
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: StemSeparationHelperCopy.missingBody)

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let (service, runner, _) = makeService(backend: backend)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        let finished = try XCTUnwrap(runner.job(id: job.id))
        XCTAssertEqual(finished.state, .failed)
        XCTAssertEqual(finished.message, StemSeparationHelperCopy.missingBody)
        XCTAssertNil(finished.failureReason)
    }

    func testStartJob_actualMissingExecutableBackend_marksJobFailedWithHelperReason() async throws {
        let emptyLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let backend = DemucsMLXBackend(
            settings: HelperToolSettings(),
            commandBuilder: DemucsMLXCommandBuilder(locator: emptyLocator),
            runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let runner = JobRunner()
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: FakeOutputInboxStore(),
            jobRunner: runner
        )
        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        let finished = try XCTUnwrap(runner.job(id: job.id))
        XCTAssertEqual(finished.state, .failed)
        XCTAssertEqual(finished.message, StemSeparationHelperCopy.missingBody)
        XCTAssertEqual(finished.failureReason, .helperUnavailable)
    }

    func testStartJob_missingStems_marksJobFailed() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let inbox = FakeOutputInboxStore()
        let (service, runner, _) = makeService(backend: backend, inbox: inbox)
        let request = StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4)

        let job = service.startJob(request: request)
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .failed)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testStartJob_uniqueFoldersForRepeatedRuns() async throws {
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])

        let input = makeInputFile()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let (service, runner, _) = makeService(backend: backend)

        let first = service.startJob(request: StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4))
        let second = service.startJob(request: StemSeparationRequest(inputURL: input, destination: .noProtectedRoots(at: root), preset: .fast4))

        try await waitUntilEnded(first, on: runner)
        try await waitUntilEnded(second, on: runner)

        let folders = backend.requests.map(\.outputFolderURL.path)
        XCTAssertEqual(Set(folders).count, 2)
    }

    func testStartJob_rejectsSymlinkResolvedArchiveRootBeforeCreatingDirectoryOrStartingBackend() async throws {
        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("stem-output-guard-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let configuredArchiveAlias = base.appendingPathComponent("configured-archive", isDirectory: true)
        let input = base.appendingPathComponent("input.wav")
        defer { try? fileManager.removeItem(at: base) }
        try fileManager.createDirectory(at: archive, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: configuredArchiveAlias, withDestinationURL: archive)
        fileManager.createFile(atPath: input.path, contents: Data("input".utf8))

        let backend = MockStemSeparationBackend()
        let runner = JobRunner()
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: FakeOutputInboxStore(),
            jobRunner: runner
        )

        let job = service.startJob(
            request: StemSeparationRequest(inputURL: input, destination: .protecting([configuredArchiveAlias], output: archive), preset: .fast4)
        )
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .failed)
        XCTAssertTrue(backend.requests.isEmpty)
        XCTAssertFalse(fileManager.fileExists(atPath: archive.appendingPathComponent("Stems", isDirectory: true).path))
    }

    // B-002: every configured music root stays write-protected for stem output while the
    // Vault switch is OFF. The guard is built from those settings, as the app builds it.
    func testStartJob_vaultOffRefusesArchiveOutputAndAliasBeforeDirectoryOrBackend() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()

        for destination in fixture.refusedDestinations {
            let settings = fixture.settings(outputFolder: destination.url)
            let backend = MockStemSeparationBackend()
            let inbox = FakeOutputInboxStore()
            let runner = JobRunner()
            let service = StemSeparationService(
                backend: backend,
                outputInboxStore: inbox,
                jobRunner: runner
            )

            let job = service.startJob(
                request: StemSeparationRequest(
                    inputURL: fixture.input,
                    destination: ToolOutputDestination(settings: settings),
                    preset: .fast4
                )
            )
            try await waitUntilEnded(job, on: runner)

            XCTAssertEqual(runner.job(id: job.id)?.state, .failed, "\(destination.label)")
            XCTAssertTrue(backend.requests.isEmpty, "\(destination.label)")
            XCTAssertTrue(inbox.items.isEmpty, "\(destination.label)")
            XCTAssertEqual(try fixture.archiveSnapshot(), before, "\(destination.label)")
        }
    }

    func testStartJob_vaultOffAdmitsOrdinaryOutputFolderNextToProtectedArchive() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()
        let settings = fixture.settings(outputFolder: fixture.ordinaryOutput)
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let runner = JobRunner()
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: FakeOutputInboxStore(),
            jobRunner: runner
        )

        let job = service.startJob(
            request: StemSeparationRequest(
                inputURL: fixture.input,
                destination: ToolOutputDestination(settings: settings),
                preset: .fast4
            )
        )
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(backend.requests.count, 1)
        let outputFolder = backend.requests.first?.outputFolderURL
        XCTAssertEqual(outputFolder?.standardizedFileURL.path.hasPrefix(fixture.ordinaryOutput.standardizedFileURL.path), true)
        XCTAssertEqual(try fixture.archiveSnapshot(), before)
    }

    func testCancelingJob_terminatesDemucsProcessRunner() async throws {
        let fileManager = FileManager.default
        let outputRoot = fileManager.temporaryDirectory
            .appendingPathComponent("stem-cancel-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: outputRoot) }

        let processRunner = BlockingCancellationAwareProcessRunner()
        let executable = URL(fileURLWithPath: "/usr/local/bin/demucs-mlx")
        let locator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { $0 == executable.path }
        )
        let backend = DemucsMLXBackend(
            settings: HelperToolSettings(demucsMlx: executable),
            commandBuilder: DemucsMLXCommandBuilder(locator: locator),
            runner: processRunner
        )
        let operationReturned = TestEvent()
        let runner = JobRunner(taskFinished: { _ in operationReturned.signal() })
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: FakeOutputInboxStore(),
            jobRunner: runner
        )

        let job = service.startJob(
            request: StemSeparationRequest(
                inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
                destination: .noProtectedRoots(at: outputRoot),
                preset: .fast4
            )
        )

        try await processRunner.started.wait("the demucs process")
        XCTAssertTrue(processRunner.didStart)

        runner.cancelJob(id: job.id)

        do {
            try await processRunner.terminated.wait("the cancel at the process runner")
        } catch {
            // Keep a regression failure from leaving its intentionally blocking fake running.
            backend.cancel()
            throw error
        }

        XCTAssertTrue(processRunner.cancellationRequested)
        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        // Esc and the page's Cancel both reach `cancelJob`, which marks the job canceled at once;
        // the run folder goes once the job's operation has returned, which the runner announces.
        try await operationReturned.wait("the canceled job's operation to return")
        XCTAssertFalse(runner.hasUnfinishedWork)
        if let outputDirectory = processRunner.outputDirectory {
            XCTAssertFalse(fileManager.fileExists(atPath: outputDirectory.path))
            XCTAssertTrue(try fileManager.contentsOfDirectory(atPath: outputDirectory.deletingLastPathComponent().path).isEmpty)
        } else {
            XCTFail("The process runner did not receive the demucs output directory.")
        }
    }
}

private func makeRealInbox() throws -> JSONOutputInboxStore {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("StemInboxTests-\(UUID().uuidString)", isDirectory: true)
    return JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
}

/// Delegates to a real store but can refuse whole-batch writes, like a failed save.
private final class FailingBatchInboxStore: OutputInboxStore, @unchecked Sendable {
    struct Refused: Error {}
    private let underlying: JSONOutputInboxStore
    private let lock = NSLock()
    private var refuse = true
    private var singleCalls = 0

    init(underlying: JSONOutputInboxStore) { self.underlying = underlying }

    var failBatches: Bool {
        get { lock.withLock { refuse } }
        set { lock.withLock { refuse = newValue } }
    }
    var singleAddCalls: Int { lock.withLock { singleCalls } }

    func listItems() throws -> [OutputInboxItem] { try underlying.listItems() }
    func addItem(_ item: OutputInboxItem) throws {
        lock.withLock { singleCalls += 1 }
        try underlying.addItem(item)
    }
    func addItems(_ items: [OutputInboxItem]) throws {
        if failBatches { throw Refused() }
        try underlying.addItems(items)
    }
    func updateItem(_ item: OutputInboxItem) throws { try underlying.updateItem(item) }
    func refreshAvailability() throws { try underlying.refreshAvailability() }
}

private func makeInputFile() -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
    FileManager.default.createFile(atPath: url.path, contents: Data("input".utf8))
    return url
}

private final class BlockingCancellationAwareProcessRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ExternalProcessResult, any Error>?
    private var didReceiveCancellation = false
    private var recordedOutputDirectory: URL?
    /// Signaled when the process starts and when its cancellation arrives.
    let started = TestEvent()
    let terminated = TestEvent()

    var didStart: Bool { started.hasHappened }
    var cancellationRequested: Bool { lock.withLock { didReceiveCancellation } }
    var outputDirectory: URL? { lock.withLock { recordedOutputDirectory } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        try await run(request, onStandardOutput: { _ in }, onStandardError: { _ in })
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        lock.withLock {
            if let outputArgumentIndex = request.arguments.firstIndex(of: "--out"),
               request.arguments.indices.contains(outputArgumentIndex + 1) {
                recordedOutputDirectory = URL(
                    fileURLWithPath: request.arguments[outputArgumentIndex + 1],
                    isDirectory: true
                )
            }
        }
        started.signal()

        return try await withTaskCancellationHandler(operation: {
            try await self.waitForTermination()
        }, onCancel: {
            self.terminateProcess()
        })
    }

    private func waitForTermination() async throws -> ExternalProcessResult {
        try await withCheckedThrowingContinuation { continuation in
            let cancelImmediately = lock.withLock { () -> Bool in
                if didReceiveCancellation {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if cancelImmediately {
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func terminateProcess() {
        let continuation = lock.withLock { () -> CheckedContinuation<ExternalProcessResult, any Error>? in
            didReceiveCancellation = true
            let continuation = self.continuation
            self.continuation = nil
            return continuation
        }
        terminated.signal()
        continuation?.resume(throwing: CancellationError())
    }
}

final class FakeOutputInboxStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [OutputInboxItem] = []

    var items: [OutputInboxItem] { lock.withLock { stored } }

    func listItems() throws -> [OutputInboxItem] { lock.withLock { stored } }

    func addItem(_ item: OutputInboxItem) throws {
        lock.withLock { stored.append(item) }
    }

    func updateItem(_ item: OutputInboxItem) throws {
        lock.withLock {
            if let index = stored.firstIndex(where: { $0.id == item.id }) {
                stored[index] = item
            }
        }
    }

    func refreshAvailability() throws {
        lock.withLock {
            stored = stored.map { item in
                var copy = item
                if FileManager.default.fileExists(atPath: item.fileURL.path) {
                    copy.status = .available
                } else {
                    copy.status = .missing
                }
                return copy
            }
        }
    }
}
