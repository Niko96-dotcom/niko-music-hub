@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import XCTest

/// Download start runs the yt-dlp check and the title lookup at the same time. The check decides, a job needs
/// both, and a cancel ends both.
@MainActor
final class DownloadStartCheckTests: XCTestCase {
    private let url = URL(string: "https://example.com/watch?v=ok")!

    func testCheckAndLookupOverlapAndNothingIsEnqueuedBeforeBothPassed() async throws {
        for answersCheckFirst in [true, false] {
            let runner = GatedYtDlp()
            let fixture = Fixture(runner: runner)
            let start = fixture.start(url)
            try await runner.checkStarted.wait("the version check")
            try await runner.lookupStarted.wait("the title lookup, while the check still runs")

            let (first, second) = answersCheckFirst ? (runner.check, runner.lookup) : (runner.lookup, runner.check)
            first.signal()
            try await runner.answered.wait("the first answer")
            await passMainQueueTurns(3)
            XCTAssertTrue(fixture.jobRunner.listJobs().isEmpty, "a job after one answer, check first: \(answersCheckFirst)")

            second.signal()
            let job = try await waitFor("the start", start)
            XCTAssertEqual(job.title, "Download: Sample Title")
        }
    }

    func testAFailedCheckCancelsTheLookupAndReportsOnlyTheCheck() async throws {
        let checks: [(answer: ExternalProcessResult, status: HelperToolStatus)] = [
            (
                ExternalProcessResult(exitCode: 1, standardOutput: "", standardError: "Bad CPU type"),
                .broken(message: "Bad CPU type")
            ),
            (
                ExternalProcessResult(exitCode: 0, standardOutput: "2024.01.01\n", standardError: ""),
                .outdated(current: "2024.01.01", minimumExpected: YtDlpVersionPolicy.youtubeCompatibilityFloor)
            ),
        ]
        for check in checks {
            for lookupFailsFirst in [true, false] {
                let runner = GatedYtDlp(checkAnswer: check.answer, lookupFails: lookupFailsFirst)
                let fixture = Fixture(runner: runner)
                let start = fixture.start(url)
                try await runner.checkStarted.wait("the version check")
                try await runner.lookupStarted.wait("the title lookup")
                if lookupFailsFirst {
                    runner.lookup.signal()
                    try await runner.answered.wait("the failed lookup")
                }
                runner.check.signal()

                do {
                    try await waitFor("the refused start", start)
                    XCTFail("Expected \(check.status)")
                } catch let error as DownloadUseCaseError {
                    XCTAssertEqual(error, .ytDlpUnavailable(check.status))
                }
                XCTAssertTrue(runner.lookupEnded.hasHappened, "the lookup must end before the start reports")
                XCTAssertTrue(fixture.jobRunner.listJobs().isEmpty)
                XCTAssertEqual(fixture.health.statuses[.ytDlp], check.status)
            }
        }
    }

