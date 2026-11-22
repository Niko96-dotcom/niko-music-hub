import AppCore
import Foundation
import NikoMusicCore

public enum ProjectVaultDiagnosticsExportError: Error, Equatable, Sendable {
    case destinationInsideMusicRoot
}

public enum ProjectVaultDiagnosticsExporter {
    public static func formattedText(settings: AppSettings, health: ProjectVaultHealth) -> String {
        let iso = ISO8601DateFormatter()
        let vault = settings.vault
        let active = settings.musicRoots.first { $0.id == vault.activeRootID && $0.role == .active }
        let archive = settings.musicRoots.first { $0.id == vault.archiveRootID && $0.role == .archive }
        return [
            "Niko Music Hub — Project Vault diagnostics",
            "enabled=\(vault.isEnabled)",
            "rollout_stage=\(vault.rolloutStage.rawValue)",
            "space_intent=\(vault.spaceIntent.rawValue)",
            "emergency_stop=\(vault.automationEmergencyStop)",
            "active_root_configured=\(active != nil)",
            "archive_root_configured=\(archive != nil)",
            "provider_status=\(health.providerStatus.rawValue)",
            "independent_backup_confirmed=\(vault.independentBackupConfirmed)",
            "last_successful_verification=\(vault.lastSuccessfulVerificationAt.map(iso.string(from:)) ?? "never")",
            "transfer_free_space_reserve_gib=\(vault.transferFreeSpaceReserveGiB)",
            "keep_previous_generation_days=\(vault.keepPreviousGenerationDays)",
            "keep_local_projects=\(vault.keepLocalPins.storedKeyCount)",
            "note=No absolute music paths or bookmark data are included."
        ].joined(separator: "\n") + "\n"
    }

    /// Refuses a destination equal to or inside any music root, then creates its
    /// folder and writes. Two root lists must both admit the destination:
    /// - `outputGuard`, the caller's guard from settings loaded with `try`: the roots
    ///   every tool output is checked against.
    /// - the roots of `settings`, the value the Settings window shows and this report
    ///   describes. A load of settings that were never saved, or whose key is gone,
    ///   returns defaults, and their guard protects nothing; the folders the person
    ///   still sees as music roots stay refused.
    /// Each list holds each root's stored path and where its bookmark points now (a
    /// root renamed in Finder). Each refuses by the destination's own spelling (a
    /// symlink leaf inside a root is refused even when it points outside) and by its
    /// resolved path (an outside path that leads into a root through a symlink, also
    /// with a missing tail). The checks come first: a refused export creates no folder
    /// and no file.
    public static func export(
        settings: AppSettings,
        health: ProjectVaultHealth,
        to destination: URL,
        admittedBy outputGuard: ToolOutputGuard,
        bookmarks: any SecurityScopedBookmarkResolving = FoundationSecurityScopedBookmarks()
    ) throws {
        let folder = destination.deletingLastPathComponent()
        var displayedRoots = settings.musicRoots.map(\.fallbackURL)
        for root in settings.musicRoots {
            if let bookmark = root.securityScopedBookmark,
               let current = bookmarks.currentLocation(ofBookmark: bookmark) {
                displayedRoots.append(current)
            }
        }
        let displayedPolicy = ReadOnlyArchivePolicy()
        do {
            try outputGuard.validate(destination)
            try outputGuard.validate(folder)
            try displayedPolicy.enforceNoWrite(at: destination, archiveRoots: displayedRoots)
            try displayedPolicy.enforceNoWrite(at: folder, archiveRoots: displayedRoots)
        } catch {
            throw ProjectVaultDiagnosticsExportError.destinationInsideMusicRoot
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try formattedText(settings: settings, health: health).write(to: destination, atomically: true, encoding: .utf8)
    }
}

/// NMH-055: user-facing copy and dated filenames for Project Vault diagnostics export.
/// The export body stays path-free; only the presentation (Save panel, dated name,
/// replace confirmation) changed.
public enum ProjectVaultDiagnosticsExportCopy: Sendable {
    /// Dated default filename, e.g. `project-vault-diagnostics-2026-09-15.txt`.
    /// Gregorian calendar; the time zone defaults to the person's local zone so the
    /// panel suggestion matches the date they see. Tests pass an explicit calendar
    /// and time zone for determinism.
    public static func filename(
        for date: Date,
        calendar: Calendar,
        timeZone: TimeZone
    ) -> String {
        var calendar = calendar
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        return String(format: "project-vault-diagnostics-%04d-%02d-%02d.txt", year, month, day)
    }

    /// Convenience for production call sites (local calendar and time zone).
    public static func filename(for date: Date = Date()) -> String {
        filename(for: date, calendar: Calendar(identifier: .gregorian), timeZone: .current)
    }

    public static let savePrompt = "Export"

    public static let saveMessage = "Choose where to save Project Vault diagnostics."

    public static let replaceTitle = "Replace this file?"

    public static func replaceMessage(filename: String) -> String {
        "A file named “\(filename)” already exists in this folder. Replacing it cannot be undone from Niko Music Hub."
    }

    public static let archiveRootRecoveryMessage =
        "Diagnostics export failed: the chosen location is inside one of your music folders (Active, Archive or library). Choose a folder outside your music folders and try again."
}
