import AppCore
@testable import FeatureStemSeparation
import Foundation
import Testing

@MainActor
struct StemSeparationViewModelTests {

    private func makeViewModel(
        settingsStore: any SettingsStore = FakeSettingsStore(),
        outputInboxStore: OutputInboxStore = FakeOutputInboxStore(),
        jobRunner: JobRunner = JobRunner(),
        youtubeWorkflow: YouTubeStemSeparationWorkflow? = nil
    ) -> StemSeparationViewModel {
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInboxStore: outputInboxStore,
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
            outputInboxStore: outputInboxStore,
            jobRunner: jobRunner
        )
        return StemSeparationViewModel(context: context, service: service, youtubeWorkflow: youtubeWorkflow)
    }

    @Test
    func init_defaultsToQualityPreset() {
        let vm = makeViewModel()

        #expect(vm.selectedPreset == .best4)
    }

    @Test
    func handleDrop_setsDroppedFileURLForAudioFile() {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        #expect(vm.handleDrop(urls: [url]) == true)
        #expect(vm.droppedFileURL == url)
    }

    @Test
    func handleDrop_rejectsNonAudioFile() {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.txt")
        #expect(vm.handleDrop(urls: [url]) == false)
        #expect(vm.errorMessage != nil)
    }

    @Test
    func canAcceptDrop_isFalseForTxtAndTrueForWav() {
        let vm = makeViewModel()
        let txt = URL(fileURLWithPath: "/Users/music/song.txt")
        let wav = URL(fileURLWithPath: "/Users/music/song.wav")
        #expect(vm.canAcceptDrop(urls: [txt]) == false)
        #expect(vm.canAcceptDrop(urls: [wav]) == true)
    }

    @Test
    func testStartSeparationUsesLatestHelperPath() async throws {
        let settingsStore = FakeSettingsStore()
        #expect(settingsStore.stored.helperTools.demucsMlx == nil)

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
            outputInboxStore: inbox,
            jobRunner: jobRunner,
            fileActions: FixtureFileActions(),
            diagnostics: FakeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let vm = StemSeparationViewModel(context: context, service: service)
        #expect(backend.configuredDemucsURL == nil)

        _ = vm.handleDrop(urls: [fixtureAudio])
        try settingsStore.updateSettings { settings in
            settings.helperTools.demucsMlx = helperURL
            settings.outputFolder = StoredFolderLocation(url: outputRoot)
        }

        vm.startSeparation()

        try await waitUntil("the separation's end", on: vm) { !vm.isRunning }

        #expect(vm.outputFolderURL == outputRoot)
        #expect(backend.configuredDemucsURL == helperURL)
        #expect(processRunner.lastExecutableURL == helperURL)
    }

    @Test
    func startSeparation_enqueuesJobAndObservesProgress() async throws {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        _ = vm.handleDrop(urls: [url])

        vm.startSeparation()

        #expect(vm.isRunning == true)
        #expect(vm.currentJobID != nil)

        try await waitUntil("the separation's end", on: vm) { !vm.isRunning }

        await vm.recentOutputs.waitForIdle()
        #expect(vm.recentOutputs.items.count == 4)
    }

    @Test
    func startYouTubeSeparation_requiresYouTubeURL() {
        let vm = makeViewModel()
        vm.youtubeURLText = "https://example.com/song"

        vm.startYouTubeSeparation()

        #expect(vm.errorMessage == "Paste a valid YouTube URL.")
        #expect(vm.isRunning == false)
    }

    @Test
    func youtubeURLValidationRejectsDeceptiveHosts() {
        #expect(StemSeparationViewModel.isApprovedYouTubeHost("youtube.com"))
        #expect(StemSeparationViewModel.isApprovedYouTubeHost("music.youtube.com"))
        #expect(StemSeparationViewModel.isApprovedYouTubeHost("youtu.be"))
        #expect(!StemSeparationViewModel.isApprovedYouTubeHost("notyoutube.com"))
        #expect(!StemSeparationViewModel.isApprovedYouTubeHost("youtube.com.evil.example"))
        #expect(!StemSeparationViewModel.isApprovedYouTubeHost("evilyoutu.be"))
    }

    @Test
    func startYouTubeSeparation_enqueuesWorkflowJob() async throws {
        let runner = JobRunner()
        let inbox = FakeOutputInboxStore()
        let backend = MockStemSeparationBackend()
        backend.filesToWrite = [(.vocals, "vocals.wav"), (.drums, "drums.wav"), (.bass, "bass.wav"), (.other, "other.wav")]
        backend.requestedResult = .success(outputFolderURL: URL(fileURLWithPath: "/unused"), stems: [])
        let service = StemSeparationService(backend: backend, outputInboxStore: inbox, jobRunner: runner)
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: FakeViewModelYouTubeAudioDownloader(),
            stemService: service,
            jobRunner: runner
        )
        let vm = makeViewModel(outputInboxStore: inbox, jobRunner: runner, youtubeWorkflow: workflow)
        vm.youtubeURLText = "https://youtu.be/test"

        vm.startYouTubeSeparation()

        #expect(vm.isRunning == true)
        #expect(vm.currentJobID != nil)

        try await waitUntil("the YouTube separation's end", on: vm) { !vm.isRunning }

        await vm.recentOutputs.waitForIdle()
        #expect(vm.recentOutputs.items.count == 4)
    }

    @Test
    func cancelSeparation_stopsRunningJob() async throws {
        let vm = makeViewModel()
        let url = URL(fileURLWithPath: "/Users/music/song.wav")
        _ = vm.handleDrop(urls: [url])

        vm.startSeparation()
        let id = vm.currentJobID
        #expect(id != nil)

        vm.cancelSeparation()

        try await waitUntil("the canceled separation's end", on: vm) { !vm.isRunning }

        #expect(vm.statusMessage.contains("Canceled") || vm.errorMessage != nil || vm.statusMessage.contains("complete"))
    }

    /// Esc / ⌘. (HubCancelCommands) route a stem job through ShellJobStatusCenter to
    /// JobRunner.cancelJob — the pane's Cancel path. The pane must return to idle and
    /// keep stems the backend already wrote (user guide promise), for file and YouTube jobs.
    @Test(arguments: [false, true])
    func escapeCancel_returnsPaneToIdleAndKeepsWrittenStems(youtube: Bool) async throws {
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
            outputInboxStore: inbox,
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
        let jobID = try #require(vm.currentJobID)

        try await backend.wroteStem.wait("the first stem")
        let writtenStem = try #require(backend.writtenStemURL)
        try await waitUntil("the job in the jobs strip", on: center) {
            center.jobs.contains(where: { $0.id == jobID.uuidString })
        }

        // Route as Esc does on the real feature's pane: the feature says that its pane
        // keeps Esc, the job says that it is a stem separation of this tool.
        let routed = InAppJobCancelRouting.escapeJobs(selectedTool: StemSeparationFeature().metadata, in: center.jobs)
        #expect(routed.map(\.id) == [jobID.uuidString])
        #expect(routed.map(\.displayLine).allSatisfy { $0.hasPrefix("Separating “") })
        #expect(InAppJobCancelRouting.commandPeriodJobs(in: center.jobs).map(\.id) == [jobID.uuidString])
        for status in routed {
            center.cancel(id: status.cancelActionID ?? status.id)
        }

        try await waitUntil("the canceled separation's end", on: vm) { !vm.isRunning }
        #expect(runner.job(id: jobID)?.state == .canceled)
        #expect(vm.isRunning == false)
        #expect(vm.currentJobID == nil)
        #expect(vm.statusMessage == "Canceled.")
        #expect(vm.errorMessage == nil)
        #expect(vm.canStart == !youtube)
        #expect(backend.cancelRequested)
        #expect(fileManager.fileExists(atPath: writtenStem.path))
    }

    @Test
    func recentOutputs_filtersByToolID() async throws {
        let inbox = FakeOutputInboxStore()
        let stemItem = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/vocals.wav"),
            sourceToolID: ToolFeatureID.stemSeparation,
            status: .available,
            metadata: ["role": "vocals"]
        )
        let otherItem = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/song.wav"),
            sourceToolID: "wav-converter",
            status: .available
        )
        try inbox.addItem(stemItem)
        try inbox.addItem(otherItem)

        let vm = makeViewModel(outputInboxStore: inbox)
        vm.recentOutputs.refresh()
        await vm.recentOutputs.waitForIdle()

        #expect(vm.recentOutputs.items.count == 1)
        #expect(vm.recentOutputs.items.first?.id == stemItem.id)
    }

    @Test
    func testIntakeWellAccessibilityLabelIsDeclared() throws {
        let stemSource = try String(
            contentsOfFile: "Sources/FeatureStemSeparation/StemSeparationView.swift",
            encoding: .utf8
        )
        #expect(stemSource.contains("Drop an audio file or choose a file to separate"))
        #expect(stemSource.contains(".accessibilityElement(children: .combine)"))

        let converterSource = try String(
            contentsOfFile: "Sources/FeatureAudioConverter/AudioConverterView.swift",
            encoding: .utf8
        )
        #expect(converterSource.contains("Drop audio files to convert"))
    }

    @Test
    func recentOutputs_sortsNewestFirst() async throws {
        let inbox = FakeOutputInboxStore()
        let older = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/older.wav"),
            sourceToolID: ToolFeatureID.stemSeparation,
            status: .available
        )
        let newer = OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/out/newer.wav"),
            sourceToolID: ToolFeatureID.stemSeparation,
            status: .available
        )
        try inbox.addItem(older)
        try inbox.addItem(newer)

        let vm = makeViewModel(outputInboxStore: inbox)
        vm.recentOutputs.refresh()
        await vm.recentOutputs.waitForIdle()

        #expect(vm.recentOutputs.items.first?.id == newer.id)
    }

    @Test
    func canStart_isFalseWhileHelperNeedsSetup() async throws {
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
            outputInboxStore: inbox,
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
        #expect(vm.canStart == true)
        vm.refreshHelperHealth()
        try await waitUntil("the missing helper's answer", on: vm) { vm.helperNeedsSetup || vm.errorMessage != nil }
        #expect(vm.helperNeedsSetup == true)
        #expect(vm.canStart == false)
        #expect(vm.errorMessage == StemSeparationHelperCopy.missingBody)
        #expect(vm.helperSetupDiagnostic == nil)
    }

    @Test
    func youtubeStartIsRefusedWhileHelperNeedsSetup() async throws {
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
            outputInboxStore: inbox,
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
        #expect(vm.canStartYouTube == true)
        vm.refreshHelperHealth()
        try await waitUntil("the missing helper's answer", on: vm) { vm.helperNeedsSetup }
        #expect(vm.helperNeedsSetup == true)
        #expect(vm.canStartYouTube == false)

        vm.startYouTubeSeparation()

        #expect(vm.isRunning == false)
        #expect(vm.currentJobID == nil)
        #expect(runner.listJobs().isEmpty)
    }

    @Test
    func unusableHealth_setsDiagnosticInsteadOfMissingSentence() async throws {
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
            outputInboxStore: inbox,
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
        #expect(vm.helperNeedsSetup == true)
        #expect(vm.errorMessage == "demucs-mlx could not start: boom line1")

        #expect(vm.helperSetupDiagnostic == "demucs-mlx could not start: boom line1")

        // Drops change errorMessage but must not change the card's cause.
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/notes.txt")])
        #expect(vm.helperSetupDiagnostic == "demucs-mlx could not start: boom line1")
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")])
        #expect(vm.errorMessage == nil)
        #expect(vm.helperSetupDiagnostic == "demucs-mlx could not start: boom line1")

        let card = StemSeparationView.helperMissingCard(diagnostic: vm.helperSetupDiagnostic)
        #expect(card.label == StemSeparationHelperCopy.unusableLabel)
        #expect(card.body == "demucs-mlx could not start: boom line1")
        let missingCard = StemSeparationView.helperMissingCard(diagnostic: nil)
        #expect(missingCard.label == StemSeparationHelperCopy.missingLabel)
        #expect(missingCard.body == StemSeparationHelperCopy.missingBody)
    }

    @Test
    func startFailureMessage_namesPythonExceptionLineAndRedactsHome() {
        let home = NSHomeDirectory()
        let traceback = """
        Traceback (most recent call last):
          File "\(home)/.local/bin/demucs-mlx", line 5, in <module>
            from demucs_mlx.cli import main
        ModuleNotFoundError: No module named 'mlx' (from \(home)/.local/lib)
        """
        let message = StemSeparationViewModel.startFailureMessage(from: traceback)
        #expect(message == "demucs-mlx could not start: ModuleNotFoundError: No module named 'mlx' (from ~/.local/lib)")
    }

    @Test
    func localHelperFailureWithChangedWordingSetsSetup() async throws {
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
            outputInboxStore: inbox,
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

        #expect(vm.helperNeedsSetup == true)
        #expect(vm.errorMessage == customWording)
        #expect(jobRunner.listJobs().first?.failureReason == .helperUnavailable)
    }

    @Test
    func youtubeHelperFailureWithChangedWordingSetsSetup() async throws {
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
            outputInboxStore: inbox,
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

        #expect(vm.helperNeedsSetup == true)
        #expect(vm.errorMessage == customWording)
    }

    @Test
    func untypedSameMissingBodyDoesNotSetSetup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let settingsStore = FakeSettingsStore()
        settingsStore.stored.outputFolder = StoredFolderLocation(url: root)
        let inbox = FakeOutputInboxStore()
        let jobRunner = JobRunner()
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInboxStore: inbox,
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

        #expect(vm.errorMessage == StemSeparationHelperCopy.missingBody)
        #expect(vm.helperNeedsSetup == false)
        #expect(jobRunner.listJobs().first?.failureReason == nil)
    }

    @Test
    func helperReadyClearsOnlyHelperErrorPreservesUnrelated() async throws {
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
            outputInboxStore: inbox,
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
        #expect(vm.helperNeedsSetup == true)
        #expect(vm.errorMessage == "custom helper down XYZ")

        vm.refreshHelperHealth()
        try await waitUntil("the ready helper's answer", on: vm) { !vm.helperNeedsSetup }
        #expect(vm.helperNeedsSetup == false)
        #expect(vm.errorMessage == nil)

        // A later unrelated validation error must survive a subsequent ready check.
        _ = vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.txt")])
        let unrelated = try #require(vm.errorMessage)
        #expect(vm.helperNeedsSetup == false)
        // The ready answer stores `helperNeedsSetup` again, so the view model announces a
        // change once it applies the answer; only then is the unrelated error proven kept.
        var appliedAnswer = false
        let announcements = vm.objectWillChange.sink { _ in appliedAnswer = true }
        defer { announcements.cancel() }
        vm.refreshHelperHealth()
        try await waitUntil("the second ready answer", on: vm) { appliedAnswer }
        #expect(vm.errorMessage == unrelated)
        #expect(vm.helperNeedsSetup == false)
    }

    @Test
    func unreadableSettingsKeepDecodingErrorsOutOfTheHeaderAndRefuseSavesPlainly() throws {
        let suite = "StemSeparationViewModelTests.unreadable.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let blob = Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8)
        defaults.set(blob, forKey: "nikoMusicHub.settings")
        let context = ToolContext.testing(
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            preferences: InMemoryPreferenceStore(),
            outputInboxStore: FakeOutputInboxStore(),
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
        #expect(vm.statusMessage.isEmpty, "the settings-repair notice explains unreadable settings")

        vm.pickOutputFolder()
        #expect(vm.statusMessage == StemSeparationHelperCopy.settingsUnreadableNotSaved)

        vm.clearSelection()
        vm.chooseHelperPath()
        #expect(vm.statusMessage == StemSeparationHelperCopy.settingsUnreadableNotSaved)
        #expect(defaults.data(forKey: "nikoMusicHub.settings") == blob)
    }

    /// The run's destination is read once at start; unreadable settings refuse
    /// the run before any job exists, with the plain settings sentence.
    /// A demucs-mlx path saved anywhere (Settings → Helpers, this tool's own
    /// Choose) reaches the card through the shared helper owner, with no call.
    @Test
    func savedHelperPathUpdatesTheSetupCardWithNoCall() async throws {
        let suite = "StemSeparationViewModelTests.savedPath.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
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
            outputInboxStore: inbox,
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
        #expect(vm.helperNeedsSetup == true)

        try settingsStore.updateSettings { $0.helperTools.demucsMlx = URL(fileURLWithPath: custom) }

        try await waitUntil("the saved helper's answer", on: vm) { !vm.helperNeedsSetup }
        #expect(vm.helperNeedsSetup == false)
    }

    @Test
    func unreadableSettingsRefuseAFileRunBeforeAnyJob() throws {
        let suite = "StemSeparationViewModelTests.unreadableStart.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: "nikoMusicHub.settings")
        let runner = JobRunner()
        let vm = makeViewModel(settingsStore: UserDefaultsSettingsStore(userDefaults: defaults), jobRunner: runner)
        #expect(vm.handleDrop(urls: [URL(fileURLWithPath: "/Users/music/song.wav")]) == true)

        vm.startSeparation()

        #expect(runner.listJobs().isEmpty)
        #expect(vm.isRunning == false)
        #expect(vm.currentJobID == nil)
        #expect(vm.errorMessage == StemSeparationHelperCopy.settingsUnreadable)
    }

    @Test
    func unreadableSettingsRefuseAYouTubeRunBeforeDownloading() throws {
        let suite = "StemSeparationViewModelTests.unreadableYouTube.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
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
            outputInboxStore: inbox,
            jobRunner: runner,
            youtubeWorkflow: workflow
        )
        vm.youtubeURLText = "https://youtu.be/test"

        vm.startYouTubeSeparation()

        #expect(runner.listJobs().isEmpty, "nothing was downloaded")
        #expect(vm.isRunning == false)
        #expect(vm.errorMessage == StemSeparationHelperCopy.settingsUnreadable)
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
