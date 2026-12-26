@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import XCTest

/// yt-dlp prints only a percentage, at most four times a second. A slow download then repeats the same line for
/// minutes; each repeat must still count as a sign of life.
@MainActor
final class DownloadProgressActivityTests: XCTestCase {
    func testDownloadArgumentsLimitTheProgressLines() throws {
        let request = DownloadRequest(
            ytDlpURL: URL(fileURLWithPath: "/fixture/yt-dlp"),
            sourceURL: try XCTUnwrap(URL(string: "https://example.com/song")),
            outputDirectory: URL(fileURLWithPath: "/tmp/out")
        )
        let arguments = YtDlpDownloadCommandBuilder.downloadArguments(
            for: request, partialDirectory: URL(fileURLWithPath: "/tmp/out/.nmh-partial-test")
        )
        let index = try XCTUnwrap(arguments.firstIndex(of: "--progress-delta"))
        XCTAssertEqual(arguments[index + 1], "0.25")
    }

    /// The adapter ends a silent download after two minutes. Lines that repeat the same percentage are not silence.
    func testRepeatedPercentagesKeepTheStallMonitorAwake() {
        let clock = FakeDownloadStallClock(start: Date(timeIntervalSince1970: 0))
        let monitor = DownloadStallMonitor(clock: clock)
        for line in Array(repeating: "NIKO_PROGRESS:  0.1%", count: 5) + Array(repeating: "NIKO_PROGRESS:  N/A%", count: 5) {
            clock.advance(by: DownloadStallMonitor.stallWindowSeconds - 1)
            monitor.recordActivity(line: line)
            XCTAssertNil(monitor.stallFailureMessage())
        }
    }

    /// The pane's "has not reported new data" hint reads the job's log, which drops its oldest line for each new one
    /// once it is full: a full log of equal lines looks the same before and after a new line.
    func testARepeatedLineInAFullLogTakesTheSlowHintBack() async throws {
        let store = FixedSettingsStore(AppSettings(outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/out"))))
        let jobRunner = JobRunner(maximumLogEntriesPerJob: 2)
        let runner = ScriptedStreamingRunner()
        let appSettings = AppSettingsObserver(store: store)
        let context = ToolContext.testing(
            settingsStore: store,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: EmptyOutputInboxStore()),
            jobRunner: jobRunner,
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: runner,
            appSettings: appSettings
        )
        let nextLine = TestEvent()
        let useCase = RepeatingDownload(jobRunner: jobRunner, nextLine: nextLine)
        let model = DownloaderViewModel(context: context, useCase: useCase)
        let clock = FakeDownloadStallClock(start: Date(timeIntervalSince1970: 0))
        model.stallClock = clock
        model.urlText = "https://example.com/song"
        model.downloadState = .readyToDownload

        model.startDownload()
        for _ in 0..<2 { nextLine.signal() }
        try await waitUntil("the full log", on: model) { model.logEntries.count == 2 && model.job != nil }
        await passMainQueueTurns(3)
        clock.advance(by: DownloadStallMonitor.slowHintSeconds + 1)
        try await waitUntil("the slow hint", on: model) { model.slowHintVisible }

        nextLine.signal()
        try await waitUntil("the hint taken back", on: model) { !model.slowHintVisible }
        XCTAssertEqual(model.logEntries, ["NIKO_PROGRESS:  0.1%", "NIKO_PROGRESS:  0.1%"])
        model.cancelDownload()
    }
}

/// A download job that logs the same progress line each time the test signals `nextLine`.
private struct RepeatingDownload: DownloaderUseCaseRunning {
    let jobRunner: JobRunner
    let nextLine: TestEvent

    func simulateAndEnqueue(url: URL, options: DownloadJobOptions) async throws -> Job {
        let nextLine = nextLine
        return jobRunner.enqueue(title: "Download: Song", sourceToolID: .downloader) { progress in
            for line in 1...3 {
                await nextLine.parkUntilSignaled(times: line)
                progress.log("NIKO_PROGRESS:  0.1%")
            }
            try await runUntilCancelled()
        }
    }
}

/// The context needs a process runner; no test here starts a process.
private struct ScriptedStreamingRunner: StreamingExternalProcessRunning {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        ExternalProcessResult(exitCode: 1, standardOutput: "", standardError: "unused")
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        try await run(request)
    }
}
