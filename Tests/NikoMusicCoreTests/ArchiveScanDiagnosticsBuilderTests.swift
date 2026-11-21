import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class ArchiveScanDiagnosticsBuilderTests: XCTestCase {
    func testBuildAggregatesCountsWarningsAndSkipped() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let roots = [CubaseFixtures.archiveRoot]
        let result = try scanner.scan(roots: roots)
        let scannedAt = Date(timeIntervalSince1970: 1_700_000_000)

        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: roots,
            scannedAt: scannedAt
        )

        XCTAssertEqual(diagnostics.scannedAt, scannedAt)
        // The builder records each root standardized (`/private/tmp` collapses to `/tmp`),
        // so a checkout outside the home folder must expect the same spelling.
        XCTAssertEqual(diagnostics.rootPaths, [CubaseFixtures.archiveRoot.standardizedFileURL.path])
        XCTAssertEqual(diagnostics.songCount, 9)
        XCTAssertEqual(diagnostics.songsWithWarningsCount, 1)
        XCTAssertGreaterThanOrEqual(diagnostics.totalSongWarningCount, 1)
        XCTAssertTrue(diagnostics.globalWarnings.isEmpty)
        XCTAssertTrue(
            diagnostics.songWarningSummaries.contains { $0.displayTitle == "Broken Folder Example" }
        )
        XCTAssertTrue(
            diagnostics.skippedEntries.contains { $0.kind == .nonFolderAtRoot && $0.label == "LOOSE_FILE.txt" }
        )
        XCTAssertGreaterThanOrEqual(diagnostics.previewRankingPanel.tooShortNonMainPreviewCount, 1)
        XCTAssertNotNil(diagnostics.previewRankingPanel.scanHeaderCallout)
    }

    func testBuildIncludesInvalidRootWarning() {
        let missing = URL(fileURLWithPath: "/tmp/niko-music-hub-missing-root", isDirectory: true)
        let result = ScanResult(
            songs: [],
            globalWarnings: ["Root is not a directory: \(missing.path)"],
            skippedEntries: [
                SkippedScanEntry(
                    kind: .invalidRoot,
                    label: missing.path,
                    reason: "Root is not a directory"
                )
            ]
        )
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [missing],
            scannedAt: Date(timeIntervalSince1970: 1)
        )

        XCTAssertEqual(diagnostics.songCount, 0)
        XCTAssertEqual(diagnostics.globalWarnings.count, 1)
        XCTAssertEqual(diagnostics.skippedEntries.count, 1)
        XCTAssertEqual(diagnostics.skippedEntries.first?.kind, .invalidRoot)
        XCTAssertEqual(
            ArchiveDiagnosticsPanelContext.rootHealthBadge(for: diagnostics),
            "1 invalid root · 1 root warning"
        )
    }

    func testMergeIncrementalPreservesPriorGlobalWarningsAndMergesSkipped() {
        let prior = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/archive"],
            songCount: 2,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: ["prior warning"],
            songWarningSummaries: [],
            skippedEntries: [
                SkippedScanEntry(kind: .nonFolderAtRoot, label: "old.txt", reason: "not a folder")
            ]
        )
        let built = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 2),
            rootPaths: ["/archive"],
            songCount: 2,
            songsWithWarningsCount: 1,
            totalSongWarningCount: 1,
            globalWarnings: ["new warning"],
            songWarningSummaries: [],
            skippedEntries: [
                SkippedScanEntry(kind: .nonFolderAtRoot, label: "new.txt", reason: "not a folder")
            ]
        )

        let merged = ArchiveScanDiagnosticsBuilder.mergeIncremental(prior: prior, built: built)

        XCTAssertEqual(merged.globalWarnings, ["prior warning"])
        XCTAssertEqual(merged.skippedEntries.map(\.label), ["old.txt", "new.txt"])
        XCTAssertEqual(merged.songCount, 2)
    }

    func testMergeIncrementalDropsResolvedEntriesOfRescannedFoldersAndRoots() {
        let root = URL(fileURLWithPath: "/archive", isDirectory: true)
        let prior = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: [root.path],
            songCount: 1,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: ["Could not read root-level project files: /archive"],
            songWarningSummaries: [],
            skippedEntries: [
                SkippedScanEntry(kind: .unreadableChild, label: "Fixed Song", reason: "Could not scan folder: denied"),
                SkippedScanEntry(kind: .unreadableChild, label: "Still Broken", reason: "Could not scan folder: old"),
                SkippedScanEntry(kind: .unreadableChild, label: "Untouched", reason: "Could not scan folder: denied"),
                SkippedScanEntry(
                    kind: .unreadableChild,
                    label: "archive",
                    reason: "Could not read root-level project files: denied"
                )
            ]
        )
        let built = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 2),
            rootPaths: [root.path],
            songCount: 2,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: [],
            songWarningSummaries: [],
            skippedEntries: [
                SkippedScanEntry(kind: .unreadableChild, label: "Still Broken", reason: "Could not scan folder: new")
            ]
        )
        let rescanned = ArchiveSongFolderResolver.Resolution(
            songFolders: [root.appendingPathComponent("Fixed Song"), root.appendingPathComponent("Still Broken")],
            rootsForRootLevelScan: [root]
        )

        let merged = ArchiveScanDiagnosticsBuilder.mergeIncremental(prior: prior, built: built, rescanned: rescanned)

        XCTAssertEqual(merged.globalWarnings, [])
        XCTAssertEqual(merged.skippedEntries.map(\.label), ["Untouched", "Still Broken"])
        XCTAssertEqual(merged.skippedEntries.last?.reason, "Could not scan folder: new")
    }
}
