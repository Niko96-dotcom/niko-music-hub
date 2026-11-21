import Foundation

public struct PersistenceIssue: Identifiable, Equatable, Sendable {
    public var id: String
    public var title: String
    public var message: String

    public init(id: String, title: String, message: String) {
        self.id = id
        self.title = title
        self.message = message
    }
}

public struct ToolContext: Sendable {
    public let settingsStore: any SettingsStore
    public let preferences: any PreferenceStore
    /// The app's one Output Inbox: writers use `outputInbox.store`, pages read its items.
    public let outputInbox: OutputInboxModel
    public let jobRunner: any JobRunning
    public let fileActions: any FileActions
    public let launchAtLogin: any LaunchAtLoginControlling
    public let diagnostics: any Diagnostics
    public let jobStatusCenter: ShellJobStatusCenter
    public let navigationHistory: HubNavigationHistory
    /// Observable mirror of the persisted settings (see `AppSettingsObserver`).
    public let appSettings: AppSettingsObserver
    /// App routing store: tool-open and Settings-pane requests from features.
    public let router: QuickAccessRouter
    /// Explicit repair for settings that no longer decode (see `SettingsRepairModel`).
    public let settingsRepair: SettingsRepairModel
    /// What each helper (yt-dlp, FFmpeg, demucs-mlx) can do now, and its locator.
    public let helperHealth: HelperToolHealth
    /// Whether a take is capturing system audio: the Audio Recorder sets it, archive preview playback pauses on it.
    public let audioCaptureActivity: AudioCaptureActivity
    /// Starts every helper process (yt-dlp, FFmpeg, demucs-mlx, the CPR plugin reader). It records each one
    /// in the app's `LiveProcessGroupRegistry`, which quit reaps (ADR-019).
    public let processRunner: any StreamingExternalProcessRunning

    /// The shared collaborators have no default: a caller that left one out got a second job center,
    /// settings observer, router, repair model, history or recording signal that the rest of the app never
    /// sees (map gap 2, closed 2026-11-09). `AppComposition` builds each once; tests build theirs in one
    /// factory per test target. `helperHealth` alone stays optional: the archive smoke builds no helper
    /// probe or locator (only the composition may, "Injected helpers."), so a context without one derives
    /// it from its own runner and settings observer.
    public init(
        settingsStore: any SettingsStore,
        preferences: any PreferenceStore,
        outputInbox: OutputInboxModel,
        jobRunner: any JobRunning,
        fileActions: any FileActions,
        launchAtLogin: any LaunchAtLoginControlling = NoopLaunchAtLoginController(),
        diagnostics: any Diagnostics,
        processRunner: any StreamingExternalProcessRunning,
        jobStatusCenter: ShellJobStatusCenter,
        navigationHistory: HubNavigationHistory,
        appSettings: AppSettingsObserver,
        router: QuickAccessRouter,
        settingsRepair: SettingsRepairModel,
        helperHealth: HelperToolHealth? = nil,
        audioCaptureActivity: AudioCaptureActivity
    ) {
        self.settingsStore = settingsStore
        self.preferences = preferences
        self.outputInbox = outputInbox
        self.jobRunner = jobRunner
        self.fileActions = fileActions
        self.launchAtLogin = launchAtLogin
        self.diagnostics = diagnostics
        self.processRunner = processRunner
        self.jobStatusCenter = jobStatusCenter
        self.navigationHistory = navigationHistory
        self.appSettings = appSettings
        self.router = router
        self.settingsRepair = settingsRepair
        self.helperHealth = helperHealth ?? HelperToolHealth(
            probe: HelperToolProbe(runner: processRunner, locator: HelperToolLocator(runtime: .current)),
            appSettings: appSettings
        )
        self.audioCaptureActivity = audioCaptureActivity
    }
}
