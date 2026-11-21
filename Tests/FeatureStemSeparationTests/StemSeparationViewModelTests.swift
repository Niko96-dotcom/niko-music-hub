import AppCore
import CoreTestSupport
@testable import FeatureStemSeparation
import Foundation
import HubTestSupport
import XCTest

@MainActor
final class StemSeparationViewModelTests: XCTestCase {

    private func makeViewModel(
        settingsStore: any SettingsStore = FakeSettingsStore(),
        outputInbox: OutputInboxModel? = nil,
        jobRunner: JobRunner = JobRunner(),
        youtubeWorkflow: YouTubeStemSeparationWorkflow? = nil
    ) -> StemSeparationViewModel {
        let outputInbox = outputInbox ?? OutputInboxModel(store: FakeOutputInboxStore())
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: outputInbox,
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: outputInbox.store,
            jobRunner: jobRunner
        )
        return StemSeparationViewModel(context: context, service: service, youtubeWorkflow: youtubeWorkflow)
    }

    /// A model over a real store at a temp path, wired as `AppComposition` wires the app's.
    private func makeJSONOutputInbox() -> OutputInboxModel {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("StemSeparationViewModelTests-\(UUID().uuidString)")
            .appendingPathComponent("output-inbox.json")
        return OutputInboxModel { onDidChange in
            JSONOutputInboxStore(storageURL: url, onDidChange: onDidChange)
        }
    }

    /// The shell builds the pane through the app's `HubToolSessions` with `make(context:)`, as
    /// `HubToolViews` does. A rebuilt pane (a reopened main window) gets the same view model, so
    /// queued files and a running separation survive (ported from the feature's session test).
    func testARebuiltPaneKeepsTheViewModelOfItsFirstVisit() {
        let context = ToolContext.testing(
            settingsStore: FakeSettingsStore(),
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: FakeOutputInboxStore()),
            jobRunner: JobRunner(),
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let sessions = HubToolSessions()
        var builds = 0
        func paneModel() -> StemSeparationViewModel {
            let model = sessions.model(for: .stemSeparation) {
                builds += 1
                return StemSeparationViewModel.make(context: context)
            }
            _ = StemSeparationView(viewModel: model)
            return model
        }

        let first = paneModel()
        first.selectedPreset = .fast4
        let rebuilt = paneModel()

        XCTAssertIdentical(first, rebuilt)
        XCTAssertEqual(rebuilt.selectedPreset, .fast4)
        XCTAssertEqual(builds, 1)
    }

    func testInit_defaultsToQualityPreset() {
        let vm = makeViewModel()

        XCTAssertEqual(vm.selectedPreset, .best4)
    }

    func testHandleDrop_setsDroppedFileURLForAudioFile() {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        XCTAssertEqual(vm.handleDrop(urls: [url]), true)
        XCTAssertEqual(vm.droppedFileURL, url)
    }

    func testHandleDrop_rejectsNonAudioFile() {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.txt")
        XCTAssertEqual(vm.handleDrop(urls: [url]), false)
        XCTAssertNotNil(vm.errorMessage)
    }

    func testCanAcceptDrop_isFalseForTxtAndTrueForWav() {
        let vm = makeViewModel()
        let txt = URL(fileURLWithPath: "/Users/music/song.txt")
        let wav = URL(fileURLWithPath: "/Users/music/song.wav")
        XCTAssertEqual(vm.canAcceptDrop(urls: [txt]), false)
        XCTAssertEqual(vm.canAcceptDrop(urls: [wav]), true)
    }

    func testTestStartSeparationUsesLatestHelperPath() async throws {
        let settingsStore = FakeSettingsStore()
        XCTAssertNil(settingsStore.stored.helperTools.demucsMlx)

        let fileManager = FileManager.default
        let scratch = fileManager.temporaryDirectory
            .appendingPathComponent("nmh-065-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }

        let fixtureAudio = scratch.appendingPathComponent("fixture.wav")
        fileManager.createFile(atPath: fixtureAudio.path, contents: Data("RIFF".utf8))
        let helperURL = scratch.appendingPathComponent("demucs-mlx")
        fileManager.createFile(atPath: helperURL.path, contents: Data())
        try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)
        let outputRoot = scratch.appendingPathComponent("output", isDirectory: true)
        try fileManager.createDirectory(at: outputRoot, withIntermediateDirectories: true)

        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let processRunner = StubStemProcessRunner()
        let backend = DemucsMLXBackend(
            commandBuilder: DemucsMLXCommandBuilder(locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: []
            )),
            runner: processRunner,
            settingsProvider: {
                try settingsStore.loadSettings().helperTools
            }
        )
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: inbox,
            jobRunner: jobRunner
        )
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let vm = StemSeparationViewModel(context: context, service: service)
        XCTAssertNil(backend.configuredDemucsURL)

        _ = vm.handleDrop(urls: [fixtureAudio])
        try settingsStore.updateSettings { settings in
            settings.helperTools.demucsMlx = helperURL
            settings.outputFolder = StoredFolderLocation(url: outputRoot)
        }

        vm.startSeparation()

        try await waitUntil("the separation's end", on: vm) { !vm.isRunning }

        XCTAssertEqual(vm.outputFolderURL, outputRoot)
        XCTAssertEqual(backend.configuredDemucsURL, helperURL)
        XCTAssertEqual(processRunner.lastExecutableURL, helperURL)
    }

    func testStartSeparation_enqueuesJobAndObservesProgress() async throws {
        let vm = makeViewModel(outputInbox: makeJSONOutputInbox())
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        _ = vm.handleDrop(urls: [url])

        vm.startSeparation()

        XCTAssertEqual(vm.isRunning, true)
        XCTAssertNotNil(vm.currentJobID)

        try await waitUntil("the separation's end", on: vm) { !vm.isRunning }

        // No refresh call: the service's write reaches the page through the store's change signal.
        try await waitUntil("the four stems listed", on: vm.outputInbox) { vm.recentOutputs.count == 4 }
    }

    func testStartYouTubeSeparation_requiresYouTubeURL() {
        let vm = makeViewModel()
        vm.youtubeURLText = "https://example.com/song"

        vm.startYouTubeSeparation()

        XCTAssertEqual(vm.errorMessage, "Paste a valid YouTube URL.")
        XCTAssertEqual(vm.isRunning, false)
    }

    func testYoutubeURLValidationRejectsDeceptiveHosts() {
        XCTAssertTrue(StemSeparationViewModel.isApprovedYouTubeHost("youtube.com"))
        XCTAssertTrue(StemSeparationViewModel.isApprovedYouTubeHost("music.youtube.com"))
        XCTAssertTrue(StemSeparationViewModel.isApprovedYouTubeHost("youtu.be"))
        XCTAssertFalse(StemSeparationViewModel.isApprovedYouTubeHost("notyoutube.com"))
        XCTAssertFalse(StemSeparationViewModel.isApprovedYouTubeHost("youtube.com.evil.example"))
        XCTAssertFalse(StemSeparationViewModel.isApprovedYouTubeHost("evilyoutu.be"))
    }

    func testStartYouTubeSeparation_enqueuesWorkflowJob() async throws {
        let runner = JobRunner()
        let inbox = makeJSONOutputInbox()
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox.store, jobRunner: runner)
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: FakeViewModelYouTubeAudioDownloader(),
            stemService: service,
            jobRunner: runner
        )
        let vm = makeViewModel(outputInbox: inbox, jobRunner: runner, youtubeWorkflow: workflow)
        vm.youtubeURLText = "https://youtu.be/test"

        vm.startYouTubeSeparation()

        XCTAssertEqual(vm.isRunning, true)
        XCTAssertNotNil(vm.currentJobID)

        try await waitUntil("the YouTube separation's end", on: vm) { !vm.isRunning }

        try await waitUntil("the four stems listed", on: vm.outputInbox) { vm.recentOutputs.count == 4 }
    }

    func testCancelSeparation_stopsRunningJob() async throws {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        _ = vm.handleDrop(urls: [url])

        vm.startSeparation()
        let id = vm.currentJobID
        XCTAssertNotNil(id)

        vm.cancelSeparation()

        try await waitUntil("the canceled separation's end", on: vm) { !vm.isRunning }

        XCTAssertTrue(vm.statusMessage.contains("Canceled") || vm.errorMessage != nil || vm.statusMessage.contains("complete"))
    }

    /// Esc / ⌘. (HubCancelCommands) route a stem job through ShellJobStatusCenter to
    /// JobRunner.cancelJob — the pane's Cancel path. The pane must return to idle and
    /// keep stems the backend already wrote (user guide promise), for file and YouTube jobs.
    func testEscapeCancel_returnsPaneToIdleAndKeepsWrittenStems() async throws {
        for youtube in [false, true] {
            let fileManager = FileManager.default
            let scratch = fileManager.temporaryDirectory
                .appendingPathComponent("nmh-stem-esc-\(UUID().uuidString)", isDirectory: true)
            try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
            defer { try? fileManager.removeItem(at: scratch) }

            let settingsStore = FakeSettingsStore()
            settingsStore.stored.outputFolder = StoredFolderLocation(url: scratch)
            let inbox = FakeOutputInboxStore()
            let runner = JobRunner()
            let center = ShellJobStatusCenter(jobRunner: runner)
            let backend = BlockingAfterFirstStemBackend()
            let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
            let workflow = YouTubeStemSeparationWorkflow(
                downloader: FakeViewModelYouTubeAudioDownloader(),
                stemService: service,
                jobRunner: runner
            )
            let context = ToolContext.testing(
                settingsStore: settingsStore,
                preferences: InMemoryPreferenceStore(),
                outputInbox: OutputInboxModel(store: inbox),
                jobRunner: runner,
                fileActions: FixtureFileActions(),
                diagnostics: FakeDiagnostics(),
                processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
            )
            let vm = StemSeparationViewModel(context: context, service: service, youtubeWorkflow: workflow)

            if youtube {
                vm.youtubeURLText = "https://youtu.be/test"
                vm.startYouTubeSeparation()
            } else {
                _ = vm.handleDrop(urls: [scratch.appendingPathComponent("song.wav")])
                vm.startSeparation()
            }
            let jobID = try XCTUnwrap(vm.currentJobID)

            try await backend.wroteStem.wait("the first stem")
            let writtenStem = try XCTUnwrap(backend.writtenStemURL)
            try await waitUntil("the job in the jobs strip", on: center) {
                center.jobs.contains(where: { $0.id == jobID.uuidString })
            }

            // Route as Esc does on the real feature's pane: the feature says that its pane
            // keeps Esc, the job says that it is a stem separation of this tool.
            let routed = InAppJobCancelRouting.escapeJobs(selectedTool: .stemSeparation, in: center.jobs)
            XCTAssertEqual(routed.map(\.id), [jobID.uuidString])
            XCTAssertTrue(routed.map(\.displayLine).allSatisfy { $0.hasPrefix("Separating “") })
            XCTAssertEqual(InAppJobCancelRouting.commandPeriodJobs(in: center.jobs).map(\.id), [jobID.uuidString])
            for status in routed {
                center.cancel(id: status.cancelActionID ?? status.id)
            }

            try await waitUntil("the canceled separation's end", on: vm) { !vm.isRunning }
            XCTAssertEqual(runner.job(id: jobID)?.state, .canceled)
            XCTAssertEqual(vm.isRunning, false)
            XCTAssertNil(vm.currentJobID)
            XCTAssertEqual(vm.statusMessage, "Canceled.")
            XCTAssertNil(vm.errorMessage)
            XCTAssertEqual(vm.canStart, !youtube)
            XCTAssertTrue(backend.cancelRequested)
            XCTAssertTrue(fileManager.fileExists(atPath: writtenStem.path))
        }
    }

    func testRecentOutputs_filtersByToolID() async throws {
        let inbox = FakeOutputInboxStore()
        let stemItem = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/vocals.wav"),
            sourceToolID: HubTool.stemSeparation,
            status: .available,
            metadata: ["role": "vocals"]
        )
        let otherItem = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/song.wav"),
            sourceToolID: .wavConverter,
            status: .available
        )
        try inbox.addItem(stemItem)
        try inbox.addItem(otherItem)

        let vm = makeViewModel(outputInbox: OutputInboxModel(store: inbox))
        vm.outputInbox.requestRefresh(.snapshot)
        await vm.outputInbox.waitForIdle()

        XCTAssertEqual(vm.recentOutputs.count, 1)
        XCTAssertEqual(vm.recentOutputs.first?.id, stemItem.id)
    }

    func testRecentOutputs_sortsNewestFirst() async throws {
        let inbox = FakeOutputInboxStore()
        let older = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/older.wav"),
            sourceToolID: HubTool.stemSeparation,
            status: .available
        )
        let newer = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/newer.wav"),
            sourceToolID: HubTool.stemSeparation,
            status: .available
        )
        try inbox.addItem(older)
        try inbox.addItem(newer)

        let vm = makeViewModel(outputInbox: OutputInboxModel(store: inbox))
        vm.outputInbox.requestRefresh(.snapshot)
        await vm.outputInbox.waitForIdle()

        XCTAssertEqual(vm.recentOutputs.first?.id, newer.id)
    }

    func testCanStart_isFalseWhileHelperNeedsSetup() async throws {
        let emptyLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let settingsStore = FakeSettingsStore()
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            helperHealth: HelperToolHealth(
                probe: HelperToolProbe(runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()), locator: emptyLocator),
                appSettings: AppSettingsObserver(store: settingsStore)
            )
        )
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: jobRunner)
        let vm = StemSeparationViewModel(
            context: context,
            service: service
        )
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])
        XCTAssertEqual(vm.canStart, true)
        vm.refreshHelperHealth()
        try await waitUntil("the missing helper's answer", on: vm) { vm.helperNeedsSetup || vm.errorMessage != nil }
        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.canStart, false)
        XCTAssertEqual(vm.errorMessage, StemSeparationHelperCopy.missingBody)
        XCTAssertNil(vm.helperSetupDiagnostic)
    }

    func testYoutubeStartIsRefusedWhileHelperNeedsSetup() async throws {
        let emptyLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let settingsStore = FakeSettingsStore()
        let inbox = FakeOutputInboxStore()
        let runner = JobRunner()
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: FakeViewModelYouTubeAudioDownloader(),
            stemService: service,
            jobRunner: runner
        )
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: runner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            helperHealth: HelperToolHealth(
                probe: HelperToolProbe(runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()), locator: emptyLocator),
                appSettings: AppSettingsObserver(store: settingsStore)
            )
        )
        let vm = StemSeparationViewModel(
            context: context,
            service: service,
            youtubeWorkflow: workflow
        )
        vm.youtubeURLText = "https://youtu.be/test"
        XCTAssertEqual(vm.canStartYouTube, true)
        vm.refreshHelperHealth()
        try await waitUntil("the missing helper's answer", on: vm) { vm.helperNeedsSetup }
        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.canStartYouTube, false)

        vm.startYouTubeSeparation()

        XCTAssertEqual(vm.isRunning, false)
        XCTAssertNil(vm.currentJobID)
        XCTAssertTrue(runner.listJobs().isEmpty)
    }

    func testUnusableHealth_setsDiagnosticInsteadOfMissingSentence() async throws {
        let executable = URL(fileURLWithPath: "/fixture/bin/demucs-mlx")
        let fixtureLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [executable.deletingLastPathComponent()],
            isExecutable: { $0 == executable.path }
        )
        struct FailingRunner: ExternalProcessRunning {
            func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
                .init(exitCode: 1, standardOutput: "", standardError: "boom line1\nline2")
            }
        }
        let settingsStore = FakeSettingsStore()
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            helperHealth: HelperToolHealth(
                probe: HelperToolProbe(runner: FailingRunner(), locator: fixtureLocator),
                appSettings: AppSettingsObserver(store: settingsStore)
            )
        )
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: jobRunner)
        let vm = StemSeparationViewModel(
            context: context,
            service: service
        )
        vm.refreshHelperHealth()
        try await waitUntil("the broken helper's answer", on: vm) { vm.helperNeedsSetup }
        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.errorMessage, "demucs-mlx could not start: boom line1")

        XCTAssertEqual(vm.helperSetupDiagnostic, "demucs-mlx could not start: boom line1")

        // Drops change errorMessage but must not change the card's cause.
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/notes.txt")])
        XCTAssertEqual(vm.helperSetupDiagnostic, "demucs-mlx could not start: boom line1")
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])
        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.helperSetupDiagnostic, "demucs-mlx could not start: boom line1")

        let card = StemSeparationView.helperMissingCard(diagnostic: vm.helperSetupDiagnostic)
        XCTAssertEqual(card.label, StemSeparationHelperCopy.unusableLabel)
        XCTAssertEqual(card.body, "demucs-mlx could not start: boom line1")
        let missingCard = StemSeparationView.helperMissingCard(diagnostic: nil)
        XCTAssertEqual(missingCard.label, StemSeparationHelperCopy.missingLabel)
        XCTAssertEqual(missingCard.body, StemSeparationHelperCopy.missingBody)
    }

    func testStartFailureMessage_namesPythonExceptionLineAndRedactsHome() {
        let home = NSHomeDirectory()
        let traceback = """
        Traceback (most recent call last):
          File "\(home)/.local/bin/demucs-mlx", line 5, in <module>
            from demucs_mlx.cli import main
        ModuleNotFoundError: No module named 'mlx' (from \(home)/.local/lib)
        """
        let message = StemSeparationViewModel.startFailureMessage(from: traceback)
        XCTAssertEqual(message, "demucs-mlx could not start: ModuleNotFoundError: No module named 'mlx' (from ~/.local/lib)")
    }

    func testLocalHelperFailureWithChangedWordingSetsSetup() async throws {
        let customWording = "custom demucs helper blown up (code 9) XYZ"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = FakeSettingsStore()
        settingsStore.stored.outputFolder = StoredFolderLocation(url: root)
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: customWording, reason: .helperUnavailable)
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: jobRunner)
        let vm = StemSeparationViewModel(context: context, service: service)
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])

        vm.startSeparation()
        try await waitUntil("the failed separation's end", on: vm) { !vm.isRunning }

        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.errorMessage, customWording)
        XCTAssertEqual(jobRunner.listJobs().first?.failureReason, .helperUnavailable)
    }

    func testYoutubeHelperFailureWithChangedWordingSetsSetup() async throws {
        let customWording = "custom demucs helper blown up (code 9) XYZ"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = FakeSettingsStore()
        settingsStore.stored.outputFolder = StoredFolderLocation(url: root)
        let inbox = FakeOutputInboxStore()
        let runner = JobRunner()
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: customWording, reason: .helperUnavailable)
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: FakeViewModelYouTubeAudioDownloader(),
            stemService: service,
            jobRunner: runner
        )
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: runner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let localBackend = MockStemSeparationBackend()
        localBackend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let localService = StemSeparationService(backend: localBackend, outputInboxStore: inbox, jobRunner: runner)
        let vm = StemSeparationViewModel(context: context, service: localService, youtubeWorkflow: workflow)
        vm.youtubeURLText = "https://youtu.be/test"

        vm.startYouTubeSeparation()
        try await waitUntil("the failed YouTube separation's end", on: vm) { !vm.isRunning }

        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.errorMessage, customWording)
    }

    func testUntypedSameMissingBodyDoesNotSetSetup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = FakeSettingsStore()
        settingsStore.stored.outputFolder = StoredFolderLocation(url: root)
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: StemSeparationHelperCopy.missingBody)
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: jobRunner)
        let vm = StemSeparationViewModel(context: context, service: service)
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])

        vm.startSeparation()
        try await waitUntil("the failed separation's end", on: vm) { !vm.isRunning }

        XCTAssertEqual(vm.errorMessage, StemSeparationHelperCopy.missingBody)
        XCTAssertEqual(vm.helperNeedsSetup, false)
        XCTAssertNil(jobRunner.listJobs().first?.failureReason)
    }

    func testHelperReadyClearsOnlyHelperErrorPreservesUnrelated() async throws {
        let executable = URL(fileURLWithPath: "/fixture/bin/demucs-mlx")
        let fixtureLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [executable.deletingLastPathComponent()],
            isExecutable: { $0 == executable.path }
        )
        struct ReadyRunner: ExternalProcessRunning {
            func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
                .init(exitCode: 0, standardOutput: "model\tinfo", standardError: "")
            }
        }
        let readyChecker = HelperToolProbe(runner: ReadyRunner(), locator: fixtureLocator)

        // Helper error is cleared by ready health.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = FakeSettingsStore()
        settingsStore.stored.outputFolder = StoredFolderLocation(url: root)
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            helperHealth: HelperToolHealth(
                probe: readyChecker,
                appSettings: AppSettingsObserver(store: settingsStore)
            )
        )
        let backend = MockStemSeparationBackend()
        backend.requestedResult = .failed(message: "custom helper down XYZ", reason: .helperUnavailable)
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: jobRunner)
        let vm = StemSeparationViewModel(context: context, service: service)
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])
        vm.startSeparation()
        try await waitUntil("the failed separation's end", on: vm) { !vm.isRunning }
        XCTAssertEqual(vm.helperNeedsSetup, true)
        XCTAssertEqual(vm.errorMessage, "custom helper down XYZ")

        vm.refreshHelperHealth()
        try await waitUntil("the ready helper's answer", on: vm) { !vm.helperNeedsSetup }
        XCTAssertEqual(vm.helperNeedsSetup, false)
        XCTAssertNil(vm.errorMessage)

        // A later unrelated validation error must survive a subsequent ready check.
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.txt")])
        let unrelated = try XCTUnwrap(vm.errorMessage)
        XCTAssertEqual(vm.helperNeedsSetup, false)
        // The ready answer stores `helperNeedsSetup` again, so the view model announces a
        // change once it applies the answer; only then is the unrelated error proven kept.
        var appliedAnswer = false
        let announcements = vm.objectWillChange.sink { _ in appliedAnswer = true }
        defer { announcements.cancel() }
        vm.refreshHelperHealth()
        try await waitUntil("the second ready answer", on: vm) { appliedAnswer }
        XCTAssertEqual(vm.errorMessage, unrelated)
        XCTAssertEqual(vm.helperNeedsSetup, false)
    }

    func testUnreadableSettingsKeepDecodingErrorsOutOfTheHeaderAndRefuseSavesPlainly() throws {
        let suite = "StemSeparationViewModelTests.unreadable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let blob = Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8)
        defaults.set(blob, forKey: "nikoMusicHub.settings")
        let context = ToolContext.testing(
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: FakeOutputInboxStore()),
            jobRunner: JobRunner(),
            fileActions: ChoosingFileActions(
                folder: FileManager.default.temporaryDirectory.appendingPathComponent("stem-unreadable-\(UUID().uuidString)"),
                executable: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx")
            ),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let service = StemSeparationService(
            backend: MockStemSeparationBackend(),
            outputInboxStore: FakeOutputInboxStore(),
            jobRunner: JobRunner()
        )

        let vm = StemSeparationViewModel(context: context, service: service)
        XCTAssertTrue(vm.statusMessage.isEmpty, "the settings-repair notice explains unreadable settings")

        vm.pickOutputFolder()
        XCTAssertEqual(vm.statusMessage, StemSeparationHelperCopy.settingsUnreadableNotSaved)

        vm.clearSelection()
        vm.chooseHelperPath()
        XCTAssertEqual(vm.statusMessage, StemSeparationHelperCopy.settingsUnreadableNotSaved)
        XCTAssertEqual(defaults.data(forKey: "nikoMusicHub.settings"), blob)
    }

    /// The run's destination is read once at start; unreadable settings refuse
    /// the run before any job exists, with the plain settings sentence.
    /// A demucs-mlx path saved anywhere (Settings → Helpers, this tool's own
    /// Choose) reaches the card through the shared helper owner, with no call.
    func testSavedHelperPathUpdatesTheSetupCardWithNoCall() async throws {
        let suite = "StemSeparationViewModelTests.savedPath.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        struct ModelListRunner: ExternalProcessRunning {
            func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
                .init(exitCode: 0, standardOutput: "htdemucs\tStandard\n", standardError: "")
            }
        }
        let custom = "/custom/demucs-mlx"
        let appSettings = AppSettingsObserver(store: settingsStore)
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            appSettings: appSettings,
            helperHealth: HelperToolHealth(
                probe: HelperToolProbe(
                    runner: ModelListRunner(),
                    locator: HelperToolLocator(
                        managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                        systemDirectories: [],
                        isExecutable: { $0 == custom }
                    )
                ),
                appSettings: appSettings
            )
        )
        let vm = StemSeparationViewModel(
            context: context,
            service: StemSeparationService(backend: MockStemSeparationBackend(), outputInboxStore: inbox, jobRunner: jobRunner)
        )
        vm.onAppear()
        try await waitUntil("the missing helper's answer", on: vm) { vm.helperNeedsSetup }
        XCTAssertEqual(vm.helperNeedsSetup, true)

        try settingsStore.updateSettings { $0.helperTools.demucsMlx = URL(fileURLWithPath: custom) }

        try await waitUntil("the saved helper's answer", on: vm) { !vm.helperNeedsSetup }
        XCTAssertEqual(vm.helperNeedsSetup, false)
    }

    func testUnreadableSettingsRefuseAFileRunBeforeAnyJob() throws {
        let suite = "StemSeparationViewModelTests.unreadableStart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: "nikoMusicHub.settings")
        let runner = JobRunner()
        let vm = makeViewModel(settingsStore: UserDefaultsSettingsStore(userDefaults: defaults), jobRunner: runner)
        XCTAssertEqual(vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")]), true)

        vm.startSeparation()

        XCTAssertTrue(runner.listJobs().isEmpty)
        XCTAssertEqual(vm.isRunning, false)
        XCTAssertNil(vm.currentJobID)
        XCTAssertEqual(vm.errorMessage, StemSeparationHelperCopy.settingsUnreadable)
    }

    func testUnreadableSettingsRefuseAYouTubeRunBeforeDownloading() throws {
        let suite = "StemSeparationViewModelTests.unreadableYouTube.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: "nikoMusicHub.settings")
        let runner = JobRunner()
        let inbox = FakeOutputInboxStore()
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: FakeViewModelYouTubeAudioDownloader(),
            stemService: StemSeparationService(backend: MockStemSeparationBackend(), outputInboxStore: inbox, jobRunner: runner),
            jobRunner: runner
        )
        let vm = makeViewModel(
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: runner,
            youtubeWorkflow: workflow
        )
        vm.youtubeURLText = "https://youtu.be/test"

        vm.startYouTubeSeparation()

        XCTAssertTrue(runner.listJobs().isEmpty, "nothing was downloaded")
        XCTAssertEqual(vm.isRunning, false)
        XCTAssertEqual(vm.errorMessage, StemSeparationHelperCopy.settingsUnreadable)
    }
}

