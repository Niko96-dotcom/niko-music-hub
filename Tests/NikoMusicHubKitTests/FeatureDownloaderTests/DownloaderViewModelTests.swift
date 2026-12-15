@testable import NikoMusicHubKit
import CoreTestSupport
import Darwin
import HubTestSupport
import XCTest

@MainActor
final class DownloaderViewModelTests: XCTestCase {
    func testValidatedHTTPURLRejectsDeceptiveSchemesAndMissingHosts() {
        XCTAssertNil(DownloaderViewModel.validatedHTTPURL("httpx://example.com/file"))
        XCTAssertNil(DownloaderViewModel.validatedHTTPURL("file:///tmp/audio.wav"))
        XCTAssertNil(DownloaderViewModel.validatedHTTPURL("https:///missing-host"))
        XCTAssertNotNil(DownloaderViewModel.validatedHTTPURL("https://example.com/file"))
    }

    func testFallbackJobTitleUsesHostForGenericPaths() throws {
        func title(_ string: String) throws -> String {
            DownloaderUseCase.fallbackJobTitle(for: try XCTUnwrap(URL(string: string)))
        }
        XCTAssertEqual(try title("https://youtu.be/abc"), "abc")
        XCTAssertEqual(try title("https://example.com"), "example.com")
        XCTAssertEqual(try title("https://example.com/"), "example.com")
        XCTAssertEqual(try title("https://www.youtube.com/watch?v=x"), "www.youtube.com")
        XCTAssertEqual(try title("https://www.youtube.com/playlist?list=PL1"), "www.youtube.com")
    }

    func testReadyYtDlpAcceptsYouTubeURLWithoutAnotherProbeAndInvalidatesOnEdit() async throws {
        let runner = SequencedHealthRunner()
        let probe = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { $0 == "/fixture/yt-dlp" }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: probe,
            debounceDuration: .seconds(60) // A warm check must bypass the process debounce.
        )
        await viewModel.context.helperHealth.recheck(.ytDlp)
        viewModel.urlText = "https://www.youtube.com/watch?v=jNQXAC9IVRw"
        viewModel.urlTextDidChange()
        try await waitUntil("YouTube link ready", on: viewModel) { viewModel.downloadState == .readyToDownload }
        XCTAssertEqual(runner.callCount, 1)
        XCTAssertEqual(viewModel.detectedFileName, "www.youtube.com")

