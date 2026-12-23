@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import XCTest

/// Actual fixture chain: ExternalProcessRunning -> YtDlpDownloader ->
/// DownloaderUseCase -> real JobRunner -> DownloaderViewModel.
/// No real helpers or API calls; all output roots are unique disposable
/// directories with cleanup.
@MainActor
final class DownloaderMixedPlaylistIntegrationTests: XCTestCase {
    func testFailureWithNoOutputMarkerCannotClaimCompletion() async throws {
        let outputDir = try makeTemporaryDirectory(prefix: "DownloaderMixedEmpty")
        defer { try? FileManager.default.removeItem(at: outputDir) }

        let locator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { $0 == "/fixture/yt-dlp" }
        )
        let versionRunner = SimulateTitleRunner(title: "Playlist Title")
        let helperProbe = HelperToolProbe(runner: versionRunner, referenceDate: YtDlpVersionPolicy.parseVersionDate("2026.09.27"), locator: locator)
        let jobRunner = JobRunner()
        let settings = AppSettings(
            outputFolder: StoredFolderLocation(url: outputDir),
            helperTools: HelperToolSettings(ytDlp: URL(fileURLWithPath: "/fixture/yt-dlp"))
        )
        let settingsStore = FixedSettingsStore(settings)
        let downloader = YtDlpDownloader(runner: EmptyFailureIntegrationRunner())
        let useCase = DownloaderUseCase(
            downloader: downloader,
            helperProbe: helperProbe,
            jobRunner: jobRunner,
            settingsStore: settingsStore,
            simulateRunner: versionRunner
        )
        let inbox = RecordingOutputInboxStore()
        let viewModel = makeIntegrationViewModel(
            settingsStore: settingsStore,
            useCase: useCase,
            jobRunner: jobRunner,
            outputInboxStore: inbox,
            helperProbe: helperProbe
        )

        viewModel.urlText = "https://example.com/watch?v=missing"
        viewModel.downloadState = .readyToDownload
        viewModel.startDownload()

        try await waitUntil("the download's end", on: viewModel) { viewModel.downloadState != .downloading }
        guard case .failed = viewModel.downloadState else {
            XCTFail("Expected failed when failure has no outputs, got \(viewModel.downloadState)")
            return
        }
        XCTAssertNotEqual(viewModel.statusMessage, DownloaderCopy.alreadyExistsInInbox)
        XCTAssertNotEqual(viewModel.statusMessage, "Downloaded")
        XCTAssertTrue(viewModel.outputURLs.isEmpty)
        XCTAssertTrue(inbox.items.isEmpty)
    }

    // MARK: - Seams (reuse ViewModel helper setup; real useCase is injected)

    private func makeIntegrationViewModel(
        settingsStore: FixedSettingsStore,
        useCase: DownloaderUseCase,
        jobRunner: JobRunner,
        outputInboxStore: RecordingOutputInboxStore,
        helperProbe: HelperToolProbe
    ) -> DownloaderViewModel {
        let appSettings = AppSettingsObserver(store: settingsStore)
        let context = ToolContext.testing(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: outputInboxStore),
            jobRunner: jobRunner,
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            appSettings: appSettings,
            helperHealth: HelperToolHealth(probe: helperProbe, appSettings: appSettings)
        )
        return DownloaderViewModel(
            context: context,
            useCase: useCase,
            formatSelection: .default,
            debounceDuration: .milliseconds(5)
        )
    }

    private func makeTemporaryDirectory(prefix: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

// MARK: - Fixture runners (no real helpers or API calls)

private struct EmptyFailureIntegrationRunner: ExternalProcessRunning {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        ExternalProcessResult(
            exitCode: 1,
            standardOutput: "",
            standardError: "ERROR: [youtube] abc: Video unavailable"
        )
    }
}
