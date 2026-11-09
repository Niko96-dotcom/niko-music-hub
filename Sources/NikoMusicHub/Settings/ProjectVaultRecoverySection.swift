import AppCore
import AppKit
import ProjectVaultRuntime
import SwiftUI

/// Recovery-copy section for the Project Vault settings pane.
///
/// Always mounted, even when Project Vault is disabled: exporting and opening
/// a recovery copy must stay reachable exactly when the library is in doubt.
/// Export needs the live catalog (unavailable while the Export button is
/// disabled); opening a copy works through the standalone service entry point
/// even with a damaged current database. Launching the recovered library as a
/// separate app instance lives here in the app target so Core/AppCore stay
/// free of AppKit UI. User copy never exposes hashes or other internals.
struct ProjectVaultRecoverySection: View {
    let context: ToolContext
    /// Nil when the current catalog is unavailable: export is disabled, opening a copy still works.
    let recoveryService: ProjectVaultRecoveryService?

    @State private var message: String?
    @State private var isWorking = false

    var body: some View {
        SettingsSection(
            title: "Recovery copy",
            footer: "A recovery copy holds library metadata only, never Vault project files. "
                + "The copy opens as a separate library; the current library is never changed."
        ) {
            SettingsRow(
                "Export recovery metadata",
                description: "Saves library metadata for recovery. Vault project files need their own backup."
            ) {
                HubLabeledButton(
                    icon: "square.and.arrow.up",
                    label: isWorking ? "Working…" : "Export…",
                    style: .secondary,
                    help: "Save a recovery copy of the library metadata",
                    isEnabled: !isWorking && recoveryService != nil
                ) { exportRecovery() }
            }
            SettingsRowDivider()
            SettingsRow(
                "Open recovered library",
                description: "Opens a validated copy as a separate library with automation paused."
            ) {
                HubLabeledButton(
                    icon: "folder",
                    label: isWorking ? "Working…" : "Open…",
                    style: .secondary,
                    help: "Choose a recovery copy and open it as a separate library",
                    isEnabled: !isWorking
                ) { importRecovery() }
            }
            if let message {
                SettingsRowDivider()
                Text(message)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, HubDesignSystem.Spacing.cardPadding)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Shows Working… and keeps quit asking (ADR-019) while a recovery copy is exported or opened.
    /// The copy and its checks cannot stop part-way, so the entry has no cancel: a confirmed quit
    /// waits for it, up to the termination deadline. It ends where Working… ends, also when the
    /// Settings window closed meanwhile.
    private func setWork(_ status: ShellJobStatus?) {
        isWorking = status != nil
        context.jobStatusCenter.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: status)
    }

    // MARK: - Export

    private func exportRecovery() {
        guard let service = recoveryService else {
            message = "The current catalog is unavailable, so a new export cannot be made."
            return
        }
        let panel = NSSavePanel()
        panel.prompt = "Export"
        panel.message = "Saves library metadata only. Back up the Vault folders separately."
        panel.nameFieldStringValue = Self.defaultBundleName()
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        setWork(ShellJobStatusCopy.exportingRecoveryCopy)
        message = nil
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try service.exportRecoveryBundle(to: destination)
                }.value
                await MainActor.run {
                    message = "Exported the recovery copy. Back up the Vault folders separately."
                    context.fileActions.revealInFinder(destination)
                    setWork(nil)
                }
            } catch {
                await MainActor.run {
                    message = friendlyRecoveryError(error)
                    setWork(nil)
                }
            }
        }
    }

    // MARK: - Import

    private func importRecovery() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose the exported recovery folder. It opens as a separate library."
        guard panel.runModal() == .OK, let bundleURL = panel.url else { return }
        setWork(ShellJobStatusCopy.openingRecoveryCopy)
        message = nil
        Task {
            do {
                let recovered = try await Task.detached(priority: .userInitiated) {
                    try ProjectVaultRecoveryService.importRecoveredLibrary(from: bundleURL)
                }.value
                await MainActor.run {
                    launchRecoveredLibrary(recovered)
                }
            } catch {
                await MainActor.run {
                    message = friendlyRecoveryError(error)
                    // The bundle originals are preserved; reveal them for safekeeping.
                    context.fileActions.revealInFinder(bundleURL)
                    setWork(nil)
                }
            }
        }
    }

    /// Launches the same app bundle as a NEW instance pointed at the recovered
    /// suite. The runtime already routes settings and support files into
    /// `Isolated/<suite>` for signed releases. Only runs after an explicit
    /// click and a successful import; never touches the current library.
    private func launchRecoveredLibrary(_ recovered: ProjectVaultRecoveredLibrary) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.environment[MusicHubRuntimeEnvironment.settingsSuiteKey] =
            recovered.settingsSuiteName
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(
            at: Bundle.main.bundleURL,
            configuration: configuration
        ) { _, error in
            Task {
                await MainActor.run {
                    if error != nil {
                        message =
                            "The recovered copy is ready but could not open separately. "
                            + "It was left untouched."
                        context.fileActions.revealInFinder(recovered.supportDirectoryURL)
                    } else {
                        message =
                            "Opened the recovered library as a separate copy with automation paused."
                    }
                    setWork(nil)
                }
            }
        }
    }

    // MARK: - Copy

    /// User-facing failure copy. Backend errors can carry checksums and paths;
    /// those internals are never surfaced.
    private func friendlyRecoveryError(_ error: Error) -> String {
        if let bundle = error as? ProjectVaultRecoveryBundle.BundleError {
            switch bundle {
            case .bundleNotFound:
                return "That folder is not a recovery copy. Choose the exported recovery folder."
            case .manifestInvalid, .settingsSchemaInvalid, .unsupportedVersion:
                return "That recovery copy cannot be read by this version. It was left untouched."
            case .checksumMismatch, .databaseIntegrityFailed:
                return "That recovery copy did not verify, so nothing was changed. Keep the original files."
            case .bundleOccupied, .recoveryDestinationOccupied:
                return "That location is already in use. Nothing was replaced."
            case .databaseBackupFailed, .ioFailed:
                return "The recovery action could not finish. Nothing was replaced."
            }
        }
        if let service = error as? ProjectVaultRecoveryServiceError {
            switch service {
            case .databaseUnavailable:
                return "The current catalog is unavailable, so a new export cannot be made."
            case .vaultBusy:
                return "Project Vault is busy with another operation. Try again when it’s done. Nothing was changed."
            case .settingsUnreadable:
                return "The current settings could not be read, so a new export cannot be made. Nothing was changed."
            case .destinationInsideMusicRoot:
                return "The chosen location is inside one of your music folders (Active, Archive or library). "
                    + "Choose a folder outside your music folders. Nothing was changed."
            case .recoveredSuiteUnavailable:
                return "A separate recovered library could not be prepared. Nothing was changed."
            case .recoveryDestinationOccupied:
                return "That location is already in use. Nothing was replaced."
            case .ioFailed:
                return "The recovery action could not finish. Nothing was replaced."
            }
        }
        return "The recovery action could not finish. Nothing was replaced."
    }

    private static func defaultBundleName() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "NikoMusicHub-Recovery-\(formatter.string(from: Date()))"
    }
}
