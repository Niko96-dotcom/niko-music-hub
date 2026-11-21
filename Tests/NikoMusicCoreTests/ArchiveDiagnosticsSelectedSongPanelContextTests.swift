import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class ArchiveDiagnosticsSelectedSongPanelContextTests: XCTestCase {
    func testPanelCprLineIncludesSummary() {
        let line = ArchiveDiagnosticsSelectedSongPanelContext.panelCprLine(
            cprSummary: "no project versions"
        )
        XCTAssertTrue(line.contains("no project versions"))
    }

    /// NMH-092: diagnostics notes use the plain "Companion notes" label, not jargon.
    func testPanelNotesLineUsesCompanionNotesLabel() {
        let line = ArchiveDiagnosticsSelectedSongPanelContext.panelNotesLine(notes: "notes only")
        XCTAssertTrue(line.hasPrefix("Companion notes · "))
        XCTAssertTrue(line.contains("notes only"))
        XCTAssertFalse(line.contains("Sidecar"))
    }

    func testFixtureBrokenFolderPanelMatchesExporter() throws {
        try CubaseFixtures.ensureGenerated()
        let result = try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot])
        let broken = try XCTUnwrap(result.songs.first { $0.displayTitle == "Broken Folder Example" })
        let context = ArchiveDiagnosticsSelectedSongContext.from(song: broken)
        let diagnostics = ArchiveScanDiagnosticsBuilder.build(
            result: result,
            roots: [CubaseFixtures.archiveRoot]
        )
        let exportText = ArchiveDiagnosticsExporter.formattedText(
            diagnostics: diagnostics,
            homeDirectory: nil,
            selectedSongContext: context
        )

        XCTAssertTrue(
            ArchiveDiagnosticsSelectedSongPanelContext.titleLineMatchesExport(
                in: exportText,
                displayTitle: context.displayTitle
            )
        )
        XCTAssertTrue(
            ArchiveDiagnosticsSelectedSongPanelContext.cprLineMatchesExport(
                in: exportText,
                cprSummary: context.cprSummary
            )
        )
        XCTAssertTrue(
            ArchiveDiagnosticsSelectedSongPanelContext.warningLinesMatchExport(
                in: exportText,
                warningLines: context.warningLines
            )
        )
        XCTAssertTrue(
            ArchiveDiagnosticsSelectedSongPanelContext.notesLineMatchesExport(
                in: exportText,
                notes: context.sidecarNotesLine ?? ""
            )
        )
    }
}
