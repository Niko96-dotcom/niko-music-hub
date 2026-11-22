import AppCore
@testable import FeatureArchiveBrowser
import Foundation
import HubTestSupport

@MainActor
enum TestToolContext {
    static func make() -> ToolContext {
        make(
            settingsStore: UserDefaultsSettingsStore(
                userDefaults: UserDefaults(suiteName: "FeatureArchiveBrowserTests.\(UUID())")!,
                key: "settings"
            )
        )
    }

    static func make(
        settingsStore: SettingsStore,
        fileActions: (any FileActions)? = nil,
        diagnostics: any Diagnostics = CapturingDiagnostics()
    ) -> ToolContext {
        let jobRunner = JobRunner()
        // ToolContext.init takes the shared collaborators explicitly (architecture map gap 2); each test gets fresh ones.
        return ToolContext(
            settingsStore: settingsStore,
            preferences: InMemoryPreferenceStore(),
            outputInbox: OutputInboxModel { onDidChange in
                JSONOutputInboxStore(
                    storageURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("inbox-\(UUID()).json"),
                    onDidChange: onDidChange
                )
            },
            jobRunner: jobRunner,
            fileActions: fileActions ?? TestFileActions(),
            diagnostics: diagnostics,
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            jobStatusCenter: ShellJobStatusCenter(jobRunner: jobRunner),
            navigationHistory: HubNavigationHistory(),
            appSettings: AppSettingsObserver(store: settingsStore),
            router: QuickAccessRouter(),
            settingsRepair: SettingsRepairModel(store: settingsStore, backupDirectory: nil),
            audioCaptureActivity: AudioCaptureActivity()
        )
    }

    static func make(fileActions: any FileActions) -> ToolContext {
        make(settingsStore: UserDefaultsSettingsStore(
            userDefaults: UserDefaults(suiteName: "FeatureArchiveBrowserTests.\(UUID())")!,
            key: "settings"
        ), fileActions: fileActions)
    }
}

extension ArchiveLibraryStore {
    /// What Settings > Music archive > Remove does: edit the stored scan list.
    /// The archive answers the save's publish with `followStoredSettings()`;
    /// tests run that reaction at once instead of waiting a main-queue turn.
    func removeFolderAsSettingsDoes(_ folder: URL) throws {
        try settingsStore.updateSettings { $0 = ArchiveScanList().removing(folder, from: $0) }
        followStoredSettings()
    }
}