private struct ChoosingFileActions: FileActions {
    let folder: URL
    let executable: URL

    @MainActor
    func chooseOutputFolder() -> URL? { folder }
    @MainActor
    func chooseDirectory(prompt: String) -> URL? { folder }
    @MainActor
    func chooseExecutable(prompt: String) -> URL? { executable }
    @MainActor
    func chooseAudioFile(prompt: String) -> URL? { nil }
    @MainActor
    func revealInFinder(_ url: URL) {}
}

private final class FakeSettingsStore: SettingsStore, @unchecked Sendable {
    private let fixtureOutputFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("stem-view-model-\(UUID().uuidString)", isDirectory: true)
    var stored: AppSettings

    init() {
        stored = AppSettings(outputFolder: StoredFolderLocation(url: fixtureOutputFolder))
    }

    deinit {
        try? FileManager.default.removeItem(at: fixtureOutputFolder)
    }

    func loadSettings() throws -> AppSettings { stored }
    func saveSettings(_ settings: AppSettings) throws { stored = settings }
    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        var settings = stored
        update(&settings)
        stored = settings
    }
}

private struct FixtureFileActions: FileActions {
    @MainActor
    func chooseOutputFolder() -> URL? { nil }
    @MainActor
    func chooseDirectory(prompt: String) -> URL? { nil }
    @MainActor
    func chooseExecutable(prompt: String) -> URL? { nil }
    @MainActor
    func chooseAudioFile(prompt: String) -> URL? { nil }
    @MainActor
    func revealInFinder(_ url: URL) {}
}

