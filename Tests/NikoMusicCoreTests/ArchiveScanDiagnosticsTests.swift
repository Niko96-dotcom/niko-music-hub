import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// `ArchiveScanDiagnostics` summary lines and `ArchiveScanDiagnosticsBuilder` building and merging.
final class ArchiveScanDiagnosticsTests: XCTestCase {
    // MARK: - Summary lines

    private func diagnostics(
        songs: Int, withWarnings: Int, warnings: Int, summaries: [SongWarningSummary] = []
    ) -> ArchiveScanDiagnostics {
        ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: songs,
            songsWithWarningsCount: withWarnings,
            totalSongWarningCount: warnings,
            globalWarnings: [],
            songWarningSummaries: summaries,
            skippedEntries: []
        )
    }

    func testSummaryLines() {
        let cases: [(name: String, diagnostics: ArchiveScanDiagnostics, compact: String?, summary: String?)] = [
            ("the compact line is short for the sidebar",
             diagnostics(songs: 15, withWarnings: 2, warnings: 2, summaries: [SongWarningSummary(displayTitle: "Alpha Song", warnings: ["warn"])]),
             "15 songs · 2 with warnings", nil),
            ("both lines say one song",
             diagnostics(songs: 1, withWarnings: 0, warnings: 0),
             "1 song · no warnings", "Scanned 1 song · no warnings · nothing skipped at roots"),
            ("a clean scan",
             diagnostics(songs: 6, withWarnings: 0, warnings: 0),
             nil, "Scanned 6 songs · no warnings · nothing skipped at roots"),
            ("song warning titles are listed in order",
             diagnostics(songs: 3, withWarnings: 2, warnings: 3, summaries: [
                SongWarningSummary(displayTitle: "Zebra Song", warnings: ["warn z"]),
                SongWarningSummary(displayTitle: "Alpha Song", warnings: ["warn a", "warn a2"]),
             ]),
             nil, "Scanned 3 songs · 2 songs with 3 warnings — Alpha Song, Zebra Song · nothing skipped at roots"),
            ("many song warning titles are truncated",
             diagnostics(songs: 8, withWarnings: 8, warnings: 8, summaries: (1...8).map { index in
                SongWarningSummary(displayTitle: "Song \(index)", warnings: ["warn \(index)"])
             }),
             nil,
             "Scanned 8 songs · 8 songs with 8 warnings — Song 1, Song 2, Song 3, Song 4, Song 5 and 3 more · nothing skipped at roots"),
        ]
        for (name, diagnostics, compact, summary) in cases {
            if let compact { XCTAssertEqual(diagnostics.compactSummaryLine, compact, name) }
            if let summary { XCTAssertEqual(diagnostics.summaryLine, summary, name) }
        }
    }

    func testSummaryTruncationFixtureProducesTruncatedSummaryLine() throws {
        try CubaseFixtures.ensureGenerated()
        let result = try MusicArchiveScanner().scan(roots: [CubaseFixtures.summaryTruncationRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(result: result, roots: [CubaseFixtures.summaryTruncationRoot])

        XCTAssertEqual(diagnostics.songCount, 8)
        XCTAssertEqual(diagnostics.songsWithWarningsCount, 8)
        XCTAssertTrue(diagnostics.summaryLine.contains("and 3 more"))
        XCTAssertTrue(diagnostics.summaryLine.contains("Summary Warning 01"))
        XCTAssertFalse(diagnostics.summaryLine.contains("Summary Warning 08"))
    }

    // MARK: - Builder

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
