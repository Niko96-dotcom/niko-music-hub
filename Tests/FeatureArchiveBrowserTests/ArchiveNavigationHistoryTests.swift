import AppCore
@testable import FeatureArchiveBrowser
import NikoMusicCore
import XCTest

/// Behavioral reproduction for the navigation claim: restoring a missing
/// detail route falls back to board, and the Combine route publication during
/// restore must leave lastRoute agreeing with the actual route so a later
/// tool switch does not reuse the stale detail token.
@MainActor
final class ArchiveNavigationHistoryTests: XCTestCase {
    func testCatalogRemovalKeepsBoardFallbackAndItsCommandsAvailable() {
        let viewModel = ArchiveBrowserViewModel(context: TestToolContext.make())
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

    func testMissingDetailFallsBackToBoardAndLastRouteAgrees() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        let archiveID = ToolFeatureID.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.clearSelection(stopPlayback: false)
        viewModel.showBoard()

        let entriesBefore = history.entries.count
        let indexBefore = history.index

        // Same-value edge: the view model is already on board, so the
        // fallback assignment does not visibly change the page.
        history.restore(HubNavigationEntry(toolID: archiveID, route: "detail:missing-song-id"))

        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(viewModel.page.navigationRoute, "board")
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")
        XCTAssertEqual(history.entries.count, entriesBefore, "restore must not append entries")
        XCTAssertEqual(history.index, indexBefore)
    }

    func testMissingDetailFromListFallsBackToBoardAndLastRouteAgrees() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        let archiveID = ToolFeatureID.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.selectSongOnBoard(song)
        viewModel.setBrowseLayout(list: true)
        XCTAssertEqual(history.lastRoute(for: archiveID), "list:\(song.id)")

        history.restore(HubNavigationEntry(toolID: archiveID, route: "detail:missing-song-id"))

        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(viewModel.page.navigationRoute, "board")
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")
    }

    func testRestoredBoardListAndSubsequentToolSwitchUsesActualRoute() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        let archiveID = ToolFeatureID.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.clearSelection(stopPlayback: false)
        viewModel.showBoard()

        history.restore(HubNavigationEntry(toolID: archiveID, route: "list:\(song.id)"))
        XCTAssertEqual(viewModel.page.viewMode, .list)
        XCTAssertEqual(viewModel.page.navigationRoute, "list:\(song.id)")
        XCTAssertEqual(history.lastRoute(for: archiveID), "list:\(song.id)")

        history.restore(HubNavigationEntry(toolID: archiveID, route: "list:missing-song-id"))
        XCTAssertEqual(viewModel.page.viewMode, .list)
        XCTAssertEqual(viewModel.page.navigationRoute, "list")
        XCTAssertEqual(history.lastRoute(for: archiveID), "list")

        history.restore(HubNavigationEntry(toolID: archiveID, route: "board"))
        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")

        // Fallback then tool switch: the new archive entry must carry the
        // actual board route, not the stale detail token.
        history.restore(HubNavigationEntry(toolID: archiveID, route: "detail:missing-song-id"))
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")

        history.record(toolID: "bpm-tapper")
        history.record(toolID: archiveID)

        XCTAssertEqual(history.current?.toolID, archiveID)
        XCTAssertEqual(history.current?.route, "board")
    }

    func testBackForwardPreservedAcrossFallbackRestore() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        let archiveID = ToolFeatureID.archiveBrowser
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.clearSelection(stopPlayback: false)
        viewModel.showBoard()
        history.record(toolID: archiveID, route: "board")

        viewModel.openSongDetail(song)
        XCTAssertEqual(history.lastRoute(for: archiveID), "detail:\(song.id)")

        let back = history.goBack()
        XCTAssertEqual(back?.route, "board")
        history.restore(back!)
        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")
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
        XCTAssertEqual(history.lastRoute(for: archiveID), "board")
        XCTAssertEqual(history.entries.count, entriesBeforeForwardRestore, "restore must not append entries")
        XCTAssertTrue(history.canGoBack)

        history.record(toolID: "bpm-tapper")
        history.record(toolID: archiveID)
        XCTAssertEqual(history.current?.route, "board")
    }

    /// Back from the detail (its Board button and Esc call `showBoard()`): the
    /// board shows, the song stays highlighted, and the route is `board`.
    func testShowBoardFromTheDetailKeepsTheSelectionAndRecordsTheBoard() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.openSongDetail(song)
        XCTAssertEqual(context.navigationHistory.lastRoute(for: ToolFeatureID.archiveBrowser), "detail:\(song.id)")

        viewModel.showBoard()

        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(viewModel.page.selectedSong, song)
        XCTAssertEqual(context.navigationHistory.lastRoute(for: ToolFeatureID.archiveBrowser), "board")
    }

    func testShowBoardOnTheBoardAddsNoEntry() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        viewModel.applyCatalogEdit(.load([fixtureSong()]))
        viewModel.setBrowseLayout(list: true)
        XCTAssertEqual(history.lastRoute(for: ToolFeatureID.archiveBrowser), "list")

        viewModel.showBoard()
        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(history.lastRoute(for: ToolFeatureID.archiveBrowser), "board")

        let entries = history.entries.count
        viewModel.showBoard()
        XCTAssertEqual(history.entries.count, entries, "the board again is not a new history entry")
    }

    /// The Analytics page is gone: a history entry recorded on it by an older build
    /// (route "analytics") opens the board, and the history agrees.
    func testRestoringTheRemovedAnalyticsRouteOpensTheBoard() {
        let context = TestToolContext.make()
        let viewModel = ArchiveBrowserViewModel(context: context)
        let history = context.navigationHistory
        let song = fixtureSong()
        viewModel.applyCatalogEdit(.load([song]))
        viewModel.setBrowseLayout(list: true)
        XCTAssertEqual(viewModel.page.viewMode, .list)

        history.restore(HubNavigationEntry(toolID: ToolFeatureID.archiveBrowser, route: "analytics"))

        XCTAssertEqual(viewModel.page.viewMode, .board)
        XCTAssertEqual(viewModel.page.navigationRoute, "board")
        XCTAssertEqual(history.lastRoute(for: ToolFeatureID.archiveBrowser), "board")
    }

    private func fixtureSong() -> Song {
        Song(
            folderPath: URL(fileURLWithPath: "/fixture/nav-history/Nav Song", isDirectory: true),
            originalFolderName: "Nav Song",
            displayTitle: "Nav Song"
        )
    }
}