        viewModel.urlText = "https://"
        viewModel.urlTextDidChange()
        XCTAssertEqual(viewModel.downloadState, .idle)
        XCTAssertNil(viewModel.detectedFileName)
    }

    func testReadyStatusForFallbackDoesNotAdmitNewlyAvailableConfiguredPath() async throws {
        let runner = SequencedHealthRunner()
        let installed = InstalledHelpers()
        installed.add("/fallback/yt-dlp")
        let probe = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [URL(fileURLWithPath: "/fallback")],
                isExecutable: { installed.contains($0) }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: probe,
            debounceDuration: .zero
        )
        let health = viewModel.context.helperHealth
        await health.recheck(.ytDlp)
        installed.add("/fixture/yt-dlp")
        viewModel.urlText = "https://youtu.be/jNQXAC9IVRw"
        viewModel.urlTextDidChange()
        try await waitUntil("new helper checked", on: viewModel) { viewModel.downloadState == .readyToDownload }
        XCTAssertEqual(runner.callCount, 2)
        XCTAssertEqual(health.status(for: .ytDlp, matching: URL(fileURLWithPath: "/fixture/yt-dlp")),
                       .ready(version: "2099.01.01"))
    }

    func testCanceledDebounceNeverProbesYtDlp() async throws {
        let runner = SequencedHealthRunner()
        let checker = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { $0 == "/fixture/yt-dlp" }
            )
        )
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: Job(sourceToolID: .downloader, title: "Download")),
            jobRunner: StaticJobRunner(job: Job(sourceToolID: .downloader, title: "Download")),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: checker,
            debounceDuration: .milliseconds(40)
        )
        viewModel.urlText = "https://example.com/a"
        viewModel.urlTextDidChange()
        viewModel.clearInput()

        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(runner.callCount, 0)
        XCTAssertEqual(viewModel.downloadState, .idle)
    }

    func testSlowURLAResultCannotOverwriteURLB() async throws {
        let lateAnswer = TestEvent()
        defer { lateAnswer.signal() }
        let runner = SequencedHealthRunner(firstAnswerGate: lateAnswer, firstExitCode: 1)
        let checker = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { $0 == "/fixture/yt-dlp" }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: checker,
            debounceDuration: .milliseconds(5)
        )
        viewModel.urlText = "https://example.com/a"
        viewModel.urlTextDidChange()
        try await runner.calls.wait("the check of URL A")

        viewModel.urlText = "https://example.com/b"
        viewModel.urlTextDidChange()
        try await waitUntil("URL B ready to download", on: viewModel) { viewModel.downloadState == .readyToDownload }
        // URL A's slow answer arrives only now. The canceled check drops it without a trace,
        // so no event marks the drop: this wait outlasts it.
        lateAnswer.signal()
        try await Task.sleep(for: .milliseconds(180))

        XCTAssertEqual(viewModel.downloadState, .readyToDownload)
        XCTAssertEqual(viewModel.detectedFileName, "b")
        XCTAssertEqual(runner.callCount, 2)
    }

    func testUnusableYtDlpReportsHelperFailureNotUnsupportedURL() async throws {
        let runner = SequencedHealthRunner(firstExitCode: 1)
        let checker = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { $0 == "/fixture/yt-dlp" }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: checker,
            debounceDuration: .milliseconds(5)
        )
        viewModel.urlText = "https://example.com/a"
        viewModel.urlTextDidChange()
        try await runner.calls.wait("the yt-dlp check")
        try await waitUntil("the check's answer", on: viewModel) { viewModel.downloadState != .checkingURL }

        XCTAssertEqual(
            viewModel.downloadState,
            .ytDlpUnavailable(.broken(message: "unsupported"))
        )
    }

    /// Set Up installs yt-dlp while a URL waits on the "yt-dlp Not Found" card:
    /// the owner reports ready and the URL is checked again with no edit.
    func testAURLThatFailedOnYtDlpBecomesReadyWhenYtDlpIsInstalled() async throws {
        let installed = InstalledHelpers()
        let probe = HelperToolProbe(
            runner: SequencedHealthRunner(),
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { installed.contains($0) }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: probe,
            debounceDuration: .milliseconds(5)
        )
        viewModel.urlText = "https://example.com/a"
        viewModel.urlTextDidChange()
        try await waitUntil("the missing yt-dlp answer", on: viewModel) { viewModel.downloadState == .ytDlpUnavailable(.missing) }

        installed.add("/fixture/yt-dlp")
        viewModel.context.helperHealth.helpersChanged() // what Set Up does after an install

        try await waitUntil("the URL ready after the install", on: viewModel) { viewModel.downloadState == .readyToDownload }
        XCTAssertEqual(viewModel.urlText, "https://example.com/a")
    }

    /// The yt-dlp probe belongs to the shared helper owner, so clearing the
    /// input does not stop it; the Downloader drops its late answer.
    func testClearInputDropsTheInFlightHealthCheck() async throws {
        let runner = GatedHealthRunner()
        let checker = HelperToolProbe(
            runner: runner,
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [],
                isExecutable: { $0 == "/fixture/yt-dlp" }
            )
        )
        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            helperProbe: checker,
            debounceDuration: .milliseconds(5)
        )
        viewModel.urlText = "https://example.com/a"
        viewModel.urlTextDidChange()
        try await runner.started.wait("the yt-dlp check")

        viewModel.clearInput()
        runner.answer.signal()

        let helperHealth = viewModel.context.helperHealth
        try await waitUntil("the helper owner's answer", on: helperHealth) { helperHealth.statuses[.ytDlp] != nil }
        XCTAssertEqual(viewModel.downloadState, .idle)
    }

    func testViewModelCanDeallocateWithPendingDebounce() async throws {
        let job = Job(sourceToolID: .downloader, title: "Download")
        weak var weakViewModel: DownloaderViewModel?
        do {
            var viewModel: DownloaderViewModel? = makeViewModel(
                useCase: FakeDownloaderUseCase(job: job),
                jobRunner: StaticJobRunner(job: job),
                outputInboxStore: RecordingOutputInboxStore(),
                debounceDuration: .seconds(5)
            )
            viewModel?.urlText = "https://example.com/a"
            viewModel?.urlTextDidChange()
            weakViewModel = viewModel
            viewModel = nil
        }

        for _ in 0..<20 where weakViewModel != nil {
            await Task.yield()
        }
        XCTAssertNil(weakViewModel)
    }

    func testSubmitIfReadyStartsOnlyWhenReady() async throws {
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded"
        )
        let lookup = TestEvent()
        defer { lookup.signal() }
        let useCase = FakeDownloaderUseCase(job: job, lookup: lookup)
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore()
        )
        viewModel.urlText = "https://example.com/first"

        viewModel.downloadState = .idle
        viewModel.submitIfReady()
        XCTAssertEqual(viewModel.downloadState, .idle)
        XCTAssertEqual(useCase.callCount, 0)

        viewModel.downloadState = .checkingURL
        viewModel.submitIfReady()
        XCTAssertEqual(viewModel.downloadState, .checkingURL)
        XCTAssertEqual(useCase.callCount, 0)

        viewModel.downloadState = .readyToDownload
        viewModel.submitIfReady()
        XCTAssertEqual(viewModel.downloadState, .downloading)
        try await useCase.calls.wait("the download start")
        XCTAssertEqual(useCase.receivedURLs, [URL(string: "https://example.com/first")!])
    }

    func testStartDownloadSetsDownloadingSynchronouslyAndRejectsDuplicateStarts() async throws {
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded"
        )
        let inbox = RecordingOutputInboxStore()
        let lookup = TestEvent()
        defer { lookup.signal() }
        let useCase = FakeDownloaderUseCase(job: job, lookup: lookup)
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/first"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()

        XCTAssertEqual(viewModel.downloadState, .downloading)
        viewModel.startDownload()
        try await useCase.calls.wait("the download start")
        XCTAssertEqual(useCase.receivedURLs, [URL(string: "https://example.com/first")!])
    }

    func testCompletedDownloadUsesCapturedSourceURLForInboxMetadata() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = try makeExistingFile(named: "download.wav", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download: Me at the zoo",
            state: .completed,
            progress: 1,
            message: "Downloaded",
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore()
        let lookup = TestEvent()
        let useCase = FakeDownloaderUseCase(job: job, lookup: lookup)
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: useCase,
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/original"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()
        viewModel.urlText = "https://example.com/edited"
        lookup.signal()

        try await inbox.added.wait("the inbox item")
        XCTAssertEqual(inbox.items.first?.metadata["dlSourceURL"], "https://example.com/original")
        XCTAssertEqual(viewModel.outputURLs, [outputURL])
        XCTAssertEqual(viewModel.detectedFileName, "Me at the zoo")
    }

    func testInboxAddFailureKeepsDownloadCompletedWithHandoffWarning() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let outputURL = try makeExistingFile(named: "download.mp3", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded",
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore(addError: OutputInboxTestError.forced)
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()

        try await waitUntil("the verified output", on: viewModel) { viewModel.outputURLs == [outputURL] }
        XCTAssertEqual(viewModel.downloadState, .completed)
        XCTAssertTrue(viewModel.errorMessage?.contains("Output Inbox") == true)
    }

    func testCancelDownloadSetsCanceledState() async throws {
        let runner = JobRunner()
        let runningJob = runner.enqueue(title: "Download", sourceToolID: .downloader) { _ in
            try await runUntilCancelled()
        }
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: runningJob),
            jobRunner: runner,
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()
        try await waitUntil("the started job", on: viewModel) { viewModel.job != nil }

        viewModel.cancelDownload()

        try await waitUntil("the canceled state", on: viewModel) { viewModel.downloadState == .canceled }
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.statusMessage, DownloaderCopy.downloadCanceledDetail)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(viewModel.urlText, "https://example.com/audio")

        viewModel.startDownload()
        XCTAssertEqual(viewModel.downloadState, .downloading)
        runner.cancelJob(id: runningJob.id)
    }

    func testCanceledJobIsNotFailed() async throws {
        let canceledJob = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .canceled,
            message: "Canceled"
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: canceledJob),
            jobRunner: StaticJobRunner(job: canceledJob),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()

        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .canceled)
        XCTAssertNil(viewModel.errorMessage)
        XCTAssertEqual(viewModel.statusMessage, DownloaderCopy.downloadCanceledDetail)
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertEqual(viewModel.urlText, "https://example.com/audio")

        viewModel.startDownload()
        XCTAssertEqual(viewModel.downloadState, .downloading)
    }

    func testFormatSelectionLoadsFromInjectedPreferences() throws {
        let key = "downloader.formatSelection"
        let injected = InMemoryPreferenceStore()
        injected.set(
            try JSONEncoder().encode(DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .wav)),
            forKey: key
        )

        let job = Job(sourceToolID: .downloader, title: "Download")
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            preferences: injected
        )

        XCTAssertNotEqual(viewModel.formatSelection, DownloadFormatSelection.default)
        XCTAssertEqual(viewModel.formatSelection.mediaKind, .audioOnly)
        XCTAssertEqual(viewModel.formatSelection.audioContainer, .wav)

        // Control: an empty injected store yields the built-in default.
        let emptyViewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            preferences: InMemoryPreferenceStore()
        )
        XCTAssertEqual(emptyViewModel.formatSelection, DownloadFormatSelection.default)
    }

    func testShowsDeterminateProgress() async throws {
        let runner = JobRunner()
        let progressGate = TestEvent()
        let finishGate = TestEvent()
        // A failed wait must not leave the job parked.
        defer {
            progressGate.signal()
            finishGate.signal()
        }
        let job = runner.enqueue(title: "Download", sourceToolID: .downloader) { progress in
            await progressGate.parkUntilSignaled()
            progress.update(progress: 0.42, message: nil)
            await finishGate.parkUntilSignaled()
        }
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore()
        )

        XCTAssertEqual(viewModel.progress, 0)
        XCTAssertFalse(viewModel.showsDeterminateProgress)

        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the started job", on: viewModel) { viewModel.job != nil }
        XCTAssertEqual(viewModel.progress, 0)
        XCTAssertFalse(viewModel.showsDeterminateProgress)

        progressGate.signal()
        try await waitUntil("the reported progress", on: viewModel) { viewModel.progress > 0 }
        XCTAssertEqual(viewModel.progress, 0.42, accuracy: 0.0001)
        XCTAssertTrue(viewModel.showsDeterminateProgress)

        finishGate.signal()
        runner.cancelJob(id: job.id)
    }

    func testPostProcessingShowsConvertingStatusAndNextItemClearsIt() async throws {
        let runner = JobRunner()
        let convertGate = TestEvent()
        let nextItemGate = TestEvent()
        let finishGate = TestEvent()
        // A failed wait must not leave the job parked.
        defer {
            convertGate.signal()
            nextItemGate.signal()
            finishGate.signal()
        }
        let job = runner.enqueue(title: "Download", sourceToolID: .downloader) { progress in
            progress.log("NIKO_PROGRESS:{'status': 'finished', '_percent_str': '100.0%'}")
            progress.update(progress: 1, message: nil)
            await convertGate.parkUntilSignaled()
            progress.log("NIKO_POSTPROCESS:started:ExtractAudio")
            await nextItemGate.parkUntilSignaled()
            progress.log("NIKO_PROGRESS:{'status': 'downloading', '_percent_str': '  3.0%'}")
            await finishGate.parkUntilSignaled()
        }
        let viewModel = makeViewModel(
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore()
        )

        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the finished download", on: viewModel) { viewModel.progress == 1 }
        XCTAssertNil(viewModel.postProcessingStatus)

        convertGate.signal()
        try await waitUntil("the converting status", on: viewModel) { viewModel.postProcessingStatus != nil }
        XCTAssertEqual(viewModel.postProcessingStatus, DownloaderCopy.convertingAudio)
        XCTAssertFalse(viewModel.slowHintVisible)

        nextItemGate.signal()
        try await waitUntil("the next item's download", on: viewModel) { viewModel.postProcessingStatus == nil }

        finishGate.signal()
        runner.cancelJob(id: job.id)
    }

    // Typed policy: only `.downloadAlreadyExists` with verified contained
    // outputs may present the already-exists status. Display text and marker
    // logs never decide.
    func testAlreadyDownloadedWithValidExistingFileRegistersInInbox() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = try makeExistingFile(named: "existing-\(UUID().uuidString).mp4", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the completed download", on: viewModel) { viewModel.downloadState == .completed }
        XCTAssertEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(viewModel.outputURLs, [outputURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, outputURL.standardizedFileURL.path)
    }

    func testAlreadyDownloadedWithAbsentFileStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("missing-\(UUID().uuidString).mp4")
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [missing]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
    }

    func testAlreadyDownloadedWithDirectoryStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let subdir = directory.appendingPathComponent("subdir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: true)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [subdir]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testAlreadyDownloadedWithOutsidePathStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outsideDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outsideFile = try makeExistingFile(named: "outside-\(UUID().uuidString).mp4", in: outsideDir)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [outsideFile]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
    }

    func testAlreadyDownloadedWithSymlinkEscapeStaysFailed() async throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloaderVM-symlink-\(UUID().uuidString)", isDirectory: true)
        let outputDir = baseDir.appendingPathComponent("output", isDirectory: true)
        let outsideDir = baseDir.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let outsideFile = outsideDir.appendingPathComponent("secret-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: outsideFile.path, contents: Data("x".utf8))
        let linkURL = outputDir.appendingPathComponent("link")
        do {
            try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: outsideDir.path)
        } catch {
            throw XCTSkip("Symlinks are not supported on this platform.")
        }
        let escapeURL = linkURL.appendingPathComponent(outsideFile.lastPathComponent)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [escapeURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: outputDir,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testAlreadyDownloadedWithInboxFailureReportsFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = try makeExistingFile(named: "handoff-\(UUID().uuidString).mp4", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore(addError: OutputInboxTestError.forced)
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed when inbox handoff fails, got \(viewModel.downloadState)")
            return
        }
        XCTAssertTrue(message.contains("Output Inbox"))
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
    }

    func testNormalSuccessRegistersExistingOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = try makeExistingFile(named: "normal-\(UUID().uuidString).mp4", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded",
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the completed download", on: viewModel) { viewModel.downloadState == .completed }
        XCTAssertEqual(viewModel.statusMessage, "Downloaded")
        XCTAssertEqual(viewModel.outputURLs, [outputURL])
        XCTAssertEqual(inbox.items.count, 1)
    }

    // Captured destination must survive a settings mutation during a queued
    // download. Candidates are verified beneath the captured directory only;
    // a same-name file appearing only in the mutated directory must not verify.
    func testSettingsMutationDuringJobUsesCapturedOutputDirectory() async throws {
        let originalDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: originalDir) }
        let mutatedDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: mutatedDir) }
        let fileName = "shared-\(UUID().uuidString).mp4"
        // Only the mutated directory contains the same-name file.
        let mutatedFile = try makeExistingFile(named: fileName, in: mutatedDir)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [mutatedFile]
        )
        let inbox = RecordingOutputInboxStore()
        let store = MutableFolderSettingsStore(outputFolder: originalDir)
        let lookup = TestEvent()
        let useCase = FakeDownloaderUseCase(job: job, lookup: lookup)
        let context = ToolContext.testing(
            settingsStore: store,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: inbox),
            jobRunner: StaticJobRunner(job: job),
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let viewModel = DownloaderViewModel(context: context, useCase: useCase)
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        // Mutate settings while the start is still queued.
        store.outputFolder = mutatedDir
        lookup.signal()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    // A real failure with verified outputs must stay failed while still
    // exposing/inboxing those outputs. Typed reason is nil (not a pure skip);
    // marker logs are included only to prove they never decide presentation.
    func testAlreadyMarkerPlusRealErrorPropagatesFailureWhileExposingVerifiedOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let verifiedURL = try makeExistingFile(named: "already-\(UUID().uuidString).mp4", in: directory)
        let marker = "[download] \(verifiedURL.path) has already been downloaded"
        let realError = "ERROR: unable to download video data: HTTP Error 403: Forbidden"
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "Download failed: \(realError)",
            failureReason: nil,
            logEntries: [JobLogEntry(message: marker), JobLogEntry(message: realError)],
            outputFileURLs: [verifiedURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed when a real error follows an already marker, got \(viewModel.downloadState)")
            return
        }
        XCTAssertTrue(message.contains("ERROR:"))
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        // Valid existing output is still exposed/inboxed, but state stays failed.
        XCTAssertEqual(viewModel.outputURLs, [verifiedURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, verifiedURL.standardizedFileURL.path)
    }

    // Stall plus verified outputs must stay failed while still exposing
    // verified files. A display message alone must never make a skip.
    func testAlreadyMarkerPlusStallWithoutErrorSubstringStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let verifiedURL = try makeExistingFile(named: "already-stall-\(UUID().uuidString).mp4", in: directory)
        let marker = "[download] \(verifiedURL.path) has already been downloaded"
        let stallMessage = "Download failed: \(DownloadStallMonitor.stallErrorMessage)"
        XCTAssertFalse(stallMessage.contains("ERROR:"))
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: stallMessage,
            failureReason: nil,
            logEntries: [JobLogEntry(message: marker)],
            outputFileURLs: [verifiedURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed when stall follows an already marker, got \(viewModel.downloadState)")
            return
        }
        XCTAssertEqual(message, stallMessage)
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(viewModel.outputURLs, [verifiedURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, verifiedURL.standardizedFileURL.path)
    }

    // Generic non-ERROR download failure with verified outputs must stay failed
    // while exposing verified files.
    func testAlreadyMarkerPlusNonErrorDownloadFailureStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let verifiedURL = try makeExistingFile(named: "already-generic-\(UUID().uuidString).mp4", in: directory)
        let marker = "[download] \(verifiedURL.path) has already been downloaded"
        let failureMessage = "Download failed: connection reset by peer"
        XCTAssertFalse(failureMessage.contains("ERROR:"))
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: failureMessage,
            failureReason: nil,
            logEntries: [JobLogEntry(message: marker), JobLogEntry(message: failureMessage)],
            outputFileURLs: [verifiedURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed for non-ERROR failure with marker, got \(viewModel.downloadState)")
            return
        }
        XCTAssertEqual(message, failureMessage)
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(viewModel.outputURLs, [verifiedURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
    }

    // Typed all-existing with a radically changed message and no marker logs
    // still registers the verified contained file as already-exists.
    func testTypedAllExistingWithRadicallyChangedMessageAndNoMarkerLogsRegistersAlreadyExists() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = try makeExistingFile(named: "typed-skip-\(UUID().uuidString).mp4", in: directory)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "Radically changed informational outcome 7F3A-\(UUID().uuidString): nothing to fetch.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/original"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the completed download", on: viewModel) { viewModel.downloadState == .completed }
        XCTAssertEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(viewModel.outputURLs, [outputURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, outputURL.standardizedFileURL.path)
        XCTAssertEqual(inbox.items.first?.metadata["dlSourceURL"], "https://example.com/original")
    }

    // An untyped job with identical old outputNotFound/skip-looking display
    // text and marker logs stays failed, even with valid output candidates.
    // Valid outputs are still exposed/inboxed.
    func testUntypedSkipLookingTextWithMarkerLogsStaysFailedWhileExposingOutputs() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outputURL = try makeExistingFile(named: "untyped-skip-\(UUID().uuidString).mp4", in: directory)
        let marker = "[download] \(outputURL.path) has already been downloaded"
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: nil,
            logEntries: [JobLogEntry(message: marker)],
            outputFileURLs: [outputURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(viewModel.outputURLs, [outputURL.standardizedFileURL])
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, outputURL.standardizedFileURL.path)
    }

    // Typed all-existing with a FIFO candidate stays failed: FIFOs never verify.
    func testTypedAllExistingWithFIFOStaysFailed() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fifoURL = directory.appendingPathComponent("pipe-\(UUID().uuidString).mp4")
        guard fifoURL.path.withCString({ mkfifo($0, 0o644) }) == 0 else {
            throw XCTSkip("mkfifo is not supported on this platform.")
        }
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "No output files found after download.",
            failureReason: .downloadAlreadyExists,
            logEntries: [],
            outputFileURLs: [fifoURL]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .failed("No output files found after download."))
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    // Partial playlist failure remains failed with verified outputs; a failed
    // first inbox write must not prevent subsequent file registration.
    func testPartialFailureContinuesAfterFirstInboxFailure() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstURL = try makeExistingFile(named: "partial-a-\(UUID().uuidString).mp4", in: directory)
        let secondURL = try makeExistingFile(named: "partial-b-\(UUID().uuidString).mp4", in: directory)
        let realError = "ERROR: unable to download video data: HTTP Error 403: Forbidden"
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .failed,
            message: "Download failed: \(realError)",
            failureReason: nil,
            logEntries: [JobLogEntry(message: realError)],
            outputFileURLs: [firstURL, secondURL]
        )
        let inbox = RecordingOutputInboxStore(refusingFirstAdds: 1)
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/original-playlist"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed for partial playlist, got \(viewModel.downloadState)")
            return
        }
        XCTAssertTrue(message.contains("Output Inbox"))
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertEqual(Set(viewModel.outputURLs.map(\.standardizedFileURL.path)), Set([firstURL.standardizedFileURL.path, secondURL.standardizedFileURL.path]))
        XCTAssertEqual(inbox.items.count, 1)
        XCTAssertEqual(inbox.items.first?.fileURL.standardizedFileURL.path, secondURL.standardizedFileURL.path)
        XCTAssertEqual(inbox.items.first?.metadata["dlSourceURL"], "https://example.com/original-playlist")
    }

    // P2: completed job with no verified contained outputs must truthfully fail
    // rather than report Downloaded.
    func testCompletedWithNoVerifiedOutputsFailsInsteadOfDownloaded() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded",
            outputFileURLs: []
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case let .failed(message) = viewModel.downloadState else {
            XCTFail("Expected failed when completed job has no verified outputs, got \(viewModel.downloadState)")
            return
        }
        XCTAssertEqual(message, "No output files found after download.")
        XCTAssertNotEqual(viewModel.statusMessage, "Downloaded")
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testCompletedWithOutsideOutputFailsInsteadOfDownloaded() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outsideDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outsideFile = try makeExistingFile(named: "outside-\(UUID().uuidString).mp4", in: outsideDir)
        let job = Job(
            sourceToolID: .downloader,
            title: "Download",
            state: .completed,
            progress: 1,
            message: "Downloaded",
            outputFileURLs: [outsideFile]
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeViewModel(
            outputFolder: directory,
            useCase: FakeDownloaderUseCase(job: job),
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: inbox
        )
        viewModel.urlText = "https://example.com/audio"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case .failed = viewModel.downloadState else {
            XCTFail("Expected failed when completed outputs are outside containment, got \(viewModel.downloadState)")
            return
        }
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    func testPendingDownloadStartBlocksQuitUntilItsJobIsEnqueued() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let useCase = GatedDownloaderUseCase(runner: runner)
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore(),
            jobStatusCenter: center
        )
        defer {
            for job in runner.snapshot() { runner.cancelJob(id: job.id) }
        }
        defer { useCase.release() }
        viewModel.urlText = "https://example.com/watch"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()

        // Synchronous: the pending start is registered before startDownload returns.
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.downloadStart.rawValue])
        let pending = try XCTUnwrap(center.quitBlockingWork.first)
        XCTAssertFalse(pending.listed)
        XCTAssertTrue(pending.blocksQuit)
        XCTAssertEqual(pending.displayLine, "Downloading “example.com”")
        XCTAssertTrue(center.hasUnfinishedQuitBlockingWork)
        XCTAssertTrue(center.jobs.isEmpty)

        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)
        let decision = coordinator.decision()
        guard case let .ask(prompt) = decision else {
            XCTFail("A pending download start must ask before quitting, got \(decision)")
            return
        }
        XCTAssertTrue(prompt.message.contains("Downloading “example.com”"), prompt.message)

        useCase.release()
        try await waitUntil("the enqueued job", on: viewModel) { viewModel.job != nil }
        let runningJob = try XCTUnwrap(viewModel.job)
        XCTAssertTrue(center.quitBlockingWork.map(\.id).contains(runningJob.id.uuidString))
        XCTAssertFalse(center.quitBlockingWork.map(\.id).contains(ShellJobExtraSourceID.downloadStart.rawValue))
    }

    func testQuitDuringPendingDownloadStartCancelsLookupAndUnregisters() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let useCase = GatedDownloaderUseCase(runner: runner)
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore(),
            jobStatusCenter: center
        )
        defer { useCase.release() }
        viewModel.urlText = "https://example.com/watch"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.downloadStart.rawValue])

        center.cancelAllForQuit()

        try await useCase.cancellations.wait("the canceled lookup")
        // No event marks the unregistration: the pending start is an unlisted entry, which
        // the center does not publish, and the view model's start task that removes it is
        // private. This wait still polls.
        for _ in 0..<500 where center.hasUnfinishedQuitBlockingWork {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(center.hasUnfinishedQuitBlockingWork)
        XCTAssertTrue(useCase.sawCancellation)
        XCTAssertTrue(runner.snapshot().isEmpty)
        XCTAssertTrue(center.quitBlockingWork.isEmpty)
    }

    func testFailedDownloadStartUnregistersPendingEntry() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let useCase = GatedDownloaderUseCase(runner: runner, failure: .ytDlpUnavailable(.broken(message: "x")))
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore(),
            jobStatusCenter: center
        )
        defer { useCase.release() }
        viewModel.urlText = "https://example.com/watch"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.downloadStart.rawValue])

        useCase.release()
        try await waitUntil("the refused start", on: viewModel) { viewModel.downloadState != .downloading }
        XCTAssertEqual(viewModel.downloadState, .ytDlpUnavailable(.broken(message: "x")))
        XCTAssertTrue(center.quitBlockingWork.isEmpty)
    }

    func testNewerStartKeepsItsPendingEntryWhenOlderStartFinishesLate() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let useCase = GatedDownloaderUseCase(runner: runner)
        let viewModel = makeViewModel(
            useCase: useCase,
            jobRunner: runner,
            outputInboxStore: RecordingOutputInboxStore(),
            jobStatusCenter: center
        )
        defer {
            for job in runner.snapshot() { runner.cancelJob(id: job.id) }
        }
        defer { useCase.release() }
        viewModel.urlText = "https://example.com/watch"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.downloadStart.rawValue])

        viewModel.cancelDownload()
        XCTAssertEqual(viewModel.downloadState, .canceled)
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        try await useCase.calls.wait("the newer start", times: 2)

        // Let the cancelled older start unwind; it must not clear the newer entry.
        try await useCase.cancellations.wait("the older start's canceled lookup")
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.downloadStart.rawValue])

        useCase.release()
        try await waitUntil("the enqueued job", on: viewModel) { viewModel.job != nil }
        XCTAssertFalse(center.quitBlockingWork.map(\.id).contains(ShellJobExtraSourceID.downloadStart.rawValue))
    }

    // B-002: every configured music root stays write-protected for downloads while the
    // Vault switch is OFF. The real settings projection feeds the real view-model guard;
    // the use case is a spy that must never be reached.
    func testVaultOffRefusesArchiveOutputAndAliasBeforeEnqueue() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()

        for destination in fixture.refusedDestinations {
            let job = Job(sourceToolID: .downloader, title: "Download")
            let useCase = FakeDownloaderUseCase(job: job)
            let jobRunner = StaticJobRunner(job: job)
            let viewModel = makeViewModel(
                settings: fixture.settings(outputFolder: destination.url),
                useCase: useCase,
                jobRunner: jobRunner,
                outputInboxStore: RecordingOutputInboxStore()
            )
            viewModel.urlText = "https://example.com/first"
            viewModel.downloadState = .readyToDownload

            viewModel.startDownload()
            // The refusal is synchronous, and every start registers its pending entry before
            // `startDownload` returns: no entry means no start task can reach the use case.
            XCTAssertFalse(
                viewModel.context.jobStatusCenter.quitBlockingWork.map(\.id)
                    .contains(ShellJobExtraSourceID.downloadStart.rawValue),
                destination.label
            )

            guard case .failed(let message) = viewModel.downloadState else {
                return XCTFail("\(destination.label): expected .failed but got \(viewModel.downloadState)")
            }
            XCTAssertTrue(message.contains("music archive root"), destination.label)
            XCTAssertEqual(useCase.callCount, 0, destination.label)
            XCTAssertNil(viewModel.job, destination.label)
            XCTAssertEqual(try fixture.archiveSnapshot(), before, destination.label)
        }
    }

    func testVaultOffAdmitsOrdinaryOutputFolderNextToProtectedArchive() async throws {
        let fixture = try VaultOffOutputFixture()
        defer { fixture.cleanUp() }
        let before = try fixture.archiveSnapshot()
        let job = Job(sourceToolID: .downloader, title: "Download")
        let useCase = FakeDownloaderUseCase(job: job)
        let suiteName = "vault-off-downloader-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let viewModel = makeViewModel(
            settings: fixture.settings(outputFolder: fixture.ordinaryOutput),
            useCase: useCase,
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            preferences: UserDefaultsPreferenceStore(userDefaults: defaults)
        )
        viewModel.urlText = "https://example.com/first"
        viewModel.downloadState = .readyToDownload

        viewModel.startDownload()

        XCTAssertEqual(viewModel.downloadState, .downloading)
        try await useCase.calls.wait("the download start")
        XCTAssertEqual(try fixture.archiveSnapshot(), before)
    }

    func testUnreadableSettingsRefuseURLCheckAndStartWithThePlainSentence() async throws {
        let suiteName = "DownloaderViewModelTests.unreadable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8), forKey: "nikoMusicHub.settings")
        let job = Job(sourceToolID: .downloader, title: "Download")
        let useCase = FakeDownloaderUseCase(job: job)
        let viewModel = makeViewModel(
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            useCase: useCase,
            jobRunner: StaticJobRunner(job: job),
            outputInboxStore: RecordingOutputInboxStore(),
            debounceDuration: .milliseconds(1)
        )

        viewModel.urlText = "https://example.com/first"
        viewModel.urlTextDidChange()
        try await waitUntil("the refused URL check", on: viewModel) {
            viewModel.downloadState != .idle && viewModel.downloadState != .checkingURL
        }
        XCTAssertEqual(viewModel.downloadState, .failed(DownloaderCopy.settingsUnreadable))

        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()
        XCTAssertEqual(viewModel.downloadState, .failed(DownloaderCopy.settingsUnreadable))
        XCTAssertEqual(useCase.callCount, 0)
    }

    private func makeViewModel(
        settings: AppSettings? = nil,
        settingsStore: (any SettingsStore)? = nil,
        outputFolder: URL = URL(fileURLWithPath: "/tmp/downloader-vm"),
        useCase: any DownloaderUseCaseRunning,
        jobRunner: any JobRunning,
        outputInboxStore: any OutputInboxStore,
        jobStatusCenter: ShellJobStatusCenter? = nil,
        preferences: any PreferenceStore = InMemoryPreferenceStore(),
        helperProbe: HelperToolProbe = HelperToolProbe(
            runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: []
            )
        ),
        debounceDuration: Duration = .milliseconds(500)
    ) -> DownloaderViewModel {
        let center = jobStatusCenter ?? ShellJobStatusCenter(jobRunner: jobRunner)
        let store = settingsStore ?? FixedSettingsStore(settings ?? AppSettings(
            outputFolder: StoredFolderLocation(url: outputFolder),
            helperTools: HelperToolSettings(ytDlp: URL(fileURLWithPath: "/fixture/yt-dlp"))
        ))
        let appSettings = AppSettingsObserver(store: store)
        let context = ToolContext.testing(
            settingsStore: store,
            preferences: preferences,
            outputInbox: OutputInboxModel(store: outputInboxStore),
            jobRunner: jobRunner,
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            jobStatusCenter: center,
            appSettings: appSettings,
            helperHealth: HelperToolHealth(probe: helperProbe, appSettings: appSettings)
        )
        return DownloaderViewModel(
            context: context,
            useCase: useCase,
            debounceDuration: debounceDuration
        )
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloaderViewModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeExistingFile(named name: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data("download".utf8).write(to: url)
        return url
    }
}

