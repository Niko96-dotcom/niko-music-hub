import AppCore
import AppKit
import AppUpdates
import Combine
import FeatureAudioConverter
import NikoMusicCore
import ProjectVaultRuntime
import SwiftUI

@MainActor
final class HubSettingsSession: ObservableObject {
    let context: ToolContext
    let appearanceController: AppAppearanceController
    let updateController: AppUpdateController
    /// Project Vault recovery export and import; nil when the archive database is damaged.
    let vaultRecoveryService: ProjectVaultRecoveryService?
    let shellSession: HubShellSession

    @Published var settings: AppSettings = .default
    @Published var launchAtLogin = false
    @Published var launchAtLoginError: String?
    @Published var launchAtLoginNeedsApproval = false
    @Published var settingsLoadError: String?
    @Published var saveError: String?
    @Published var helperPathError: String?

    private var settingsObserverCancellable: AnyCancellable?
    private var repairObserverCancellable: AnyCancellable?
    private var repairChangeForwarder: AnyCancellable?
    /// Counts switch flips, so a background read that started before a flip is dropped.
    private var launchAtLoginChanges = 0

    /// Explicit repair for settings that no longer decode (shared with the main window).
    var settingsRepair: SettingsRepairModel { context.settingsRepair }

    let recordingDurationChoices = RecordingDurationOptions.supportedMinutes

