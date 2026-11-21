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
                to: destination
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
                try ProjectVaultDiagnosticsExporter.export(settings: settings, health: health, to: destination),
                destination.path
            ) { error in
                XCTAssertEqual(error as? ProjectVaultDiagnosticsExportError, .destinationInsideMusicRoot)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("diag.txt").path))

        let besideTheRoot = sibling.appendingPathComponent("diag.txt")
        try ProjectVaultDiagnosticsExporter.export(settings: settings, health: health, to: besideTheRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: besideTheRoot.path))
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
