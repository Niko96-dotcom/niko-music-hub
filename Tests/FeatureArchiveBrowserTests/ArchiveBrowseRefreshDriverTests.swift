import Combine
import CoreTestSupport
import NikoMusicCore
@testable import FeatureArchiveBrowser
import XCTest

@MainActor
final class ArchiveBrowseRefreshDriverTests: XCTestCase {
    func testResultCountTracksAppliedSearchAndClears() {
        let model = ArchiveBrowserViewModel(context: TestToolContext.make())
        model.applyCatalogEdit(.load(state("").songs))
        model.browse.recompute()
        XCTAssertNil(model.browse.searchResultCountText)
        model.browse.setSearchQuery("neon")
        XCTAssertNil(model.browse.searchResultCountText)
        model.browse.recompute()
        XCTAssertTrue(model.browse.isSearching)
        XCTAssertEqual(model.browse.searchResultCountText, "1 result")
        model.browse.setSearchQuery("zzzzzzzzzzzz")
        model.browse.recompute()
        XCTAssertEqual(model.browse.searchResultCountText, "0 results")
        model.setBackgroundStatusMessage("Scan needs attention")
        model.browse.setSearchQuery("")
        XCTAssertFalse(model.browse.isSearching)
        XCTAssertNil(model.browse.searchResultCountText)
        XCTAssertEqual(model.browse.filteredSongs.count, 2)
        XCTAssertEqual(model.statusMessage, "Scan needs attention")
    }

    func testTypingPublishesTextWithoutInvalidatingArchiveUntilResultsApply() {
        let model = ArchiveBrowserViewModel(context: TestToolContext.make())
        model.applyCatalogEdit(.load(state("").songs))
        var archiveChanges = 0
        var enteredText: [String] = []
        let archiveSubscription = model.objectWillChange.sink { archiveChanges += 1 }
        let textSubscription = model.browse.searchInput.$query.dropFirst().sink { enteredText.append($0) }
        model.browse.setSearchQuery("neon")
        model.browse.setSearchQuery("neon hook")
        XCTAssertEqual(archiveChanges, 0)
        XCTAssertEqual(enteredText, ["neon", "neon hook"])
        XCTAssertEqual(model.browse.searchQuery, "neon hook")
        XCTAssertEqual(model.browse.filteredSongs.count, 2)
        model.browse.recompute()
        XCTAssertGreaterThan(archiveChanges, 0)
        XCTAssertEqual(model.browse.filteredSongs.map(\.displayTitle), ["Neon Hook"])
        withExtendedLifetime((archiveSubscription, textSubscription)) {}
    }

    func testCanceledInFlightSearchCannotPublish() async throws {
        let projector = SuspendedBrowseProjector()
        let driver = ArchiveBrowseRefreshDriver(debounceNanoseconds: 0, projector: projector)
        var published = false
        driver.scheduleDebouncedBrowseRecompute(snapshot: { self.state("neon") }, apply: { _ in published = true })
        let search = try XCTUnwrap(driver.debounceTask)
        try await waitForCalls(1, projector: projector)
        driver.cancelPendingDebounce()
        await projector.complete(0)
        // The cancelled search returns through the main-actor driver and ends.
        await search.value
        XCTAssertFalse(published, "Canceled search must not publish")
    }

    func testNewSearchWinsEvenWhenOldSearchCompletesLast() async throws {
        let projector = SuspendedBrowseProjector()
        let driver = ArchiveBrowseRefreshDriver(debounceNanoseconds: 0, projector: projector)
        var applied: [ArchiveBrowseResult] = []
        driver.scheduleDebouncedBrowseRecompute(snapshot: { self.state("neon") }, apply: { applied.append($0) })
        let oldSearch = try XCTUnwrap(driver.debounceTask)
        try await waitForCalls(1, projector: projector)
        let ready = expectation(description: "Latest search published")
        driver.scheduleDebouncedBrowseRecompute(snapshot: { self.state("ocean") }, apply: {
            applied.append($0); ready.fulfill()
        })
        try await waitForCalls(2, projector: projector)
        await projector.complete(1)
        let waitResult = await XCTWaiter.fulfillment(of: [ready], timeout: 1)
        XCTAssertEqual(waitResult, .completed)
        await projector.complete(0)
        // The canceled continuation returns through the main-actor driver and ends.
        await oldSearch.value
        XCTAssertEqual(applied, [ArchiveBrowseProjection.project(state("ocean"))])
    }

