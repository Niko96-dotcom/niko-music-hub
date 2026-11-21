import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import HubTestSupport
import NikoMusicCore
import XCTest

/// The user flow the headless E2E smoke used to run inside the app binary, now in the test target:
/// scan a disposable copy of the fixture archive, search, open the latest CPR through the dry-run
/// opener, export diagnostics, and prove the archive copy is byte-for-byte as it was.
@MainActor
final class ArchiveUserFlowTests: XCTestCase {
    func testFixtureUserFlowScanSearchOpenDryRunExportLeavesArchiveUnchanged() throws {
        let (base, root) = try ArchiveTreeSnapshot.copyOfFixtureArchive()
        defer { try? FileManager.default.removeItem(at: base) }
        let diagnostics = CapturingDiagnostics()
        let context = TestToolContext.make(
            settingsStore: UserDefaultsSettingsStore(
                userDefaults: UserDefaults(suiteName: "ArchiveUserFlowTests.\(UUID())")!, key: "settings"
            ),
            diagnostics: diagnostics
        )
        let viewModel = ArchiveBrowserViewModel(context: context, runtime: MusicHubRuntimeEnvironment(environment: [
            MusicHubRuntimeEnvironment.fixtureRootKey: root.path,
            MusicHubRuntimeEnvironment.dryRunOpenKey: "1",
            MusicHubRuntimeEnvironment.disableArchiveWatcherKey: "1",
        ]))

        // Write-probe denial: a write into the archive root is refused.
        XCTAssertTrue(ReadOnlyArchivePolicy().writeProbeDenied(under: root))
        let before = try ArchiveTreeSnapshot.take(at: root)
        XCTAssertFalse(before.isEmpty)

        viewModel.scanSync()
        XCTAssertGreaterThanOrEqual(viewModel.songs.count, 4)

        viewModel.browse.setSearchQuery("neon hk", immediate: true)
        XCTAssertEqual(viewModel.browse.filteredSongs.count, 1)
        let neon = try XCTUnwrap(viewModel.browse.filteredSongs.first)
        XCTAssertEqual(neon.displayTitle, "Neon Hook")
        let summary = viewModel.browse.searchMatchSummaries[neon.id, default: ""]
        XCTAssertTrue(summary.localizedCaseInsensitiveContains("neon"), summary)
        XCTAssertTrue(summary.localizedCaseInsensitiveContains("hk"), summary)

        // Dry-run open: the opener reports the CPR it would open and launches nothing.
        viewModel.selectSong(neon)
        try viewModel.fileAccess.openLatestCPR(for: neon)
        let opened = try XCTUnwrap(viewModel.fileAccess.lastDryRunLog)
        XCTAssertTrue(opened.contains("Neon Hook"), opened)
        XCTAssertTrue(opened.hasSuffix(".cpr"), opened)
        let line = try XCTUnwrap(diagnostics.lines.last { $0.contains("[dry-run] open CPR:") })
        XCTAssertTrue(line.contains("Neon Hook") && line.contains(".cpr"), line)

        // Diagnostics export of the scanned fixture and of the active search.
        let diagnosticsReport = try XCTUnwrap(viewModel.library.scanDiagnostics)
        XCTAssertEqual(diagnosticsReport.songCount, 9)
        XCTAssertEqual(diagnosticsReport.songsWithWarningsCount, 1)
        XCTAssertEqual(diagnosticsReport.totalSongWarningCount, 1)
        XCTAssertEqual(ArchiveDiagnosticsPanelContext.rootHealthBadge(for: diagnosticsReport), "1 song warning · 2 skipped at roots")
        try viewModel.fileAccess.exportDiagnostics()
        let exportPath = try XCTUnwrap(viewModel.fileAccess.lastDiagnosticsExportPath)
        let export = try String(contentsOf: URL(fileURLWithPath: exportPath), encoding: .utf8)
        XCTAssertTrue(export.contains("root_health_badge=1 song warning · 2 skipped at roots"), export)
        XCTAssertTrue(export.contains("search_match title=Neon Hook"), export)
        let summaryLine = try XCTUnwrap(export.split(separator: "\n").first { $0.hasPrefix("summary_line=") }.map(String.init))
        for part in ["summary_line=roots:", "Scanned 9 songs", "1 song with 1 warning", "Broken Folder Example", "2 skipped at roots"] {
            XCTAssertTrue(summaryLine.contains(part), "\(part) missing from \(summaryLine)")
        }
        XCTAssertEqual(
            export.components(separatedBy: .newlines).filter { $0.hasPrefix("song=") || $0.hasPrefix("  warning=") },
            ["song=Broken Folder Example", "  warning=No project files (.cpr or .als) found"]
        )

        // Immutability: the archive copy is identical after the whole flow.
        XCTAssertEqual(try ArchiveTreeSnapshot.take(at: root), before)
    }
}
