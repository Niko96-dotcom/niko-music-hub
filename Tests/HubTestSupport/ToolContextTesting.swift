import AppCore
import Foundation

extension ToolContext {
    /// A context for one test, as `AppComposition` builds one: `ToolContext.init` takes the shared
    /// collaborators explicitly (architecture map gap 2), and this one factory, shared by the test targets, builds
    /// fresh ones for each collaborator a test leaves out.
    package static func testing(
        settingsStore: any SettingsStore,
        preferences: any PreferenceStore,
        outputInboxStore: any OutputInboxStore,
        jobRunner: any JobRunning,
        fileActions: any FileActions,
        launchAtLogin: any LaunchAtLoginControlling = NoopLaunchAtLoginController(),
        diagnostics: any Diagnostics,
        processRunner: any StreamingExternalProcessRunning,
        jobStatusCenter: ShellJobStatusCenter? = nil,
        navigationHistory: HubNavigationHistory? = nil,
        appSettings: AppSettingsObserver? = nil,
        router: QuickAccessRouter? = nil,
        settingsRepair: SettingsRepairModel? = nil,
        helperHealth: HelperToolHealth? = nil,
        audioCaptureActivity: AudioCaptureActivity? = nil
    ) -> ToolContext {
        ToolContext(
            settingsStore: settingsStore,
            preferences: preferences,
            outputInboxStore: outputInboxStore,
            jobRunner: jobRunner,
            fileActions: fileActions,
            launchAtLogin: launchAtLogin,
            diagnostics: diagnostics,
            processRunner: processRunner,
            jobStatusCenter: jobStatusCenter ?? ShellJobStatusCenter(jobRunner: jobRunner),
            navigationHistory: navigationHistory ?? HubNavigationHistory(),
            appSettings: appSettings ?? AppSettingsObserver(store: settingsStore),
            router: router ?? QuickAccessRouter(),
            settingsRepair: settingsRepair ?? SettingsRepairModel(store: settingsStore, backupDirectory: nil),
            helperHealth: helperHealth,
            audioCaptureActivity: audioCaptureActivity ?? AudioCaptureActivity()
        )
    }
}