    init(
        context: ToolContext,
        appearanceController: AppAppearanceController,
        updateController: AppUpdateController,
        vaultRecoveryService: ProjectVaultRecoveryService?,
        shellSession: HubShellSession
    ) {
        self.context = context
        self.appearanceController = appearanceController
        self.updateController = updateController
        self.vaultRecoveryService = vaultRecoveryService
        self.shellSession = shellSession
        self.settings = Self.normalized(context.appSettings.settings)
        // Follow external writers (Recorder slider, vault runtime) while the
        // window is open; own persists round-trip through here as no-ops.
        settingsObserverCancellable = context.appSettings.$settings
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] settings in
                guard let self else { return }
                let normalized = Self.normalized(settings)
                guard normalized != self.settings else { return }
                self.settings = normalized
            }
        // A repair from either window makes the stored settings readable again;
        // reload so the form and saving come back without reopening Settings.
        repairObserverCancellable = context.settingsRepair.$needsRepair
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] needsRepair in
                guard let self, !needsRepair, self.settingsLoadError != nil else { return }
                self.refresh()
            }
        // The banner reads the repair model's error/result text through this
        // session, so its changes must re-render the Settings form too.
        repairChangeForwarder = context.settingsRepair.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func repairSettings() {
        if settingsRepair.repair() {
            refresh()
        }
    }

    /// The form only offers the supported recording caps.
    private static func normalized(_ settings: AppSettings) -> AppSettings {
        var settings = settings
        settings.maxRecordingDurationMinutes = RecordingDurationOptions.normalized(settings.maxRecordingDurationMinutes)
        return settings
    }

    var updatesFooter: String {
        updateController.status.isUnavailable
            ? "Update checks are switched off for this build."
            : "Every update is signature-checked before it installs."
    }

    var maxRecordingBinding: Binding<Int> {
        Binding(
            get: { self.settings.maxRecordingDurationMinutes },
            set: { newValue in
                let normalized = RecordingDurationOptions.normalized(newValue)
                let settings = self.settings
                let previous = settings.maxRecordingDurationMinutes
                self.settings.maxRecordingDurationMinutes = normalized
                if !self.persistSettings({ $0.maxRecordingDurationMinutes = normalized }) {
                    self.settings.maxRecordingDurationMinutes = previous
                }
            }
        )
    }

    var appearanceBinding: Binding<AppAppearance> {
        Binding(
            get: { self.settings.appearance },
            set: { newValue in
                let settings = self.settings
                let previous = settings.appearance
                self.settings.appearance = newValue
                self.appearanceController.apply(newValue)
                if !self.persistSettings({ $0.appearance = newValue }) {
                    self.settings.appearance = previous
                    self.appearanceController.apply(previous)
                }
            }
        )
    }

    var scanExclusionBinding: Binding<String> {
        Binding(
            get: { self.settings.scanExclusionTerms },
            set: { newValue in
                let previous = self.settings.scanExclusionTerms
                self.settings.scanExclusionTerms = newValue
                if !self.persistSettings({ $0.scanExclusionTerms = newValue }) {
                    self.settings.scanExclusionTerms = previous
                }
            }
        )
    }

    var showMenuBarExtraBinding: Binding<Bool> {
        Binding(
            get: { self.settings.showMenuBarExtra },
            set: { newValue in
                let previous = self.settings.showMenuBarExtra
                self.settings.showMenuBarExtra = newValue
                if self.persistSettings({ $0.showMenuBarExtra = newValue }) {
                    self.shellSession.applyShowMenuBarExtra(newValue)
                } else {
                    self.settings.showMenuBarExtra = previous
                }
            }
        )
    }

    func refresh() {
        do {
            settings = Self.normalized(try context.settingsStore.loadSettings())
            settingsLoadError = nil
            appearanceController.apply(settings.appearance)
            shellSession.applyShowMenuBarExtra(settings.showMenuBarExtra)
        } catch {
            settings = .default
            settingsLoadError = SettingsRepairModel.pausedMessage
            context.diagnostics.log(.error, "Settings load failed: \(error)")
            settingsRepair.refresh()
        }
        launchAtLoginError = nil
        launchAtLoginNeedsApproval = false
        saveError = nil
        helperPathError = nil
    }

    @discardableResult
    func persistSettings(_ update: @escaping @Sendable (inout AppSettings) -> Void) -> Bool {
        guard settingsLoadError == nil else {
            saveError = "Settings were not saved because some settings couldn't be read."
            return false
        }
        do {
            try context.settingsStore.updateSettings(update)
            settings = try context.settingsStore.loadSettings()
            saveError = nil
            return true
        } catch {
            saveError = "Could not save settings."
            context.diagnostics.log(.error, "Settings save failed")
            return false
        }
    }

    /// Reads the login item in the background: the read is a blocking call to a
    /// system service, and it made the first opening of Settings wait. The switch
    /// shows the stored state when the read is back, unless the person flipped it
    /// first.
    func refreshLaunchAtLogin() async {
        let controller = context.launchAtLogin
        let changesBefore = launchAtLoginChanges
        let enabled = await Task.detached(priority: .userInitiated) { controller.isEnabled() }.value
        guard launchAtLoginChanges == changesBefore else { return }
        launchAtLogin = enabled
    }

    /// The switch's only writer: a background read or a rollback sets
    /// `launchAtLogin` directly and so never registers or unregisters anything.
    var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { self.launchAtLogin },
            set: { self.setLaunchAtLogin($0) }
        )
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginChanges += 1
        // The switch can still show the state from before the background read;
        // when macOS already has the asked-for state, only the switch follows
        // (and a login item awaiting approval is not unregistered).
        guard enabled != context.launchAtLogin.isEnabled() else {
            launchAtLogin = enabled
            return
        }
        do {
            try context.launchAtLogin.setEnabled(enabled)
            launchAtLogin = context.launchAtLogin.isEnabled()
            launchAtLoginError = nil
        } catch let error as LaunchAtLoginError {
            launchAtLogin = context.launchAtLogin.isEnabled()
            switch error {
            case .registrationFailed(let message):
                launchAtLoginError = message
            }
        } catch {
            launchAtLogin = context.launchAtLogin.isEnabled()
            launchAtLoginError = error.localizedDescription
        }
        // A switch that snaps back because macOS waits for approval gets a plain
        // sentence and a way to System Settings, with or without an error.
        launchAtLoginNeedsApproval = enabled && !launchAtLogin && context.launchAtLogin.needsApproval()
        if launchAtLoginNeedsApproval {
            launchAtLoginError = LaunchAtLoginCopy.needsApproval
        }
    }

    func openLoginItemsSettings() {
        context.launchAtLogin.openApprovalSettings()
    }

    func chooseOutputFolder() {
        guard settingsLoadError == nil else {
            saveError = "Settings were not saved because some settings couldn't be read."
            return
        }
        guard let folder = context.fileActions.chooseOutputFolder() else { return }
        do {
            try ToolOutputGuard(settings: settings).validate(folder)
        } catch {
            saveError = error.localizedDescription
            return
        }
        let previous = settings.outputFolder
        settings.outputFolder = StoredFolderLocation(url: folder)
        if !persistSettings({ $0.outputFolder = StoredFolderLocation(url: folder) }) {
            settings.outputFolder = previous
        }
    }
}

