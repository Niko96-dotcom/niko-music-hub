import AppCore
import CoreTestSupport
import NikoMusicCore
import XCTest
@testable import FeatureArchiveBrowser

@MainActor
final class AbletonArchiveFlowTests: XCTestCase {
    func testMixedDAWSongUIFlow() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nmh-ableton-flow-\(UUID())")
        let root = base.appendingPathComponent("Archive")
        defer { try? FileManager.default.removeItem(at: base) }
        for (index, path) in ["Together/Song.cpr", "Together/Live/Song.als", "Separate/Other.als", "Together/Live/Backup/Old.als", "CubaseOnly/Solo.cpr"].enumerated() {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("synthetic DAW project".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: Double(index + 100))], ofItemAtPath: url.path)
        }
        let before = try ArchiveTreeSnapshot.take(at: root)
        let metadata = try SQLiteSongUserMetadataStore(databaseURL: base.appendingPathComponent("State/metadata.sqlite"))
        let viewModel = ArchiveBrowserViewModel(context: TestToolContext.make(), songMetadataStore: metadata, runtime: MusicHubRuntimeEnvironment(environment: [
            MusicHubRuntimeEnvironment.fixtureRootKey: root.path,
            MusicHubRuntimeEnvironment.dryRunOpenKey: "1",
            MusicHubRuntimeEnvironment.disableArchiveWatcherKey: "1",
        ]))
        viewModel.scanSync()
        let mixed = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Together" })
        let ableton = try XCTUnwrap(mixed.projectVersions.first { $0.format == .abletonLive })
        let cubase = try XCTUnwrap(mixed.projectVersions.first { $0.format == .cubase })
        let cubaseOnly = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "CubaseOnly" })
        XCTAssertEqual(viewModel.songs.count, 3, "the mixed song, the separate Live set and the Cubase-only song")
        XCTAssertEqual(mixed.projectVersions.count, 2)

        // Both formats open through the dry-run opener.
        viewModel.selectSong(mixed)
        try viewModel.fileAccess.openProjectVersion(ableton, for: mixed)
        XCTAssertEqual(viewModel.fileAccess.lastDryRunLog?.hasSuffix("/Song.als"), true)
        try viewModel.fileAccess.openProjectVersion(cubase, for: mixed)
        XCTAssertEqual(viewModel.fileAccess.lastDryRunLog?.hasSuffix("/Song.cpr"), true)

        // A manual main version survives a rescan.
        viewModel.setManualMainCPR(for: mixed, versionID: cubase.id)
        viewModel.scanSync()
        XCTAssertEqual(viewModel.songs.first { $0.id == mixed.id }?.effectiveLatestProject?.format, .cubase)

        // Search: "ableton" finds exactly the two songs with a Live set, not the Cubase-only song.
        let abletonIDs = Set(viewModel.songs.filter { $0.projectVersions.contains { $0.format == .abletonLive } }.map(\.id))
        XCTAssertEqual(abletonIDs.count, 2)
        viewModel.browse.setSearchQuery("ableton", immediate: true)
        XCTAssertEqual(Set(viewModel.browse.filteredSongs.map(\.id)), abletonIDs)
        XCTAssertFalse(viewModel.browse.filteredSongs.contains { $0.id == cubaseOnly.id })
        viewModel.browse.setSearchQuery("zzzqxjqqq", immediate: true)
        XCTAssertTrue(viewModel.browse.filteredSongs.isEmpty)
        viewModel.browse.setSearchQuery("ableton", immediate: true)
        XCTAssertEqual(Set(viewModel.browse.filteredSongs.map(\.id)), abletonIDs)

        XCTAssertEqual(try ArchiveTreeSnapshot.take(at: root), before, "the flow must not change the archive")
    }

    /// Same flow as below, but the archive root is always spelled through the `/private/tmp`
    /// alias, whatever the checkout or TMPDIR is. `standardizedFileURL` strips that prefix only
    /// while the file exists, so the deleted loose ALS must still map to the song scanned earlier.
    func testIncrementalScanMapsDeletedLooseALSAcrossPrivateAliasSpelling() async throws {
        let root = URL(fileURLWithPath: "/private/tmp/nmh-ableton-alias-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("Alias v1.als")
        try Data("fixture".utf8).write(to: old)
        let existing = try MusicArchiveScanner().scan(roots: [root]).songs
        XCTAssertEqual(existing.count, 1)
        try FileManager.default.removeItem(at: old)
        let replacement = root.appendingPathComponent("Alias v2.als")
        try Data("fixture".utf8).write(to: replacement)
        let coordinator = ArchiveCatalogCoordinator(archiveIndexStore: nil, songMetadataStore: nil,
            collaboratorStore: nil, diagnostics: TestToolContext.make().diagnostics)
        let scan = try await coordinator.performIncrementalScanDetached(
            changedPaths: [old, replacement], roots: [root], existingSongs: existing
        )
        XCTAssertEqual(scan.affectedSongIDs, Set(existing.map(\.id)))
        let merged = ArchiveCatalogCoordinator.mergeIncrementalScan(
            existing: existing, incremental: scan.result, affectedSongIDs: scan.affectedSongIDs,
            unaffectedSongFoldersMayHaveMoved: false
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.effectiveLatestProject?.fileName, "Alias v2.als")
    }

    func testIncrementalLooseALSReplacementDoesNotLeaveStaleSong() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build").appendingPathComponent("nmh-ableton-incremental-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let old = root.appendingPathComponent("First v1.als")
        try Data("fixture".utf8).write(to: old)
        let existing = try MusicArchiveScanner().scan(roots: [root]).songs
        try FileManager.default.removeItem(at: old)
        let replacement = root.appendingPathComponent("First v2.als")
        try Data("fixture".utf8).write(to: replacement)
        let coordinator = ArchiveCatalogCoordinator(archiveIndexStore: nil, songMetadataStore: nil,
            collaboratorStore: nil, diagnostics: TestToolContext.make().diagnostics)
        let scan = try await coordinator.performIncrementalScanDetached(
            changedPaths: [old, replacement], roots: [root], existingSongs: existing
        )
        XCTAssertEqual(scan.affectedSongIDs, Set(existing.map(\.id)))
        let merged = ArchiveCatalogCoordinator.mergeIncrementalScan(
            existing: existing, incremental: scan.result, affectedSongIDs: scan.affectedSongIDs
        )
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.effectiveLatestProject?.fileName, "First v2.als")
    }
}
