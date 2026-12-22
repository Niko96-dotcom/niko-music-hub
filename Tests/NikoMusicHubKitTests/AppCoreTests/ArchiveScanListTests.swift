import NikoMusicHubKit
import Foundation
import NikoMusicCore
import XCTest

/// The scan-list edits on plain settings values. The archive's own suites
/// (`ArchiveActiveRootRecoveryTests`, `ArchiveMultiRootRecoveryTests`,
/// `ArchiveAccessRecoveryTests`) drive the same edits through the view model.
final class ArchiveScanListTests: XCTestCase {
    private var folders: [URL] = []

    override func tearDown() {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
        folders = []
        super.tearDown()
    }

    // MARK: - Adding

    func testAddingWithVaultOffTreatsTheActiveFolderAsAScanFolder() throws {
        let activeFolder = try makeFolder("active")
        var settings = vaultSettings(activeFolder: activeFolder, archiveFolder: try makeFolder("archive"))
        settings.vault.isEnabled = false
        let scanOnly = StoredMusicRoot(role: .scanOnly, url: activeFolder, securityScopedBookmark: Data([0xE1]))
        settings.musicRoots.append(scanOnly)

        let added = ArchiveScanList(bookmarks: StubResolver()).adding(activeFolder, bookmark: Data([0xC1]), to: settings)

        XCTAssertEqual(added.musicRoots.first { $0.role == .active }, settings.musicRoots.first { $0.role == .active })
        XCTAssertEqual(added.musicRoots.first { $0.id == scanOnly.id }?.securityScopedBookmark, Data([0xC1]))
        XCTAssertEqual(added.musicRoots.count, settings.musicRoots.count)
    }



    // MARK: - Helpers

    private func makeFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-scan-list-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        folders.append(url)
        return url
    }

    /// Vault on with an Active root (bookmark that no longer resolves) and an
    /// Archive root, in that order.
    private func vaultSettings(activeFolder: URL, archiveFolder: URL) -> AppSettings {
        let active = StoredMusicRoot(role: .active, displayName: "My Active", pathFallback: activeFolder.standardizedFileURL.path, securityScopedBookmark: Data([0xA1]))
        let archive = StoredMusicRoot(role: .archive, url: archiveFolder)
        var settings = AppSettings()
        settings.musicRoots = [active, archive]
        settings.vault.isEnabled = true
        settings.vault.activeRootID = active.id
        settings.vault.archiveRootID = archive.id
        return settings
    }
}

private struct StubResolver: SecurityScopedBookmarkResolving {
    var locations: [Data: URL] = [:]

    init(_ locations: [Data: URL] = [:]) {
        self.locations = locations
    }

    func resolveBookmark(_ data: Data) throws -> URL {
        guard let url = locations[data] else { throw SecurityScopedBookmarkError.staleBookmark }
        return url
    }
}

private extension Array {
}