struct SettingsView: View {
    @Environment(\.openWindow) private var openWindow

    let pane: HubSettingsPane

    @ObservedObject var session: HubSettingsSession
    @ObservedObject var router: QuickAccessRouter

    init(
        session: HubSettingsSession,
        router: QuickAccessRouter,
        pane: HubSettingsPane
    ) {
        self.session = session
        self.router = router
        self.pane = pane
    }

    var body: some View {
        // Fixed 680pt column, centered: hubToolContentColumn's 680 cap already
        // includes its own horizontal padding (real content is 648), so an outer
        // 712 box would pool 32pt of slack on the right. 680 fits the padded
        // column exactly — zero slack, symmetric gaps by construction.
        HubToolPage {
            settingsLoadErrorBanner
            paneContent
        }
        .frame(width: HubToolLayout.maxContentWidth)
        .frame(maxWidth: .infinity)
        // A save can fail from any row of a scrolled pane. Pinned below the form,
        // the refusal shows without scrolling; after the last card it sat below
        // the window.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            saveErrorBanner
        }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch pane {
        case .general:
            SettingsGeneralSection(
                settingsAvailable: session.settingsLoadError == nil,
                appearance: session.appearanceBinding,
                launchAtLogin: session.launchAtLoginBinding,
                launchAtLoginError: session.launchAtLoginError,
                launchAtLoginNeedsApproval: session.launchAtLoginNeedsApproval,
                showMenuBarExtra: session.showMenuBarExtraBinding,
                onOpenLoginItems: session.openLoginItemsSettings
            )
            SettingsOutputSection(
                outputFolderPath: session.settings.outputFolder.url.path,
                settingsAvailable: session.settingsLoadError == nil,
                onChooseFolder: session.chooseOutputFolder,
                onRevealFolder: revealOutputFolder
            )
            SettingsAudioConversionSection(
                preset: session.settings.audioPreset,
                onEditInConverter: openWAVConverter
            )
            SettingsRecordingSection(
                maxDurationMinutes: session.maxRecordingBinding,
                durationChoices: session.recordingDurationChoices,
                settingsAvailable: session.settingsLoadError == nil
            )
            SettingsPrivacySection {
                SystemPrivacySettings.openSystemAudioRecordingSettings()
            }
        case .archive:
            SettingsArchivePane(
                roots: ArchiveScanList.scannedRoots(in: session.settings),
                scanExclusions: session.scanExclusionBinding,
                onAddRoot: addArchiveRoot,
                onRemoveRoot: removeArchiveRoot
            )
        case .vault:
            ProjectVaultSettingsView(
                context: session.context,
                recoveryService: session.vaultRecoveryService,
                settings: $session.settings,
                settingsAvailable: session.settingsLoadError == nil,
                onSave: saveProjectVaultSettings
            )
        case .helpers:
            SettingsHelpersPane(
                helperTools: session.settings.helperTools,
                settingsAvailable: session.settingsLoadError == nil,
                helperPathError: $session.helperPathError,
                chooseExecutable: { prompt in
                    session.context.fileActions.chooseExecutable(prompt: prompt)
                },
                onSetPath: setHelperToolPath,
                onInstallTools: openHelperSetup
            )
        case .updates:
            SettingsUpdatesPane(
                controller: session.updateController,
                footer: session.updatesFooter
            )
        }
    }

    @ViewBuilder
    private var settingsLoadErrorBanner: some View {
        if let settingsLoadError = session.settingsLoadError {
            SettingsErrorBanner(
                message: settingsLoadError,
                tone: .warning,
                detail: session.settingsRepair.errorMessage,
                actionLabel: "Repair Settings",
                action: session.repairSettings
            )
        } else if let repaired = session.settingsRepair.resultMessage {
            SettingsErrorBanner(message: repaired, tone: .success)
        }
    }

    @ViewBuilder
    private var saveErrorBanner: some View {
        if let saveError = session.saveError {
            SettingsErrorBanner(message: saveError, tone: .error)
                .padding(.horizontal, HubToolLayout.horizontalPadding)
                .padding(.vertical, HubDesignSystem.Spacing.controlGap)
                .frame(width: HubToolLayout.maxContentWidth)
                .frame(maxWidth: .infinity)
                .background(.bar)
        }
    }

    private func revealOutputFolder() {
        session.context.fileActions.revealInFinder(session.settings.outputFolder.url)
    }

    /// Settings saves the scan list; the archive follows the store. A failed
    /// save, or folder access that could not be saved, shows in the banner.
    private func addArchiveRoot() {
        guard let folder = session.context.fileActions.chooseDirectory(prompt: "Add Folder") else { return }
        let bookmark = try? FoundationSecurityScopedBookmarks().makeBookmark(for: folder.standardizedFileURL)
        let saved = session.persistSettings { $0 = ArchiveScanList().adding(folder, bookmark: bookmark, to: $0) }
        if saved, bookmark == nil {
            session.saveError = "Access to “\(folder.lastPathComponent)” could not be saved. You may need to choose the folder again after quit."
        }
    }

    private func removeArchiveRoot(_ root: StoredMusicRoot) {
        _ = session.persistSettings { $0 = ArchiveScanList().removing(root.fallbackURL, from: $0) }
    }

    private func setHelperToolPath(_ tool: SettingsHelperTool, to url: URL?) {
        let previous = session.settings.helperTools[keyPath: tool.keyPath]
        session.settings.helperTools[keyPath: tool.keyPath] = url
        if !session.persistSettings({ $0.helperTools[keyPath: tool.keyPath] = url }) {
            session.settings.helperTools[keyPath: tool.keyPath] = previous
        }
    }

    /// The archive follows the stored Vault settings itself.
    private func saveProjectVaultSettings(_ update: @escaping @Sendable (inout AppSettings) -> Void) -> Bool {
        session.persistSettings(update)
    }

    private func openWAVConverter() {
        router.execute(.openTool(.wavConverter))
        openWindow(id: "main")
        NSApp.activate()
    }

    private func openHelperSetup() {
        router.requestHelperToolSetup()
        openWindow(id: "main")
        NSApp.activate()
    }
}

