@testable import NikoMusicHubKit
import NikoMusicCore
import XCTest

/// Behavioral reproduction for the navigation claim: restoring a missing
/// detail route falls back to board, and the Combine route publication during
/// restore must leave lastRoute agreeing with the actual route so a later
/// tool switch does not reuse the stale detail token.
@MainActor
final class ArchiveNavigationHistoryTests: XCTestCase {
    func testCatalogRemovalKeepsBoardFallbackAndItsCommandsAvailable() {
        let viewModel = ArchiveLibraryStore(context: TestToolContext.make())
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.openSongDetail(song)
        XCTAssertFalse(viewModel.page.showsBoardPage)

        viewModel.applyCatalogEdit(.load([]))
        XCTAssertNil(viewModel.page.selectedSong)
        XCTAssertEqual(viewModel.page.viewMode, .boardDetail)
        XCTAssertTrue(viewModel.page.showsBoardPage)

        viewModel.setBrowseLayout(list: true)
        XCTAssertFalse(viewModel.page.showsBoardPage)
    }

    func testRestoredBoardListAndSubsequentToolSwitchUsesActualRoute() {
        let context = TestToolContext.make()
        let viewModel = ArchiveLibraryStore(context: context)
        let history = context.navigationHistory
        let archiveID = HubTool.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.clearSelection(stopPlayback: false)
        viewModel.showBoard()

        history.restore(HubNavigationEntry(toolID: archiveID, route: "list:\(song.id)"))
        XCTAssertEqual(viewModel.page.viewMode, .list)
        XCTAssertEqual(viewModel.page.navigationRoute, "list:\(song.id)")
        XCTAssertEqual(history.lastArchiveRoute, "list:\(song.id)")

        history.restore(HubNavigationEntry(toolID: archiveID, route: "list:missing-song-id"))
        XCTAssertEqual(viewModel.page.viewMode, .list)
        XCTAssertEqual(viewModel.page.navigationRoute, "list")
        XCTAssertEqual(history.lastArchiveRoute, "list")

        history.restore(HubNavigationEntry(toolID: archiveID, route: "board"))
        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(history.lastArchiveRoute, "board")

        // Fallback then tool switch: the new archive entry must carry the
        // actual board route, not the stale detail token.
        history.restore(HubNavigationEntry(toolID: archiveID, route: "detail:missing-song-id"))
        XCTAssertEqual(history.lastArchiveRoute, "board")

        history.record(toolID: .bpmTapper)
        history.record(toolID: archiveID)

        XCTAssertEqual(history.current?.toolID, archiveID)
        XCTAssertEqual(history.current?.route, "board")
    }

    func testBackForwardPreservedAcrossFallbackRestore() {
        let context = TestToolContext.make()
        let viewModel = ArchiveLibraryStore(context: context)
        let history = context.navigationHistory
        let archiveID = HubTool.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.clearSelection(stopPlayback: false)
        viewModel.showBoard()
        history.record(toolID: archiveID, route: "board")

        viewModel.openSongDetail(song)
        XCTAssertEqual(history.lastArchiveRoute, "detail:\(song.id)")

        let back = history.goBack()
        XCTAssertEqual(back?.route, "board")
        history.restore(back!)
        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(history.lastArchiveRoute, "board")
        XCTAssertTrue(history.canGoForward)

        // The song leaves the catalog while the board shows; the forward detail
        // entry is now stale. (Removed while its detail was open, the catalog
        // edit would clear the selection first, as a rescan does.)
        viewModel.applyCatalogEdit(.load([]))
        XCTAssertTrue(history.canGoForward)

        let entriesBeforeForwardRestore = history.entries.count
        let forward = history.goForward()
        XCTAssertEqual(forward?.route, "detail:\(song.id)")
        history.restore(forward!)
        XCTAssertEqual(viewModel.page.viewMode, .board, "missing detail must fall back to board")
        XCTAssertEqual(viewModel.page.navigationRoute, "board")
        XCTAssertEqual(history.lastArchiveRoute, "board")
        XCTAssertEqual(history.entries.count, entriesBeforeForwardRestore, "restore must not append entries")
        XCTAssertTrue(history.canGoBack)

        history.record(toolID: .bpmTapper)
        history.record(toolID: archiveID)
        XCTAssertEqual(history.current?.route, "board")
    }

    private func fixtureSong() -> Song {
        Song(
            folderPath: URL(fileURLWithPath: "/fixture/nav-history/Nav Song", isDirectory: true),
            originalFolderName: "Nav Song",
            displayTitle: "Nav Song"
        )
    }
}