    func testSnapshotUsesInputsAtEndOfDebounce() async throws {
        let projector = SuspendedBrowseProjector()
        let driver = ArchiveBrowseRefreshDriver(debounceNanoseconds: 20_000_000, projector: projector)
        var current = state("neon")
        driver.scheduleDebouncedBrowseRecompute(snapshot: { current }, apply: { _ in })
        current.searchQuery = "ocean"
        current.songs[1].virtualTitle = "Ocean revised"
        try await waitForCalls(1, projector: projector)
        let captured = await projector.states[0]
        XCTAssertEqual(captured, current)
        driver.cancelPendingDebounce()
        await projector.complete(0)
    }

    func testBackgroundProjectorPreservesFullProjection() async {
        let projector = ArchiveBrowseProjector()
        for query in ["", "neon", "ocean", "not-present"] {
            var input = state(query)
            input.songs[0].isIgnored = true
            for includeHidden in [false, true] {
                input.showHiddenSongs = includeHidden
                let actual = await projector.project(input)
                XCTAssertEqual(actual, ArchiveBrowseProjection.project(input))
            }
        }
    }

    func testImmediateClearAndRootResetSupersedePendingLiveSearch() async throws {
        let model = ArchiveBrowserViewModel(context: TestToolContext.make(), browseSearchDebounceNanoseconds: 0)
        model.applyCatalogEdit(.load(state("").songs))
        model.browse.setSearchQuery("neon")
        let liveSearch = try XCTUnwrap(model.browse.refreshDriver.debounceTask)
        model.browse.setSearchQuery("", immediate: true)
        // The cancelled live search publishes, if at all, inside its task: once the task has
        // ended (after its debounce, the projector and the hop back), it can no longer apply.
        try await waitFor("the cancelled live search", liveSearch)
        XCTAssertEqual(Set(model.browse.filteredSongs.map(\.id)), Set(model.songs.map(\.id)))
        model.browse.setSearchQuery("ocean")
        let oceanSearch = model.browse.refreshDriver.debounceTask
        model.browse.recompute()
        XCTAssertEqual(model.browse.searchResultCountText, "1 result")
        model.clearScanResults()
        if let oceanSearch {
            try await waitFor("the superseded ocean search", oceanSearch)
        }
        XCTAssertTrue(model.browse.filteredSongs.isEmpty)
        XCTAssertTrue(model.browse.searchMatchSummaries.isEmpty)
        XCTAssertEqual(model.browse.searchQuery, "")
        XCTAssertFalse(model.browse.isSearching)
        XCTAssertNil(model.browse.searchResultCountText)
    }

    /// Waits for the projector's `count`th call and checks that no other call came.
    private func waitForCalls(_ count: Int, projector: SuspendedBrowseProjector) async throws {
        try await projector.called.wait("projection \(count)", times: count)
        let actual = await projector.states.count
        XCTAssertEqual(actual, count)
    }

    private func state(_ query: String) -> ArchiveBrowseState {
        let songs = ["Neon Hook", "Ocean Drive"].map {
            Song(folderPath: URL(fileURLWithPath: "/fixture-only/\($0)"), originalFolderName: $0, displayTitle: $0)
        }
        return ArchiveBrowseState(songs: songs, showHiddenSongs: false, selectedShelf: .allSongs,
            selectedCollaboratorID: nil, searchQuery: query, browseFilter: [], sortMode: .recentCPR, skippedScanEntries: [])
    }
}

private actor SuspendedBrowseProjector: ArchiveBrowseProjecting {
    private(set) var states: [ArchiveBrowseState] = []
    private var pending: [Int: CheckedContinuation<ArchiveBrowseResult?, Never>] = [:]
    /// Signalled after each projection is recorded.
    nonisolated let called = TestEvent()

    func project(_ state: ArchiveBrowseState) async -> ArchiveBrowseResult? {
        let index = states.count
        states.append(state)
        called.signal()
        return await withCheckedContinuation { pending[index] = $0 }
    }

    func complete(_ index: Int) {
        pending.removeValue(forKey: index)?.resume(returning: ArchiveBrowseProjection.project(states[index]))
    }
}