// MARK: - General section

/// "General" section: appearance chips, the single Open-at-login writer and the
/// menu bar extra toggle. Kept in this file with the session — the source-pinned
/// AppCore tests read the login toggle and menu bar copy from here.
private struct SettingsGeneralSection: View {
    let settingsAvailable: Bool
    @Binding var appearance: AppAppearance
    @Binding var launchAtLogin: Bool
    let launchAtLoginError: String?
    let launchAtLoginNeedsApproval: Bool
    @Binding var showMenuBarExtra: Bool
    let onOpenLoginItems: () -> Void

    var body: some View {
        SettingsSection(title: "General") {
            SettingsRow("Appearance") {
                HubChoiceChips(
                    "Appearance",
                    selection: $appearance,
                    choices: AppAppearance.allCases.map { .init($0, label: $0.label, help: $0.help) }
                )
                .disabled(!settingsAvailable)
            }
            SettingsRowDivider()
            SettingsRow("Open at login") {
                Toggle("Open at login", isOn: $launchAtLogin)
                    .toggleStyle(.switch)
                    .tint(HubDesignSystem.Palette.indicator)
                    .labelsHidden()
            }
            if let launchAtLoginError {
                SettingsRowDivider()
                inlineWarning(launchAtLoginError)
                    .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
                    .padding(.vertical, 10)
                if launchAtLoginNeedsApproval {
                    SettingsRow("Login Items") {
                        HubLabeledButton(
                            icon: "gearshape",
                            label: "Open Login Items",
                            style: .secondary,
                            help: "Open System Settings › General › Login Items",
                            action: onOpenLoginItems
                        )
                    }
                }
            }
            SettingsRowDivider()
            SettingsRow("Show in menu bar") {
                Toggle("Show in menu bar", isOn: $showMenuBarExtra)
                    .toggleStyle(.switch)
                    .tint(HubDesignSystem.Palette.indicator)
                    .labelsHidden()
                    .disabled(!settingsAvailable)
            }
        }
    }

    private func inlineWarning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(HubDesignSystem.Typography.bodySmall())
            .foregroundStyle(HubDesignSystem.Colors.warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(HubDesignSystem.Spacing.controlGap)
            .hubCard(cornerRadius: HubDesignSystem.Radius.row, state: .warning)
    }
}

// MARK: - Archive pane

