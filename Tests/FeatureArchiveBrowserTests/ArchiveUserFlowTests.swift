import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import HubTestSupport
import NikoMusicCore
import XCTest

/// The user flow the headless E2E smoke used to run inside the app binary, now in the test target:
/// scan a disposable copy of the fixture archive, search, open the latest CPR through the dry-run
/// opener, read the scan diagnostics, and prove the archive copy is byte-for-byte as it was.
@MainActor
final class ArchiveUserFlowTests: XCTestCase {
    func testFixtureUserFlowScanSearchOpenDryRunLeavesArchiveUnchanged() throws {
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

        let before = try ArchiveTreeSnapshot.take(at: root)
        XCTAssertFalse(before.isEmpty)
        // Write-probe denial: a write into the archive root is refused.
        XCTAssertTrue(ReadOnlyArchivePolicy().writeProbeDenied(under: root))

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

        // Scan diagnostics of the scanned fixture.
        let diagnosticsReport = try XCTUnwrap(viewModel.library.scanDiagnostics)
        XCTAssertEqual(diagnosticsReport.songCount, 9)
        XCTAssertEqual(diagnosticsReport.songsWithWarningsCount, 1)
        XCTAssertEqual(diagnosticsReport.totalSongWarningCount, 1)
        for part in ["Scanned 9 songs", "1 song with 1 warning", "Broken Folder Example", "2 skipped at roots"] {
            XCTAssertTrue(diagnosticsReport.summaryLine.contains(part), "\(part) missing from \(diagnosticsReport.summaryLine)")
        }

        // Immutability: the archive copy is identical after the whole flow.
        XCTAssertEqual(try ArchiveTreeSnapshot.take(at: root), before)
    }

    /// The snapshot sees contents and hidden entries, not only sizes and dates.
    func testArchiveTreeSnapshotSeesASameSizeRewriteAndAnAddedHiddenFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nmh-snapshot-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let song = root.appendingPathComponent("Song/Song.cpr")
        try FileManager.default.createDirectory(at: song.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("version A".utf8).write(to: song)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: song.path)
        let before = try ArchiveTreeSnapshot.take(at: root)

        try Data("version B".utf8).write(to: song)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: song.path)
        let rewritten = try ArchiveTreeSnapshot.take(at: root)
        XCTAssertNotEqual(rewritten, before, "a same-size rewrite with the old mtime restored")

        try Data("x".utf8).write(to: root.appendingPathComponent("Song/.hidden"))
        XCTAssertNotEqual(try ArchiveTreeSnapshot.take(at: root), rewritten, "an added hidden file")
    }
}
