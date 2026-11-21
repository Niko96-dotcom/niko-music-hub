import AppCore
import HubTestSupport
import SwiftUI
import XCTest

final class AppCoreSmokeTests: XCTestCase {
    func testRegistryKeepsFirstFeatureForLaunch() throws {
        let first = SmokeFeature(id: "first", shortLabel: "First")
        let second = SmokeFeature(id: "second", shortLabel: "Second")

        let registry = try ToolRegistry(features: [first, second])

        XCTAssertEqual(registry.firstFeatureID, "first")
    }
}

private struct SmokeFeature: ToolFeature {
    let metadata: ToolMetadata

    init(id: ToolFeatureID, shortLabel: String) {
        metadata = ToolMetadata(
            id: id,
            displayName: shortLabel,
            shortLabel: shortLabel,
            systemImage: "wrench.and.screwdriver",
            section: .declared(by: id)
        )
    }

    @MainActor
    func makeView(context: ToolContext) -> AnyView {
        AnyView(EmptyView())
    }
}

extension ToolContext {
    static func smokeTest() -> ToolContext {
        ToolContext.testing(
            settingsStore: SmokeSettingsStore(),
            preferences: InMemoryPreferenceStore(),
            outputInboxStore: SmokeOutputInboxStore(),
            jobRunner: SmokeJobRunner(),
            fileActions: SmokeFileActions(),
            diagnostics: SmokeDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
    }
}

private struct SmokeSettingsStore: SettingsStore {
    func loadSettings() throws -> AppSettings { .default }
    func saveSettings(_ settings: AppSettings) throws {}
    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {}
}

private struct SmokeOutputInboxStore: OutputInboxStore {
    func listItems() throws -> [OutputInboxItem] { [] }
    func addItem(_ item: OutputInboxItem) throws {}
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}

private struct SmokeJobRunner: JobRunning {
    func listJobs() -> [Job] { [] }
    func job(id: Job.ID) -> Job? { nil }
    func enqueue(
        title: String,
        sourceToolID: ToolFeatureID,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        Job(sourceToolID: sourceToolID, title: title)
    }
    func cancelJob(id: Job.ID) {}
}

private struct SmokeFileActions: FileActions {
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

private struct SmokeDiagnostics: Diagnostics {
    func log(_ level: DiagnosticLevel, _ message: String) {}
}