private struct FakeDiagnostics: Diagnostics {
    func log(_ level: DiagnosticLevel, _ message: String) {}
}

private final class StubStemProcessRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedExecutableURL: URL?

    var lastExecutableURL: URL? { lock.withLock { recordedExecutableURL } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { recordedExecutableURL = request.executableURL }
        return ExternalProcessResult(
            exitCode: 1,
            standardOutput: "",
            standardError: "stubbed"
        )
    }
}

private struct FakeViewModelYouTubeAudioDownloader: YouTubeAudioDownloading {
    func downloadAudio(
        from sourceURL: URL,
        to outputDirectory: URL,
        progress: JobProgress
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent("downloaded.wav")
        FileManager.default.createFile(atPath: outputURL.path, contents: Data("audio".utf8))
        progress.update(progress: 1, message: "Downloaded")
        return outputURL
    }
}

/// Writes one stem, then blocks until the job is canceled (like demucs mid-run).
private final class BlockingAfterFirstStemBackend: StemSeparationBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var stemURL: URL?
    private var canceled = false
    /// Signaled once the first stem is on disk.
    let wroteStem = TestEvent()
    /// Signaled by `cancel()` or by the job task's cancellation.
    private let stopped = TestEvent()

    var writtenStemURL: URL? { lock.withLock { stemURL } }
    var cancelRequested: Bool { lock.withLock { canceled } }

    var supportedPresets: [StemSeparationPreset] { StemSeparationPreset.allCases }

    func separate(
        request: StemSeparationBackendRequest,
        onProgress: @escaping @Sendable (Double, String?) -> Void
    ) async -> StemSeparationResult {
        let url = request.outputFolderURL.appendingPathComponent("vocals.wav")
        try? FileManager.default.createDirectory(at: request.outputFolderURL, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: StemAudioFixture.wavData)
        onProgress(0.25, "Wrote vocals.wav")
        lock.withLock { stemURL = url }
        wroteStem.signal()
        let stopped = stopped
        await withTaskCancellationHandler {
            await stopped.parkUntilSignaled()
        } onCancel: {
            stopped.signal()
        }
        return .canceled
    }

    func cancel() {
        lock.withLock { canceled = true }
        stopped.signal()
    }
}
