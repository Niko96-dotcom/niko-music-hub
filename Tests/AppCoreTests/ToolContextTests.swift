import AppCore
import HubTestSupport
import XCTest

@MainActor
final class ToolContextTests: XCTestCase {
    func testContextInjectsSharedServices() throws {
        let context = ToolContext.testFixture()
        let settings = try context.settingsStore.loadSettings()

        XCTAssertEqual(settings.outputFolder.url.lastPathComponent, "Inbox")
        XCTAssertTrue(try context.outputInbox.store.listItems().isEmpty)
        XCTAssertTrue(context.jobRunner.listJobs().isEmpty)
    }

    /// The recording signal has no process-wide fallback: the composition passes the
    /// app's one signal, and every other context gets its own.
    @MainActor
    func testContextsBuiltWithoutARecordingSignalNeverShareOne() {
        let first = ToolContext.testFixture()
        let second = ToolContext.testFixture()
        XCTAssertFalse(first.audioCaptureActivity === second.audioCaptureActivity)

        first.audioCaptureActivity.setActive(true, owner: UUID())
        XCTAssertTrue(first.audioCaptureActivity.isActive)
        XCTAssertFalse(second.audioCaptureActivity.isActive)
    }

    func testAppCompositionDoesNotEraseIsolatedSettingsOnLaunch() throws {
        let source = try String(
            contentsOfFile: "Sources/NikoMusicHub/AppComposition.swift",
            encoding: .utf8
        )

        XCTAssertFalse(source.contains("removePersistentDomain(forName: suiteName)"))
    }
}

private extension ToolContext {
    @MainActor
    static func testFixture() -> ToolContext {
        ToolContext.testing(
            settingsStore: FixtureSettingsStore(),
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: FixtureOutputInboxStore()),
            jobRunner: FixtureJobRunner(),
            fileActions: FixtureFileActions(),
            diagnostics: FixtureDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
    }
}

private struct FixtureSettingsStore: SettingsStore {
    func loadSettings() throws -> AppSettings {
        AppSettings(outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/Niko Music Hub/Inbox")))
    }

    func saveSettings(_ settings: AppSettings) throws {}

    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {}
}

private struct FixtureOutputInboxStore: OutputInboxStore {
    func listItems() throws -> [OutputInboxItem] { [] }
    func addItem(_ item: OutputInboxItem) throws {}
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}

private struct FixtureJobRunner: JobRunning {
    func listJobs() -> [Job] { [] }
    func job(id: Job.ID) -> Job? { nil }
    func enqueue(
        title: String,
        sourceToolID: HubTool,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        Job(sourceToolID: sourceToolID, title: title)
    }
    func cancelJob(id: Job.ID) {}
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

private struct FixtureDiagnostics: Diagnostics {
    func log(_ level: DiagnosticLevel, _ message: String) {}
}