/// Music archive pane: the stored scan list, board compaction, scan exclusions.
private struct SettingsArchivePane: View {
    /// `ArchiveScanList.scannedRoots`: Scan-only folders, plus the Vault Active
    /// folder while Vault is on (changed in the Project Vault pane, so no Remove).
    let roots: [StoredMusicRoot]
    @Binding var scanExclusions: String
    let onAddRoot: () -> Void
    let onRemoveRoot: (StoredMusicRoot) -> Void
    /// Board preference (read by ArchiveBoardView via the same key).
    @AppStorage("hub.archive.compactEmptyStages") private var compactEmptyStages = false

    var body: some View {
        SettingsSection(
            title: "Music archive",
            footer: "Read-only. Nothing moves or gets deleted unless you confirm a Project Vault archive"
        ) {
            archiveRootsSection
            SettingsRowDivider()
            SettingsRow("Collapse empty board columns") {
                Toggle("Collapse empty board columns", isOn: $compactEmptyStages)
                    .toggleStyle(.switch)
                    .tint(HubDesignSystem.Palette.indicator)
                    .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Scan exclusions",
                description: "Skips folders whose names contain these words. Separate with commas."
            ) {
                TextField(
                    "Scan exclusions",
                    text: $scanExclusions,
                    prompt: Text("backup, tmp, archive")
                        .foregroundColor(HubDesignSystem.Palette.textTertiary)
                )
                .accessibilityHint("Skips folders whose names contain these words. Separate with commas.")
                .textFieldStyle(.plain)
                .font(HubDesignSystem.Typography.body())
                .foregroundStyle(HubDesignSystem.Palette.textPrimary)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .hubSurface(.field, cornerRadius: HubDesignSystem.Radius.row)
                .frame(minWidth: 140, maxWidth: 260)
            }
        }
    }

    @ViewBuilder
    private var archiveRootsSection: some View {
        if roots.isEmpty {
            Text("No folders yet. Add the one with your song projects.")
                .font(HubDesignSystem.Typography.bodySmall())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ForEach(Array(roots.enumerated()), id: \.element.id) { index, root in
                if index > 0 {
                    SettingsRowDivider()
                }
                archiveRootRow(root)
            }
        }
        SettingsRowDivider()
        SettingsRow("Add folder") {
            HubLabeledButton(
                icon: "folder.badge.plus",
                label: "Add",
                style: .secondary,
                help: "Choose a Cubase or Ableton projects folder to scan",
                action: onAddRoot
            )
        }
    }

    @ViewBuilder
    private func archiveRootRow(_ root: StoredMusicRoot) -> some View {
        let folder = root.fallbackURL
        let name = folder.lastPathComponent.isEmpty ? "Folder" : folder.lastPathComponent
        if root.role == .scanOnly {
            SettingsRow(name, description: folder.path) {
                HubIconButton(
                    systemImage: "trash",
                    accessibilityLabel: "Remove from scan list",
                    help: "Remove \(folder.lastPathComponent) from scan list",
                    role: .destructive
                ) {
                    onRemoveRoot(root)
                }
            }
        } else {
            SettingsRow(name, description: "Project Vault Active Projects") {
                EmptyView()
            }
        }
    }
}

// MARK: - Helpers pane

/// The four overridable helper executables, in pane order.
private enum SettingsHelperTool {
    case ffmpeg
    case ffprobe
    case ytDlp
    case demucsMlx

    var label: String {
        switch self {
        case .ffmpeg: return "FFmpeg"
        case .ffprobe: return "ffprobe"
        case .ytDlp: return "yt-dlp"
        case .demucsMlx: return "demucs-mlx"
        }
    }

    var prompt: String {
        "Choose \(label)"
    }

    var keyPath: WritableKeyPath<HelperToolSettings, URL?> {
        switch self {
        case .ffmpeg: return \.ffmpeg
        case .ffprobe: return \.ffprobe
        case .ytDlp: return \.ytDlp
        case .demucsMlx: return \.demucsMlx
        }
    }
}

/// Helper tools pane: one row per executable with choose / auto-detect and an
/// inline validation warning under the offending row.
private struct SettingsHelpersPane: View {
    let helperTools: HelperToolSettings
    let settingsAvailable: Bool
    @Binding var helperPathError: String?
    let chooseExecutable: (String) -> URL?
    let onSetPath: (SettingsHelperTool, URL?) -> Void
    let onInstallTools: () -> Void

