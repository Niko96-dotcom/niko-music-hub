import AppCore
import Foundation
import NikoMusicCore
import ProjectVaultRuntime
import XCTest

/// NMH-054: restore progress is determinate when totals exist.
final class ProjectVaultRestoreProgressTests: XCTestCase {
    func testFractionClamped() {
        let half = ProjectVaultRestoreProgress(
            phase: .copyingToActiveStaging, totalBytes: 100, fileCount: 2, copiedBytes: 50)
        XCTAssertEqual(half.fraction, 0.5)

        let over = ProjectVaultRestoreProgress(
            phase: .verifyingActiveStaging, totalBytes: 100, fileCount: 2, copiedBytes: 250)
        XCTAssertEqual(over.fraction, 1)

        let zeroTotal = ProjectVaultRestoreProgress(
            phase: .materializingArchive, totalBytes: 0, fileCount: 0, copiedBytes: 0)
        XCTAssertNil(zeroTotal.fraction)

        let unknownTotals = ProjectVaultRestoreProgress(phase: .materializingArchive)
        XCTAssertNil(unknownTotals.totalBytes)
        XCTAssertNil(unknownTotals.fraction)
    }

    /// Totals come from the manifest; the stage has its own title; without totals there is no scope line.
    func testManifestTotalsStayHonest() {
        let entry = VaultManifest.Entry(
            relativePath: "Fixture.cpr", type: .regularFile,
            byteCount: 100, modifiedAt: Date(), sha256: nil)
        let progress = ProjectVaultRestoreProgress(
            phase: .copyingToActiveStaging,
            manifest: VaultManifest(entries: [entry]),
            copiedBytes: 50)
        XCTAssertEqual(progress.totalBytes, 100)
        XCTAssertEqual(progress.fileCount, 1)
        XCTAssertEqual(progress.fraction, 0.5)
        XCTAssertTrue(progress.scopeDescription?.hasSuffix("total") == true)

        let verifying = ProjectVaultRestoreProgress(phase: .verifyingActiveStaging, manifest: VaultManifest(entries: [
            VaultManifest.Entry(relativePath: "Fixture.cpr", type: .regularFile, byteCount: 1024, modifiedAt: Date(), sha256: nil)
        ]))
        XCTAssertEqual(verifying.title, "Verifying restored files")
        XCTAssertEqual(verifying.fileCount, 1)
        XCTAssertEqual(verifying.totalBytes, 1024)
        XCTAssertTrue(verifying.scopeDescription?.hasSuffix("total") == true)
        XCTAssertNil(ProjectVaultRestoreProgress(phase: .materializingArchive).scopeDescription)
    }

    func testChecklistCoversEveryPhaseExceptSuperseded() {
        let phases = ProjectVaultRestoreProgress.checklistPhases
        XCTAssertFalse(phases.contains(.superseded))
        XCTAssertEqual(phases.count, VaultRestorePhase.allCases.count - 1)
    }

    func testVaultTransferStatusCarriesFraction() {
        let progress = ProjectVaultRestoreProgress(
            phase: .copyingToActiveStaging, totalBytes: 100, fileCount: 1, copiedBytes: 42)
        let status = ShellJobStatusCopy.vaultTransferStatus(songName: "Fixture", progress: progress)
        XCTAssertEqual(status.percent, 0.42)
        XCTAssertTrue(status.displayLine.contains("42%"))
    }
}

/// The restore sheet's version list and destination checks.
final class ProjectVaultRestoreOptionsTests: XCTestCase {
    func testVersionChoicesExcludeFilesTheOpenerDoesNotOffer() {
        let paths = ["Main.cpr", "Versions/Older.als", "Live/Backup/Auto.als", "Ableton Project Info/Cache.als", "Main.bak.cpr", ".hidden.cpr", "Audio/take.wav"]
        let manifest = VaultManifest(entries: paths.map {
            VaultManifest.Entry(relativePath: $0, type: .regularFile, byteCount: 0,
                modifiedAt: .distantPast, sha256: nil)
        })
        let options = ProjectVaultRestoreOptions(manifest: manifest,
            activeRoot: URL(fileURLWithPath: "/tmp/Active"), destinationRelativePath: "Restored")
        XCTAssertEqual(options.versions.map(\.relativePath), ["Main.cpr", "Versions/Older.als"])
        XCTAssertNotNil(options.destinationIssue(for: "../Outside"))
        XCTAssertNotNil(options.destinationIssue(for: "/Outside"))
        XCTAssertNotNil(options.destinationIssue(for: ".niko-staging/Project"))
    }

    func testSuggestedUniqueNameWhenOccupied() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Hook"),
            withIntermediateDirectories: true)
        let manifest = VaultManifest(entries: [])
        let options = ProjectVaultRestoreOptions(manifest: manifest, activeRoot: root,
            destinationRelativePath: "Hook")
        XCTAssertNotNil(options.destinationIssue(for: "Hook"))
        XCTAssertEqual(options.suggestedUniqueRelativePath(for: "Hook"), "Hook 2")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Hook 2"),
            withIntermediateDirectories: true)
        XCTAssertEqual(options.suggestedUniqueRelativePath(for: "Hook"), "Hook 3")
    }

    func testChosenExistingFolderBecomesParentOfRestoreDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Clients/Anna"),
            withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let options = ProjectVaultRestoreOptions(manifest: VaultManifest(entries: []), activeRoot: root,
            destinationRelativePath: "Restored/Hook")
        let inside = options.destinationRelativePath(insideChosenFolder: "Clients/Anna")
        XCTAssertEqual(inside, "Clients/Anna/Hook")
        XCTAssertNil(options.destinationIssue(for: inside))
        XCTAssertEqual(options.destinationRelativePath(insideChosenFolder: ""), "Hook")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Clients/Anna/Hook"),
            withIntermediateDirectories: true)
        XCTAssertTrue(options.isOccupied("Clients/Anna/Hook"))
        XCTAssertEqual(options.destinationRelativePath(insideChosenFolder: "Clients/Anna"), "Clients/Anna/Hook 2")
    }
}
