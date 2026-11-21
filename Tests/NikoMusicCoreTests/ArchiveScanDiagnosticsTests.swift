import XCTest
@testable import NikoMusicCore

final class ArchiveScanDiagnosticsTests: XCTestCase {
    func testCompactSummaryLineIsShortForSidebar() {
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: 15,
            songsWithWarningsCount: 2,
            totalSongWarningCount: 2,
            globalWarnings: [],
            songWarningSummaries: [
                SongWarningSummary(displayTitle: "Alpha Song", warnings: ["warn"]),
            ],
            skippedEntries: []
        )

        XCTAssertEqual(diagnostics.compactSummaryLine, "15 songs · 2 with warnings")
    }

    func testSummaryLinesSayOneSong() {
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: 1,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: [],
            songWarningSummaries: [],
            skippedEntries: []
        )

        XCTAssertEqual(diagnostics.compactSummaryLine, "1 song · no warnings")
        XCTAssertEqual(diagnostics.summaryLine, "Scanned 1 song · no warnings · nothing skipped at roots")
    }

    func testSummaryLineDescribesCleanScan() {
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: 6,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: [],
            songWarningSummaries: [],
            skippedEntries: []
        )

        XCTAssertEqual(
            diagnostics.summaryLine,
            "Scanned 6 songs · no warnings · nothing skipped at roots"
        )
    }

    func testSummaryLineIncludesSongWarningTitlesWhenPresent() {
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: 3,
            songsWithWarningsCount: 2,
            totalSongWarningCount: 3,
            globalWarnings: [],
            songWarningSummaries: [
                SongWarningSummary(displayTitle: "Zebra Song", warnings: ["warn z"]),
                SongWarningSummary(displayTitle: "Alpha Song", warnings: ["warn a", "warn a2"]),
            ],
            skippedEntries: []
        )

        XCTAssertEqual(
            diagnostics.summaryLine,
            "Scanned 3 songs · 2 songs with 3 warnings — Alpha Song, Zebra Song · nothing skipped at roots"
        )
    }

    func testSummaryLineTruncatesManySongWarningTitles() {
        let summaries = (1...8).map { index in
            SongWarningSummary(displayTitle: "Song \(index)", warnings: ["warn \(index)"])
        }
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1),
            rootPaths: ["/tmp/fixture"],
            songCount: 8,
            songsWithWarningsCount: 8,
            totalSongWarningCount: 8,
            globalWarnings: [],
            songWarningSummaries: summaries,
            skippedEntries: []
        )

        XCTAssertEqual(
            diagnostics.summaryLine,
            "Scanned 8 songs · 8 songs with 8 warnings — Song 1, Song 2, Song 3, Song 4, Song 5 and 3 more · nothing skipped at roots"
        )
    }
}