private final class SequencedHealthRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    /// When set, the first check answers only once the test signals it.
    private let firstAnswerGate: TestEvent?
    private let firstExitCode: Int32
    private var storedCallCount = 0
    /// Signaled at each check.
    let calls = TestEvent()

    init(firstAnswerGate: TestEvent? = nil, firstExitCode: Int32 = 0) {
        self.firstAnswerGate = firstAnswerGate
        self.firstExitCode = firstExitCode
    }

    var callCount: Int {
        lock.downloaderTestWithLock { storedCallCount }
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        let index = lock.downloaderTestWithLock { () -> Int in
            let current = storedCallCount
            storedCallCount += 1
            return current
        }
        calls.signal()
        if index == 0, let firstAnswerGate {
            await firstAnswerGate.parkUntilSignaled()
        }
        let exitCode = index == 0 ? firstExitCode : 0
        return ExternalProcessResult(
            exitCode: exitCode,
            standardOutput: exitCode == 0 ? "2099.01.01\n" : "",
            standardError: exitCode == 0 ? "" : "unsupported"
        )
    }
}

/// Holds the version check until the test signals `answer`.
private final class GatedHealthRunner: ExternalProcessRunning {
    /// Signaled when the check starts.
    let started = TestEvent()
    let answer = TestEvent()

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        started.signal()
        await answer.parkUntilSignaled()
        return ExternalProcessResult(exitCode: 0, standardOutput: "2099.01.01\n", standardError: "")
    }
}