    var body: some View {
        SettingsSection(
            title: "Helper tools",
            footer: "Paths are only needed for helpers installed somewhere else"
        ) {
            SettingsRow(
                "Install or update",
                description: "Downloads yt-dlp, FFmpeg and demucs-mlx into the app"
            ) {
                HubLabeledButton(
                    icon: "arrow.down.circle",
                    label: "Install Tools",
                    style: .secondary
                ) {
                    onInstallTools()
                }
            }
            SettingsRowDivider()
            helperPathRow(.ffmpeg)
            SettingsRowDivider()
            helperPathRow(.ffprobe)
            SettingsRowDivider()
            helperPathRow(.ytDlp)
            SettingsRowDivider()
            helperPathRow(.demucsMlx)
        }
    }

    private func helperPathRow(_ tool: SettingsHelperTool) -> some View {
        let label = tool.label
        let url = helperTools[keyPath: tool.keyPath]
        return Group {
            SettingsRow(
                label,
                description: url?.path ?? "Auto-detect"
            ) {
                HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                    HubLabeledButton(
                        icon: "ellipsis",
                        label: tool.prompt,
                        style: .ghost,
                        isEnabled: settingsAvailable
                    ) {
                        choosePath(for: tool)
                    }

                    if url != nil {
                        HubIconButton(
                            systemImage: "xmark",
                            accessibilityLabel: "Use auto-detect for \(label)",
                            help: "Use auto-detect for \(label)",
                            isEnabled: settingsAvailable
                        ) {
                            onSetPath(tool, nil)
                        }
                    }
                }
            }
            if let helperPathError,
               helperPathError.hasPrefix("\(label): ") {
                SettingsRowDivider()
                Text(helperPathError)
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func choosePath(for tool: SettingsHelperTool) {
        guard let chosen = chooseExecutable(tool.prompt) else { return }
        if let validationError = HelperExecutableValidation.validate(url: chosen) {
            helperPathError = "\(tool.label): \(validationError)"
            return
        }
        helperPathError = nil
        onSetPath(tool, chosen)
    }
}

// MARK: - Settings section

/// Titled group card. Rows go directly inside (no cards inside cards); the
/// optional footer sits under the card in caption type.
struct SettingsSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder let content: Content

    init(
        title: String,
        footer: String? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
            HubSectionHeader(title)

            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubSurface(.panel, state: .normal, cornerRadius: HubDesignSystem.Radius.popover)

            if let footer {
                Text(footer)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// One grouped-form row: label (+ optional one-line description) on the left,
/// control flush right. Rows bring their own padding; the section card has none.
struct SettingsRow<Control: View>: View {
    private let label: String
    private let description: String?
    private let control: Control

    init(_ label: String, description: String? = nil, @ViewBuilder control: () -> Control) {
        self.label = label
        self.description = description
        self.control = control()
    }

    var body: some View {
        HStack(spacing: HubDesignSystem.Spacing.controlGap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(HubDesignSystem.Typography.body().weight(.medium))
                    .foregroundStyle(HubDesignSystem.Palette.textPrimary)
                if let description {
                    Text(description)
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: HubDesignSystem.Spacing.controlGap)
            control
        }
        .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Hairline between rows: inset on the left to the label's leading edge,
/// running to the card's right edge. No separator after the last row.
struct SettingsRowDivider: View {
    var body: some View {
        HubDesignSystem.Palette.separator
            .frame(height: 1)
            .padding(.leading, HubDesignSystem.Spacing.cardPadding)
    }
}

/// Full-width warning/error card shown above or below the pane content, with
/// an optional recovery action (verb + noun) on the trailing edge.
struct SettingsErrorBanner: View {
    enum Tone {
        case warning
        case error
        case success
    }

    let message: String
    let tone: Tone
    var detail: String? = nil
    var actionLabel: String? = nil
    var actionIcon: String = "wrench.and.screwdriver"
    var action: (() -> Void)? = nil

    private var foreground: Color {
        switch tone {
        case .warning: return HubDesignSystem.Colors.warning
        case .error: return HubDesignSystem.Colors.danger
        case .success: return HubDesignSystem.Palette.textPrimary
        }
    }

    private var symbol: String {
        tone == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var cardState: HubDesignSystem.ControlState {
        switch tone {
        case .warning: return .warning
        case .error: return .error
        case .success: return .normal
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: HubDesignSystem.Spacing.controlGap) {
            VStack(alignment: .leading, spacing: 2) {
                Label(message, systemImage: symbol)
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(foreground)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(detail)
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Colors.danger)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let actionLabel, let action {
                HubLabeledButton(icon: actionIcon, label: actionLabel, style: .secondary, action: action)
            }
        }
        .padding(HubDesignSystem.Spacing.section)
        .hubCard(cornerRadius: HubDesignSystem.Radius.row, state: cardState)
    }
}

/// "Output" section of the General pane: current output folder plus Choose / Reveal.
struct SettingsOutputSection: View {
    let outputFolderPath: String
    let settingsAvailable: Bool
    let onChooseFolder: () -> Void
    let onRevealFolder: () -> Void

    var body: some View {
        SettingsSection(
            title: "Output"
        ) {
            SettingsRow(
                "Output folder",
                description: outputFolderPath
            ) {
                HubLabeledButton(
                    icon: "folder.badge.gearshape",
                    label: "Choose",
                    style: .secondary,
                    help: "Pick where exports and recordings are saved",
                    isEnabled: settingsAvailable,
                    action: onChooseFolder
                )
            }
            SettingsRowDivider()
            SettingsRow("Reveal in Finder") {
                HubLabeledButton(
                    icon: "folder",
                    label: "Reveal",
                    style: .ghost,
                    help: "Show output folder in Finder",
                    action: onRevealFolder
                )
            }
        }
    }
}

/// "Recording" section of the General pane: max capture duration picker.
struct SettingsRecordingSection: View {
    @Binding var maxDurationMinutes: Int
    let durationChoices: [Int]
    let settingsAvailable: Bool

    var body: some View {
        SettingsSection(title: "Recording") {
            SettingsRow("Max duration") {
                Picker("Max duration", selection: $maxDurationMinutes) {
                    ForEach(durationChoices, id: \.self) { minutes in
                        Text(RecordingDurationOptions.label(for: minutes)).tag(minutes)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(!settingsAvailable)
            }
        }
    }
}

/// "Privacy & recording" section of the General pane: shortcut into the
/// Screen & System Audio Recording pane of System Settings.
struct SettingsPrivacySection: View {
    let onOpenSystemSettings: () -> Void

    var body: some View {
        SettingsSection(
            title: "Privacy & recording",
            footer: "Only the Recorder needs this"
        ) {
            SettingsRow(
                "Open System Settings",
                description: "Turn on Niko Music Hub under Screen & System Audio Recording"
            ) {
                HubLabeledButton(
                    icon: "lock.shield",
                    label: "Open",
                    style: .primary,
                    help: "Open Screen & System Audio Recording in System Settings",
                    action: onOpenSystemSettings
                )
            }
        }
    }
}

/// "Audio conversion" section of the General pane: read-only preset summary
/// with a jump into WAV Converter to change it.
struct SettingsAudioConversionSection: View {
    let preset: AudioPreset
    let onEditInConverter: () -> Void

    var body: some View {
        SettingsSection(
            title: "Audio conversion",
            footer: "Default for the converter and recorder; each batch can override it"
        ) {
            SettingsRow("Sample rate") {
                Text(AudioConverterViewModel.sampleRateLabel(for: preset.sampleRate))
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            }
            SettingsRowDivider()
            SettingsRow("Bit depth") {
                Text("\(preset.bitDepth)-bit")
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            }
            SettingsRowDivider()
            SettingsRow("Channels") {
                Text(channelModeLabel(preset.channelMode))
                    .font(HubDesignSystem.Typography.bodySmall())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            }
            SettingsRowDivider()
            SettingsRow("Edit in WAV Converter") {
                HubLabeledButton(
                    icon: "waveform",
                    label: "Edit",
                    style: .secondary,
                    help: "Opens WAV Converter to change the default preset",
                    action: onEditInConverter
                )
            }
        }
    }

    private func channelModeLabel(_ mode: AudioChannelMode) -> String {
        switch mode {
        case .preserveMonoStereo: return "Preserve mono / stereo"
        case .mono: return "Mono"
        case .stereo: return "Stereo"
        }
    }
}

/// Updates pane: hosts the shared Sparkle settings content inside one section.
struct SettingsUpdatesPane: View {
    let controller: AppUpdateController
    let footer: String

    var body: some View {
        SettingsSection(
            title: "Updates",
            footer: footer
        ) {
            AppUpdateSettingsContent(controller: controller)
                .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