    func testAFailedLookupIsReportedOnceTheCheckPassed() async throws {
        let runner = GatedYtDlp(lookupFails: true)
        let fixture = Fixture(runner: runner)
        let start = fixture.start(url)
        runner.lookup.signal()
        try await runner.answered.wait("the failed lookup")
        runner.check.signal()

        do {
            try await waitFor("the failed start", start)
            XCTFail("Expected the lookup's error")
        } catch let DownloadUseCaseError.failed(failure) {
            XCTAssertEqual(failure.message, "ERROR: Video unavailable")
        }
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: "2026.08.19"))
    }

    func testTheCheckAtStartUpdatesHelperHealthUnlessANewerProbeOwnsIt() async throws {
        let runner = GatedYtDlp()
        let fixture = Fixture(runner: runner)
        let start = fixture.start(url)
        try await runner.checkStarted.wait("the check at start")

        // Set Up finished an install meanwhile: its probe is newer than the check at start, and answers first.
        runner.setCheckAnswer(ExternalProcessResult(exitCode: 0, standardOutput: "2026.09.01\n", standardError: ""), atOnce: true)
        fixture.health.refresh(.ytDlp)
        try await fixture.health.waitForProbes(of: [.ytDlp])
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: "2026.09.01"))
        runner.check.signal()
        runner.lookup.signal()
        try await waitFor("the start", start)
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: "2026.09.01"), "the older answer came last")

        // With no other probe, the next start's own answer is the status.
        runner.setCheckAnswer(ExternalProcessResult(exitCode: 0, standardOutput: "2026.09.15\n", standardError: ""))
        try await waitFor("the second start", fixture.start(url))
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: "2026.09.15"))
        XCTAssertEqual(
            fixture.health.status(for: .ytDlp, matching: Fixture.ytDlp), .ready(version: "2026.09.15"),
            "the status names the executable that was checked"
        )
    }

    /// Real processes: a cancelled start sends both helpers their end before it reports.
    func testCancelEndsTheCheckAndTheLookupProcesses() async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("DownloadStartCheckTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("yt-dlp")
        try """
        #!/bin/sh
        case " $* " in *" --version "*) touch "\(folder.path)/check";; *) touch "\(folder.path)/lookup";; esac
        exec sleep 60
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let ended = TestEvent()
        let processGroups = LiveProcessGroupRegistry(groupForgotten: { _ in ended.signal() })
        let fixture = Fixture(runner: FoundationExternalProcessRunner(processGroups: processGroups), ytDlp: script)
        let start = fixture.start(url)
        try await waitUntilFileExists("the running check", at: folder.appendingPathComponent("check"))
        try await waitUntilFileExists("the running lookup", at: folder.appendingPathComponent("lookup"))
        XCTAssertEqual(processGroups.liveGroupIDs.count, 2)

        start.cancel()
        do {
            try await waitFor("the cancelled start", start)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
        try await ended.wait("both helpers' end", times: 2)
        XCTAssertTrue(processGroups.liveGroupIDs.isEmpty)
        XCTAssertTrue(fixture.jobRunner.listJobs().isEmpty)
        XCTAssertNil(fixture.health.statuses[.ytDlp], "a cancelled check is no answer")
    }

    /// The pane asks for yt-dlp when it is first shown, so the first URL finds an answer; the model alone asks for nothing.
    func testThePaneChecksYtDlpWhenItIsFirstShown() async throws {
        let runner = GatedYtDlp()
        runner.check.signal()
        let fixture = Fixture(runner: runner)
        let model = DownloaderViewModel(context: fixture.context, useCase: fixture.useCase, debounceDuration: .seconds(60))
        await passMainQueueTurns(3)
        XCTAssertEqual(runner.checkStarted.count, 0, "building the model must not start yt-dlp")

        model.onAppear()
        try await waitUntil("yt-dlp's status", on: fixture.health) { fixture.health.statuses[.ytDlp] != nil }
        model.onAppear()
        // The 60 s wait before a new check never runs: the pane's answer covers the first URL.
        model.urlText = url.absoluteString
        model.urlTextDidChange()
        try await waitUntil("the ready URL", on: model) { model.downloadState == .readyToDownload }
        XCTAssertEqual(runner.checkStarted.count, 1)
    }
}

@MainActor
private struct Fixture {
    nonisolated static let ytDlp = URL(fileURLWithPath: "/fixture/yt-dlp")

    let jobRunner = JobRunner()
    let health: HelperToolHealth
    let useCase: DownloaderUseCase
    let context: ToolContext

    init(runner: any StreamingExternalProcessRunning, ytDlp: URL = Fixture.ytDlp) {
        let store = FixedSettingsStore(AppSettings(
            outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/out")),
            helperTools: HelperToolSettings(ytDlp: ytDlp)
        ))
        let appSettings = AppSettingsObserver(store: store)
        health = HelperToolHealth(
            probe: HelperToolProbe(
                runner: runner,
                referenceDate: YtDlpVersionPolicy.parseVersionDate("2026.09.27"),
                locator: HelperToolLocator(
                    managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                    systemDirectories: [],
                    isExecutable: { $0 == ytDlp.path }
                )
            ),
            appSettings: appSettings
        )
        useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: runner),
            helperProbe: health.probe,
            helperHealth: health,
            jobRunner: jobRunner,
            settingsStore: store,
            simulateRunner: runner
        )
        context = ToolContext.testing(
            settingsStore: store,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: EmptyOutputInboxStore()),
            jobRunner: jobRunner,
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: runner,
            appSettings: appSettings,
            helperHealth: health
        )
    }

    func start(_ url: URL) -> Task<Job, any Error> {
        let useCase = useCase
        // No retries: the job after a start finds its download runner idle and ends at once.
        let options = DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/dev/null/out"), retries: 1)
        return Task { try await useCase.simulateAndEnqueue(url: url, options: options) }
    }
}

/// yt-dlp whose version check and title lookup each answer once the test signals them. A cancelled lookup throws.
private final class GatedYtDlp: StreamingExternalProcessRunning, @unchecked Sendable {
    let checkStarted = TestEvent()
    let lookupStarted = TestEvent()
    let check = TestEvent()
    let lookup = TestEvent()
    /// Signaled when a call is about to return its answer.
    let answered = TestEvent()
    let lookupEnded = TestEvent()
    private let lookupFails: Bool
    /// `checkAnswer` and `checkAnswersAtOnce` are read and written only under `lock`.
    private let lock = NSLock()
    private var checkAnswer: ExternalProcessResult
    private var checkAnswersAtOnce = false

    init(
        checkAnswer: ExternalProcessResult = ExternalProcessResult(exitCode: 0, standardOutput: "2026.08.19\n", standardError: ""),
        lookupFails: Bool = false
    ) {
        self.checkAnswer = checkAnswer
        self.lookupFails = lookupFails
    }

    /// The answer of every check that starts from now on; with `atOnce` it does not wait for `check`.
    func setCheckAnswer(_ answer: ExternalProcessResult, atOnce: Bool = false) {
        lock.withLock { (checkAnswer, checkAnswersAtOnce) = (answer, atOnce) }
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        try await run(request, onStandardOutput: { _ in }, onStandardError: { _ in })
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        if request.arguments == ["--version"] {
            let (answer, atOnce) = lock.withLock { (checkAnswer, checkAnswersAtOnce) }
            checkStarted.signal()
            if !atOnce { await check.parkUntilSignaled() }
            answered.signal()
            return answer
        }
        lookupStarted.signal()
        defer { lookupEnded.signal() }
        let done = TestEvent()
        let lookup = lookup
        let waiter = Task {
            await lookup.parkUntilSignaled()
            done.signal()
        }
        await withTaskCancellationHandler { await done.parkUntilSignaled() } onCancel: { done.signal() }
        waiter.cancel()
        try Task.checkCancellation()
        answered.signal()
        return lookupFails
            ? ExternalProcessResult(exitCode: 1, standardOutput: "", standardError: "ERROR: Video unavailable")
            : ExternalProcessResult(exitCode: 0, standardOutput: "Sample Title\n", standardError: "")
    }
}