private final class FakeDownloaderUseCase: DownloaderUseCaseRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let job: Job
    /// When set, the title lookup returns only once the test signals it.
    private let lookup: TestEvent?
    private var storedURLs: [URL] = []
    private var storedOptions: [DownloadJobOptions] = []
    /// Signaled at each start.
    let calls = TestEvent()

    init(job: Job, lookup: TestEvent? = nil) {
        self.job = job
        self.lookup = lookup
    }

    var callCount: Int {
        lock.downloaderTestWithLock { storedURLs.count }
    }

    var receivedURLs: [URL] {
        lock.downloaderTestWithLock { storedURLs }
    }

    func simulateAndEnqueue(url: URL, options: DownloadJobOptions) async throws -> Job {
        lock.downloaderTestWithLock {
            storedURLs.append(url)
            storedOptions.append(options)
        }
        calls.signal()
        await lookup?.parkUntilSignaled()
        return job
    }
}

/// Pending-start gate: suspends `simulateAndEnqueue` until the test releases
/// it, and throws `CancellationError` when the waiting start is cancelled
/// (pane Cancel, clearInput, or quit-cancel). On release it enqueues a
/// long-running job on the real runner (or throws the injected failure).
private final class GatedDownloaderUseCase: DownloaderUseCaseRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let runner: JobRunner
    private let failure: DownloadUseCaseError?
    private var released = false
    private var waiters: [DownloadStartWaiterBox] = []
    /// Signaled at each start, and when a waiting start sees its cancellation.
    let calls = TestEvent()
    let cancellations = TestEvent()

    init(runner: JobRunner, failure: DownloadUseCaseError? = nil) {
        self.runner = runner
        self.failure = failure
    }

    var callCount: Int { calls.count }
    var sawCancellation: Bool { cancellations.hasHappened }

    func release() {
        let boxes = lock.downloaderTestWithLock { () -> [DownloadStartWaiterBox] in
            released = true
            let boxes = waiters
            waiters.removeAll()
            return boxes
        }
        for box in boxes {
            box.take()?.resume()
        }
    }

    func simulateAndEnqueue(url: URL, options: DownloadJobOptions) async throws -> Job {
        calls.signal()
        do {
            try await waitForRelease()
        } catch {
            cancellations.signal()
            throw error
        }
        if let failure {
            throw failure
        }
        return runner.enqueue(title: "Download: gated", sourceToolID: HubTool.downloader) { _ in
            try await runUntilCancelled()
        }
    }

    private func waitForRelease() async throws {
        // A start cancelled before it reaches the gate must not park at all.
        try Task.checkCancellation()
        let box = DownloadStartWaiterBox()
        let alreadyReleased = lock.downloaderTestWithLock { () -> Bool in
            if released { return true }
            waiters.append(box)
            return false
        }
        guard !alreadyReleased else { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if let alreadyCancelled = box.park(continuation) {
                    removeBox(box)
                    alreadyCancelled.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            removeBox(box)
            if let waiter = box.cancel() {
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    private func removeBox(_ box: DownloadStartWaiterBox) {
        lock.downloaderTestWithLock {
            waiters.removeAll { $0 === box }
        }
    }
}

/// One parked waiter on a `GatedDownloaderUseCase` gate. The box lets the
/// task's own cancellation handler resume exactly its continuation: a bare
/// continuation cannot find itself in `onCancel`.
private final class DownloadStartWaiterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var cancelled = false

    /// Parks the continuation, unless already cancelled (then the caller
    /// resumes the returned continuation immediately with `CancellationError`).
    func park(_ waiter: CheckedContinuation<Void, Error>) -> CheckedContinuation<Void, Error>? {
        lock.downloaderTestWithLock {
            if cancelled {
                return waiter
            }
            continuation = waiter
            return nil
        }
    }

    /// Takes the waiter on the release path; nil when already cancelled.
    func take() -> CheckedContinuation<Void, Error>? {
        lock.downloaderTestWithLock {
            let waiter = continuation
            continuation = nil
            return waiter
        }
    }

    /// Cancels the waiter; nil when already released or never parked.
    func cancel() -> CheckedContinuation<Void, Error>? {
        lock.downloaderTestWithLock {
            cancelled = true
            let waiter = continuation
            continuation = nil
            return waiter
        }
    }
}

private final class StaticJobRunner: JobRunning, @unchecked Sendable {
    private let job: Job

    init(job: Job) {
        self.job = job
    }

    func listJobs() -> [Job] { [job] }

    func job(id: Job.ID) -> Job? {
        job.id == id ? job : nil
    }

    func enqueue(
        title: String,
        sourceToolID: HubTool,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        XCTFail("DownloaderViewModel tests should not enqueue through the context job runner")
        return job
    }

    func cancelJob(id: Job.ID) {}
}

private final class MutableFolderSettingsStore: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var folder: URL

    init(outputFolder: URL) {
        self.folder = outputFolder
    }

    var outputFolder: URL {
        get { lock.downloaderTestWithLock { folder } }
        set { lock.downloaderTestWithLock { folder = newValue } }
    }

    func loadSettings() throws -> AppSettings {
        AppSettings(
            outputFolder: StoredFolderLocation(url: outputFolder),
            helperTools: HelperToolSettings(ytDlp: URL(fileURLWithPath: "/fixture/yt-dlp"))
        )
    }

    func saveSettings(_ settings: AppSettings) throws {}
    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        var current = try loadSettings()
        update(&current)
        outputFolder = current.outputFolder.url
    }
}

/// Paths the fake locator treats as installed helpers; tests add one to install it.
private final class InstalledHelpers: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    func add(_ path: String) { lock.downloaderTestWithLock { _ = paths.insert(path) } }
    func contains(_ path: String) -> Bool { lock.downloaderTestWithLock { paths.contains(path) } }
}
