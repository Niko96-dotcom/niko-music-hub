import NikoMusicHubKit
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
            settingsStore: FixedSettingsStore(
                AppSettings(outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/Niko Music Hub/Inbox")))
            ),
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel(store: EmptyOutputInboxStore()),
            jobRunner: IdleJobRunner(),
            fileActions: TestFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
    }
}
