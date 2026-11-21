import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class ArchiveDiagnosticsExporterTests: XCTestCase {
    func testExportWritesRedactedTextOutsideArchiveRoots() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        // Synthetic home: the checkout's package root. The fixture archive sits below it wherever
        // the checkout lives (inside the user's home or not), so nothing here depends on the
        // real home directory. Standardized like the roots the diagnostics record.
        let home = archiveRoot.deletingLastPathComponent().deletingLastPathComponent()
            .standardizedFileURL.path
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        XCTAssertEqual(diagnostics.rootPaths, [archiveRoot.standardizedFileURL.path])
        XCTAssertTrue(diagnostics.rootPaths.first?.hasPrefix(home + "/") == true)

        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("niko-diagnostics-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDir) }

        let destination = exportDir.appendingPathComponent("scan-diagnostics.txt")
        try ArchiveDiagnosticsExporter.exportText(
            diagnostics: diagnostics,
            to: destination,
            archiveRoots: [archiveRoot],
            homeDirectory: home
        )

        let text = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(text.contains("songs=9"))
        XCTAssertTrue(text.contains("songs_with_warnings=1"))
        XCTAssertTrue(text.contains("song=Broken Folder Example\n  warning=No project files (.cpr or .als) found\n"))
        XCTAssertTrue(text.contains("skipped_entries=2"))
        XCTAssertTrue(text.contains("summary_line=roots: "))
        XCTAssertTrue(text.contains("CubaseArchive"))
        XCTAssertTrue(
            text.contains(
                "· Scanned 9 songs · 1 song with 1 warning — Broken Folder Example · 2 skipped at roots"
            )
        )
        // The exact synthetic-home path is redacted; the fixture root is written home-relative.
        XCTAssertFalse(text.contains(home))
        XCTAssertTrue(text.contains("root=~/Fixtures/CubaseArchive\n"))

        // A sibling that merely shares the home prefix is not below the home and stays as-is.
        let sibling = home + "-sibling/Music/Cubase"
        let inside = home + "/Music/Cubase"
        let withPaths = ArchiveScanDiagnostics(
            scannedAt: diagnostics.scannedAt,
            rootPaths: [inside, sibling],
            songCount: 0,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: ["Root is not a directory: \(sibling)", "Root is not a directory: \(inside)"],
            songWarningSummaries: [],
            skippedEntries: []
        )
        let pathsText = ArchiveDiagnosticsExporter.formattedText(diagnostics: withPaths, homeDirectory: home)
        XCTAssertTrue(pathsText.contains("root=~/Music/Cubase\n"))
        XCTAssertTrue(pathsText.contains("root=\(sibling)\n"))
        XCTAssertTrue(pathsText.contains("global_warning=Root is not a directory: ~/Music/Cubase\n"))
        XCTAssertTrue(pathsText.contains("global_warning=Root is not a directory: \(sibling)\n"))
        XCTAssertFalse(pathsText.contains(inside))
    }

    func testMultiLineSidecarNotesStayOnOneExportLine() {
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            rootPaths: [],
            songCount: 0,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: [],
            songWarningSummaries: [],
            skippedEntries: []
        )
        let notes = "first line\nsecond line\r\nthird line"
        let context = ArchiveDiagnosticsSelectedSongContext(
            displayTitle: "Neon Hook",
            mainPreviewSummary: nil,
            rankedPreviewLines: [],
            cprSummary: "none",
            warningLines: [],
            sidecarNotesLine: notes
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: nil,
            selectedSongContext: context
        )

        XCTAssertTrue(text.contains("selected_song_notes=first line\\nsecond line\\nthird line\n"))
        XCTAssertFalse(text.contains("\nsecond line"))
        XCTAssertTrue(ArchiveDiagnosticsSelectedSongPanelContext.notesLineMatchesExport(in: text, notes: notes))
    }

    func testFormattedTextIncludesScanHealthBadgeForFixtureScan() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test"
        )

        XCTAssertEqual(
            ArchiveDiagnosticsPanelContext.rootHealthBadge(for: diagnostics),
            "1 song warning · 2 skipped at roots"
        )
        XCTAssertTrue(text.contains("root_health_badge=1 song warning · 2 skipped at roots"))
    }

    func testFormattedTextIncludesRootHealthBadgeForInvalidRootScan() {
        let missing = URL(fileURLWithPath: "/tmp/niko-music-hub-missing-root", isDirectory: true)
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: ScanResult(
                songs: [],
                globalWarnings: ["Root is not a directory: \(missing.path)"],
                skippedEntries: [
                    SkippedScanEntry(
                        kind: .invalidRoot,
                        label: missing.path,
                        reason: "Root is not a directory"
                    ),
                ]
            ),
            roots: [missing],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test"
        )

        XCTAssertTrue(text.contains("root_health_badge=1 invalid root · 1 root warning"))
    }

    func testFormattedTextIncludesSummaryLineForSupportPaste() {
        let home = "/Users/tester"
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            rootPaths: ["\(home)/Music/Cubase"],
            songCount: 3,
            songsWithWarningsCount: 0,
            totalSongWarningCount: 0,
            globalWarnings: [],
            songWarningSummaries: [],
            skippedEntries: []
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: home
        )

        XCTAssertTrue(
            text.contains(
                "summary_line=roots: ~/Music/Cubase · Scanned 3 songs · no warnings · nothing skipped at roots"
            )
        )
    }

    func testFormattedTextIncludesActiveSearchContext() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let searchContext = ArchiveDiagnosticsSearchContext(
            query: "neon hk",
            matches: [
                ArchiveDiagnosticsSearchMatch(
                    displayTitle: "Neon Hook",
                    summary: "neon → title; hk → fuzzy title"
                ),
            ]
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test",
            searchContext: searchContext
        )

        XCTAssertTrue(text.contains("search_query=neon hk"))
        XCTAssertTrue(text.contains("search_matches=1"))
        XCTAssertTrue(text.contains("search_match title=Neon Hook"))
        XCTAssertTrue(text.contains("summary=neon → title; hk → fuzzy title"))
    }

    func testFormattedTextIncludesPreviewRankingPanelContext() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let lab = try XCTUnwrap(result.songs.first { $0.originalFolderName == "Preview Ranking Lab" })
        let selectedContext = ArchiveDiagnosticsSelectedSongContext.from(song: lab)

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test",
            selectedSongContext: selectedContext
        )

        XCTAssertTrue(text.contains("preview_ranking_tiebreak_legend="))
        XCTAssertTrue(text.contains("delivery family"))
        XCTAssertTrue(text.contains("too_short_non_main="))
        XCTAssertTrue(text.contains("songs_with_too_short="))
        XCTAssertTrue(
            text.contains(
                "too_short_song=Lab Song count=1 clips=Lab Song short clip.wav"
            )
        )
        XCTAssertTrue(text.contains("preview_ranking_scan_callout="))
        XCTAssertTrue(text.contains("too short preview"))
        XCTAssertTrue(text.contains("preview_ranking_selected_header="))
        XCTAssertTrue(text.contains("Main preview:"))
        XCTAssertTrue(text.contains("skipped too short:"))
    }

    func testFormattedTextIncludesEqualScoreVersionTiebreakExport() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let lab = try XCTUnwrap(result.songs.first { $0.originalFolderName == "Equal Score Version Tiebreak" })
        let selectedContext = ArchiveDiagnosticsSelectedSongContext.from(song: lab)

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: ArchiveScanDiagnosticsBuilder.build(
                result: result,
                roots: [archiveRoot],
                scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            homeDirectory: "/Users/test",
            selectedSongContext: selectedContext
        )

        XCTAssertTrue(text.contains("selected_song_title=Tie Song"))
        XCTAssertTrue(text.contains("preview_rank_tiebreak=Equal score — version v3 beat v2"))
        XCTAssertTrue(text.contains("Tie Song v3 mix.wav"))
    }

    func testFormattedTextIncludesEqualScoreExtensionTiebreakExport() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let lab = try XCTUnwrap(result.songs.first { $0.originalFolderName == "Equal Score Extension Tiebreak" })
        let selectedContext = ArchiveDiagnosticsSelectedSongContext.from(song: lab)

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: ArchiveScanDiagnosticsBuilder.build(
                result: result,
                roots: [archiveRoot],
                scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            homeDirectory: "/Users/test",
            selectedSongContext: selectedContext
        )

        XCTAssertTrue(text.contains("selected_song_title=Tie Song"))
        XCTAssertTrue(text.contains("preview_rank_tiebreak=Equal score — preferred flac over mp3"))
        XCTAssertTrue(text.contains("Tie Song mix.flac"))
    }

    func testFormattedTextIncludesEqualScoreTiebreakExportForTiebreakLab() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let lab = try XCTUnwrap(result.songs.first { $0.originalFolderName == "Equal Score Duration Tiebreak" })
        let selectedContext = ArchiveDiagnosticsSelectedSongContext.from(song: lab)

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: ArchiveScanDiagnosticsBuilder.build(
                result: result,
                roots: [archiveRoot],
                scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
            ),
            homeDirectory: "/Users/test",
            selectedSongContext: selectedContext
        )

        XCTAssertTrue(text.contains("selected_song_title=Equal Score Duration Tiebreak"))
        XCTAssertTrue(text.contains("preview_rank_tiebreak=Equal score — longer preview"))
        XCTAssertTrue(text.contains("Tie Song mix long.wav"))
    }

    func testFormattedTextIncludesSelectedSongPreviewRanking() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let lab = try XCTUnwrap(result.songs.first { $0.originalFolderName == "Preview Ranking Lab" })
        let selectedContext = ArchiveDiagnosticsSelectedSongContext.from(song: lab)

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test",
            selectedSongContext: selectedContext
        )

        XCTAssertTrue(text.contains("selected_song_title=Lab Song"))
        XCTAssertTrue(text.contains("main_preview_summary="))
        XCTAssertTrue(text.contains("v3"))
        XCTAssertTrue(text.contains("preview_rank_line="))
        XCTAssertTrue(text.contains("selected_song_cpr=1 version"))
        XCTAssertTrue(text.contains("Preview Ranking Lab.cpr"))
    }

    func testFormattedTextIncludesSelectedSongCPRAndWarnings() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let result = try MusicArchiveScanner().scan(roots: [archiveRoot])
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [archiveRoot],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        let neon = try XCTUnwrap(result.songs.first { $0.displayTitle == "Neon Hook" })
        let neonContext = ArchiveDiagnosticsSelectedSongContext.from(song: neon)
        let neonText = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test",
            selectedSongContext: neonContext
        )
        XCTAssertTrue(neonText.contains("selected_song_cpr=2 versions"))
        XCTAssertTrue(neonText.contains("latest Neon Hook.cpr"))
        XCTAssertFalse(neonText.contains("selected_song_warning="))

        let broken = try XCTUnwrap(result.songs.first { $0.displayTitle == "Broken Folder Example" })
        let brokenContext = ArchiveDiagnosticsSelectedSongContext.from(song: broken)
        let brokenText = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: "/Users/test",
            selectedSongContext: brokenContext
        )
        XCTAssertTrue(brokenText.contains("selected_song_cpr=no project versions"))
        XCTAssertTrue(brokenText.contains("selected_song_warning=No project files (.cpr or .als) found"))
        XCTAssertTrue(brokenText.contains("selected_song_notes=notes only"))
        XCTAssertFalse(neonText.contains("selected_song_notes="))
    }

    func testFormattedTextRedactsPathsEmbeddedInWarnings() {
        let home = "/Users/tester"
        let fullPath = "\(home)/Music/Cubase/Neon Hook/Neon Hook.cpr"
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            rootPaths: [home + "/Music/Cubase"],
            songCount: 1,
            songsWithWarningsCount: 1,
            totalSongWarningCount: 1,
            globalWarnings: ["Root is not a directory: \(fullPath)"],
            songWarningSummaries: [
                SongWarningSummary(
                    displayTitle: "Neon Hook",
                    warnings: ["Latest CPR unreadable: \(fullPath)"]
                ),
            ],
            skippedEntries: []
        )
        let selectedContext = ArchiveDiagnosticsSelectedSongContext(
            displayTitle: "Neon Hook",
            mainPreviewSummary: nil,
            rankedPreviewLines: [],
            cprSummary: "1 version · latest Neon Hook.cpr",
            warningLines: ["Duplicate CPR path: \(fullPath)"]
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: home,
            selectedSongContext: selectedContext
        )

        XCTAssertFalse(text.contains(home))
        XCTAssertTrue(text.contains("~/Music/Cubase/Neon Hook/Neon Hook.cpr"))
        XCTAssertTrue(text.contains("global_warning=Root is not a directory: ~/Music/Cubase/Neon Hook/Neon Hook.cpr"))
        XCTAssertTrue(text.contains("  warning=Latest CPR unreadable: ~/Music/Cubase/Neon Hook/Neon Hook.cpr"))
        XCTAssertTrue(text.contains("selected_song_warning=Duplicate CPR path: ~/Music/Cubase/Neon Hook/Neon Hook.cpr"))
    }

    func testFormattedTextIncludesSummaryLineTruncationMetadataWhenManySongWarnings() {
        let summaries = (1...8).map { index in
            SongWarningSummary(displayTitle: "Song \(index)", warnings: ["warn \(index)"])
        }
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            rootPaths: ["/tmp/fixture"],
            songCount: 8,
            songsWithWarningsCount: 8,
            totalSongWarningCount: 8,
            globalWarnings: [],
            songWarningSummaries: summaries,
            skippedEntries: []
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: nil
        )

        XCTAssertTrue(text.contains("summary_line_song_warning_titles_truncated=true"))
        XCTAssertTrue(text.contains("summary_line_song_warning_titles_cap=5"))
        XCTAssertTrue(text.contains("summary_line_song_warning_titles_omitted=3"))
        XCTAssertTrue(text.contains("and 3 more"))
    }

    func testFormattedTextOmitsSummaryLineTruncationMetadataWhenUnderCap() {
        let summaries = [
            SongWarningSummary(displayTitle: "Broken Song", warnings: ["missing cpr"]),
        ]
        let diagnostics = ArchiveScanDiagnostics(
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000),
            rootPaths: ["/tmp/fixture"],
            songCount: 1,
            songsWithWarningsCount: 1,
            totalSongWarningCount: 1,
            globalWarnings: [],
            songWarningSummaries: summaries,
            skippedEntries: []
        )

        let text = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: nil
        )

        XCTAssertFalse(text.contains("summary_line_song_warning_titles_truncated="))
        XCTAssertFalse(text.contains("summary_line_song_warning_titles_cap="))
        XCTAssertFalse(text.contains("summary_line_song_warning_titles_omitted="))
    }

    func testExportRejectsDestinationInsideArchiveRoot() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: ScanResult(),
            roots: [archiveRoot]
        )
        let destination = archiveRoot.appendingPathComponent("scan-diagnostics.txt")

        XCTAssertThrowsError(
            try ArchiveDiagnosticsExporter.exportText(
                diagnostics: diagnostics,
                to: destination,
                archiveRoots: [archiveRoot]
            )
        ) { error in
            XCTAssertEqual(error as? ArchiveDiagnosticsExportError, .destinationInsideArchiveRoot)
        }
    }

    func testExportRejectsSymlinkedDestinationInsideArchiveRoot() throws {
        try CubaseFixtures.ensureGenerated()
        let archiveRoot = CubaseFixtures.archiveRoot
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(
            "diagnostics-export-symlink-\(UUID().uuidString)",
            isDirectory: true
        )
        let linkDir = base.appendingPathComponent("niko-music-hub-diagnostics", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: linkDir, withDestinationURL: archiveRoot)

        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: ScanResult(),
            roots: [archiveRoot]
        )
        let destination = linkDir.appendingPathComponent("scan-diagnostics.txt")

        XCTAssertThrowsError(
            try ArchiveDiagnosticsExporter.exportText(
                diagnostics: diagnostics,
                to: destination,
                archiveRoots: [archiveRoot]
            )
        ) { error in
            XCTAssertEqual(error as? ArchiveDiagnosticsExportError, .destinationInsideArchiveRoot)
        }
        XCTAssertFalse(fm.fileExists(atPath: archiveRoot.appendingPathComponent("scan-diagnostics.txt").path))
    }

    /// NMH-055: the archive index exporter writes valid JSON to a person-chosen URL.
    /// Export tests use the temporary directory, never the user's real Music folder.
    func testIndexExportToChosenURLProducesJSON() throws {
        let exportDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("niko-index-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: exportDir) }

        let destination = exportDir.appendingPathComponent("archive-index-2026-09-15.json")
        let musicFolder = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Music", isDirectory: true)
            .standardizedFileURL
        XCTAssertFalse(
            destination.standardizedFileURL.path.hasPrefix(musicFolder.path + "/"),
            "Export tests must not write under the user's real Music folder."
        )

        let data = try ArchiveIndexExporter.exportJSON(roots: [], songs: [])
        try data.write(to: destination)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(
            ArchiveIndexExport.self,
            from: Data(contentsOf: destination)
        )
        XCTAssertEqual(decoded.songCount, 0)
        XCTAssertTrue(decoded.songs.isEmpty)
    }
}
