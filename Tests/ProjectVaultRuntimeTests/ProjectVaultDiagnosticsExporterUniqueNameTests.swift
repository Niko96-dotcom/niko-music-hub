import AppCore
import Foundation
import NikoMusicCore
@testable import ProjectVaultRuntime
import XCTest

/// NMH-055: Settings vault diagnostics export uses a dated default name (no silent
/// overwrite of a fixed name) while the archive-root write guard stays fail-closed.
/// Fixture-free: all destinations live under the temporary directory.
final class ProjectVaultDiagnosticsExporterUniqueNameTests: XCTestCase {
    func testWriteGuardStillRefusesArchiveRoot() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-055-guard-\(UUID().uuidString)", isDirectory: true)
        let archiveRoot = base.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        var settings = AppSettings()
        settings.musicRoots = [StoredMusicRoot(role: .archive, url: archiveRoot)]
        let health = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: false
        )
        let destination = archiveRoot
            .appendingPathComponent("project-vault-diagnostics-2026-09-15.txt")

        XCTAssertThrowsError(
            try ProjectVaultDiagnosticsExporter.export(
                settings: settings,
                health: health,
                to: destination,
                admittedBy: ToolOutputGuard(settings: settings)
            )
        ) { error in
            XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path),
            "A refused export must not leave a file behind."
        )
    }

    func testWriteGuardRefusesSymlinkedAndNestedPathsButNotASiblingPrefix() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-055-paths-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("root", isDirectory: true)
        let sibling = base.appendingPathComponent("root-other", isDirectory: true)
        let link = base.appendingPathComponent("link-to-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        defer { try? FileManager.default.removeItem(at: base) }
        var settings = AppSettings()
        settings.musicRoots = [StoredMusicRoot(role: .active, url: root)]
        let health = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: false
        )
        let refused = [
            root.appendingPathComponent("diag.txt"),
            link.appendingPathComponent("diag.txt"),
            root.appendingPathComponent("Song", isDirectory: true).appendingPathComponent("diag.txt"),
        ]

        for destination in refused {
            XCTAssertThrowsError(
                try ProjectVaultDiagnosticsExporter.export(
                    settings: settings, health: health, to: destination, admittedBy: ToolOutputGuard(settings: settings)
                ),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("diag.txt").path))

        let besideTheRoot = sibling.appendingPathComponent("diag.txt")
        try ProjectVaultDiagnosticsExporter.export(
            settings: settings, health: health, to: besideTheRoot, admittedBy: ToolOutputGuard(settings: settings)
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: besideTheRoot.path))
    }

    /// (a) plain path inside a root, (b) symlink leaf inside a root to an existing
    /// outside file, (c) dangling symlink leaf inside a root to a missing outside file,
    /// (d) outside path whose parent is a symlink into a root: all refused, nothing
    /// written, the root's tree unchanged. (e) a plain outside path is written.
    func testWriteGuardRefusesEverySpellingThatReachesARootEntry() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("nmh-055-links-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("Archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let existingOutside = outside.appendingPathComponent("existing.txt")
        try Data("untouched".utf8).write(to: existingOutside)
        let missingOutside = outside.appendingPathComponent("missing.txt")
        let linkToExisting = root.appendingPathComponent("existing-link.txt")
        try fm.createSymbolicLink(at: linkToExisting, withDestinationURL: existingOutside)
        let danglingLink = root.appendingPathComponent("diag.txt")
        try fm.createSymbolicLink(at: danglingLink, withDestinationURL: missingOutside)
        let folderIntoRoot = outside.appendingPathComponent("into-root", isDirectory: true)
        try fm.createSymbolicLink(at: folderIntoRoot, withDestinationURL: root)

        var settings = AppSettings()
        settings.musicRoots = [StoredMusicRoot(role: .archive, url: root)]
        let health = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: false
        )
        let treeBefore = try Self.tree(at: root)
        let refused = [
            root.appendingPathComponent("plain.txt"),          // (a)
            linkToExisting,                                     // (b)
            danglingLink,                                       // (c)
            folderIntoRoot.appendingPathComponent("new.txt"),   // (d)
        ]

        for destination in refused {
            XCTAssertThrowsError(
                try ProjectVaultDiagnosticsExporter.export(
                    settings: settings, health: health, to: destination, admittedBy: ToolOutputGuard(settings: settings)
                ),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot)
            }
        }
        XCTAssertEqual(try Self.tree(at: root), treeBefore, "A refused export must leave the root's tree unchanged.")
        XCTAssertEqual(try String(contentsOf: existingOutside, encoding: .utf8), "untouched")
        XCTAssertFalse(fm.fileExists(atPath: missingOutside.path))

        let legitimate = outside.appendingPathComponent("diag.txt")    // (e)
        try ProjectVaultDiagnosticsExporter.export(
            settings: settings, health: health, to: legitimate, admittedBy: ToolOutputGuard(settings: settings)
        )
        XCTAssertTrue(
            try String(contentsOf: legitimate, encoding: .utf8)
                .hasPrefix("Niko Music Hub — Project Vault diagnostics")
        )
        XCTAssertEqual(try Self.tree(at: root), treeBefore)
    }

    /// An archive folder renamed in Finder keeps its bookmark but not its stored path. The
    /// export is checked against the roots every tool output is checked against, so the
    /// renamed folder stays refused, and the check comes before anything is created: no
    /// folder and no file. The same destination is written once the guard has no such root.
    func testExportIntoARenamedRootIsRefusedBeforeAnythingIsCreated() throws {
        struct MovedBookmarks: SecurityScopedBookmarkResolving {
            let locations: [Data: URL]
            func resolveBookmark(_ data: Data) throws -> URL { throw SecurityScopedBookmarkError.staleBookmark }
            func currentLocation(ofBookmark data: Data) -> URL? { locations[data] }
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("nmh-diag-renamed-\(UUID().uuidString)", isDirectory: true)
        let renamed = base.appendingPathComponent("Archive 2026", isDirectory: true)
        try fm.createDirectory(at: renamed, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let bookmark = Data("archive".utf8)
        var settings = AppSettings()
        settings.musicRoots = [StoredMusicRoot(
            role: .archive,
            url: base.appendingPathComponent("Archive", isDirectory: true),
            securityScopedBookmark: bookmark
        )]
        let health = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: false
        )
        let outputGuard = ToolOutputGuard(settings: settings, bookmarks: MovedBookmarks(locations: [bookmark: renamed]))
        let newFolder = renamed.appendingPathComponent("Support", isDirectory: true)
        let destinations = [
            renamed.appendingPathComponent("diag.txt"),
            newFolder.appendingPathComponent("diag.txt"),
            base.appendingPathComponent("Archive", isDirectory: true).appendingPathComponent("diag.txt"),
        ]

        for destination in destinations {
            XCTAssertThrowsError(
                try ProjectVaultDiagnosticsExporter.export(
                    settings: settings, health: health, to: destination, admittedBy: outputGuard
                ),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot)
            }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: renamed.path), [], "no file and no new folder in the renamed root")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: base.path), ["Archive 2026"], "the stored path's folder was not created")

        // The refusal is the guard's: a guard without the bookmark's location admits the
        // same destination, and the export creates the missing folder itself.
        let withoutBookmarkLocation = ToolOutputGuard(settings: settings, bookmarks: MovedBookmarks(locations: [:]))
        try ProjectVaultDiagnosticsExporter.export(
            settings: settings, health: health, to: destinations[1], admittedBy: withoutBookmarkLocation
        )
        XCTAssertTrue(fm.fileExists(atPath: destinations[1].path))
    }

    /// The person sees a music root in Settings while the stored settings key is gone. A load
    /// of a missing key returns defaults without a root (it does not throw), so the guard from
    /// that load admits every folder. The export still refuses the roots of the settings it
    /// was handed, the ones on screen, before it creates anything.
    func testExportIntoADisplayedRootIsRefusedWhenTheStoredSettingsAreGone() throws {
        struct MovedBookmarks: SecurityScopedBookmarkResolving {
            let locations: [Data: URL]
            func resolveBookmark(_ data: Data) throws -> URL { throw SecurityScopedBookmarkError.staleBookmark }
            func currentLocation(ofBookmark data: Data) -> URL? { locations[data] }
        }
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("nmh-diag-displayed-\(UUID().uuidString)", isDirectory: true)
        let vault = base.appendingPathComponent("Vault", isDirectory: true)
        let renamed = base.appendingPathComponent("Songs 2026", isDirectory: true)
        let realScan = base.appendingPathComponent("Scan target", isDirectory: true)
        let scanLink = base.appendingPathComponent("Scan", isDirectory: true)
        let outsideLink = base.appendingPathComponent("Shortcut", isDirectory: true)
        for folder in [vault, renamed, realScan] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(at: scanLink, withDestinationURL: realScan)
        try fm.createSymbolicLink(at: outsideLink, withDestinationURL: vault)
        defer { try? fm.removeItem(at: base) }

        let bookmark = Data("songs".utf8)
        var displayed = AppSettings()
        displayed.musicRoots = [
            StoredMusicRoot(role: .archive, url: vault),
            // Renamed in Finder: the stored path is gone, the bookmark points at the new name.
            StoredMusicRoot(role: .active, url: base.appendingPathComponent("Songs", isDirectory: true), securityScopedBookmark: bookmark),
            // Configured through a symlink.
            StoredMusicRoot(role: .scanOnly, url: scanLink),
        ]
        let bookmarks = MovedBookmarks(locations: [bookmark: renamed])
        let health = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: false
        )

        let suite = "ProjectVaultDiagnosticsExporterUniqueNameTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        XCTAssertEqual(try store.loadSettings().musicRoots, [], "a missing key loads as defaults")
        let storedGuard = try ToolOutputDestination.load(from: store).outputGuard
        XCTAssertNoThrow(try storedGuard.validate(vault), "the guard from the missing key protects nothing")

        let before = try Self.tree(at: base)
        let refused = [
            vault.appendingPathComponent("diag.txt"),
            vault.appendingPathComponent("Generation", isDirectory: true).appendingPathComponent("diag.txt"),
            outsideLink.appendingPathComponent("Generation", isDirectory: true).appendingPathComponent("diag.txt"),
            renamed.appendingPathComponent("diag.txt"),
            base.appendingPathComponent("Songs", isDirectory: true).appendingPathComponent("diag.txt"),
            scanLink.appendingPathComponent("diag.txt"),
            realScan.appendingPathComponent("Support", isDirectory: true).appendingPathComponent("diag.txt"),
        ]
        for destination in refused {
            XCTAssertThrowsError(
                try ProjectVaultDiagnosticsExporter.export(
                    settings: displayed, health: health, to: destination, admittedBy: storedGuard, bookmarks: bookmarks
                ),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot, destination.path)
            }
        }
        XCTAssertEqual(try Self.tree(at: base), before, "a refused export creates no folder and no file")

        // Either list refuses on its own: a root only the stored settings know stays refused
        // when the settings on screen name none.
        let storedOnly = ToolOutputGuard(settings: displayed, bookmarks: bookmarks)
        for destination in refused {
            XCTAssertThrowsError(
                try ProjectVaultDiagnosticsExporter.export(
                    settings: AppSettings(), health: health, to: destination, admittedBy: storedOnly, bookmarks: bookmarks
                ),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot, destination.path)
            }
        }
        XCTAssertEqual(try Self.tree(at: base), before)

        // A folder beside the roots is admitted by both and written, with its new parent.
        let outside = base.appendingPathComponent("Exports", isDirectory: true).appendingPathComponent("diag.txt")
        try ProjectVaultDiagnosticsExporter.export(
            settings: displayed, health: health, to: outside, admittedBy: storedGuard, bookmarks: bookmarks
        )
        XCTAssertTrue(fm.fileExists(atPath: outside.path))
    }

    /// Every entry below `root` (links not followed) with its kind and, for a link,
    /// its destination, or, for a file, its contents.
    private static func tree(at root: URL) throws -> [String: String] {
        let fm = FileManager.default
        var entries: [String: String] = [:]
        for name in try fm.subpathsOfDirectory(atPath: root.path) {
            let path = root.appendingPathComponent(name).path
            let attributes = try fm.attributesOfItem(atPath: path)
            switch attributes[.type] as? FileAttributeType {
            case .typeSymbolicLink?:
                entries[name] = "link:" + (try fm.destinationOfSymbolicLink(atPath: path))
            case .typeDirectory?:
                entries[name] = "dir"
            default:
                entries[name] = "file:" + (try Data(contentsOf: URL(fileURLWithPath: path))).base64EncodedString()
            }
        }
        return entries
    }

    func testDefaultFilenameUsesDateNotFixedName() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(
            from: DateComponents(year: 2026, month: 9, day: 15, hour: 12)
        )!
        XCTAssertEqual(
            ProjectVaultDiagnosticsExportCopy.filename(
                for: date,
                calendar: calendar,
                timeZone: calendar.timeZone
            ),
            "project-vault-diagnostics-2026-09-15.txt"
        )
    }

    func testReplaceCopyNamesFileAndStatesNoUndo() {
        XCTAssertEqual(ProjectVaultDiagnosticsExportCopy.replaceTitle, "Replace this file?")
        let message = ProjectVaultDiagnosticsExportCopy.replaceMessage(
            filename: "project-vault-diagnostics-2026-09-15.txt"
        )
        XCTAssertEqual(
            message,
            "A file named “project-vault-diagnostics-2026-09-15.txt” already exists in this folder. Replacing it cannot be undone from Niko Music Hub."
        )
    }

    func testMusicRootRefusalCopyCoversEveryRootRole() {
        XCTAssertEqual(
            ProjectVaultDiagnosticsExportCopy.archiveRootRecoveryMessage,
            "Diagnostics export failed: the chosen location is inside one of your music folders (Active, Archive or library). Choose a folder outside your music folders and try again."
        )
    }
}
