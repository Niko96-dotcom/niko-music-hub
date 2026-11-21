import AppCore
import Combine
import XCTest

@MainActor
final class QuickAccessRouterTests: XCTestCase {

    // MARK: - .openTool routing

    func testExecuteOpenToolLeavesThatToolPending() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.stemSeparation))
        XCTAssertEqual(router.pendingTool, .stemSeparation)
    }

    func testALaterRequestReplacesAPendingOne() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.bpmTapper))
        router.execute(.openTool(.wavConverter))
        XCTAssertEqual(router.takePendingTool(), .wavConverter)
        XCTAssertNil(router.takePendingTool())
    }

    /// The closed-window launch: a menu bar or Dock command asks for a tool while no main
    /// window exists; the window that appears later takes it once, and a window that
    /// reappears after that replays nothing.
    func testARequestMadeWithoutAWindowIsDeliveredOnceWhenTheWindowAppears() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.downloader))
        // No window: nothing takes it, the request waits.
        XCTAssertEqual(router.pendingTool, .downloader)
        // The window appears and takes it.
        XCTAssertEqual(router.takePendingTool(), .downloader)
        XCTAssertNil(router.pendingTool)
        // The window closes and reopens with no new request: nothing to replay.
        XCTAssertNil(router.takePendingTool())
        router.execute(.openApp)
        XCTAssertNil(router.takePendingTool())
    }

    /// The open window sees each request as a new `toolRequest`, also the same tool asked for
    /// again right after the window took it, before SwiftUI observed the `nil` in between.
    func testTwoRequestsForTheSameToolBothApply() {
        let router = QuickAccessRouter()
        let window = MainWindowStandIn(router: router)
        router.execute(.openTool(.bpmTapper))
        window.update()
        router.execute(.openTool(.bpmTapper))
        window.update()
        XCTAssertEqual(window.selections, [.bpmTapper, .bpmTapper])
        XCTAssertNil(router.pendingTool)
    }

    /// The open window observes `$toolRequest`: the same tool asked for twice publishes two distinct values.
    func testTheSameToolRequestedTwicePublishesTwoDistinctSequenceValues() {
        let router = QuickAccessRouter()
        var published: [UInt64] = []
        let subscription = router.$toolRequest.dropFirst().sink { published.append($0) }
        router.execute(.openTool(.bpmTapper))
        XCTAssertEqual(router.takePendingTool(), .bpmTapper)
        router.execute(.openTool(.bpmTapper))
        subscription.cancel()
        XCTAssertEqual(published.count, 2)
        XCTAssertEqual(Set(published).count, 2)
    }

    func testARequestWithoutAWindowIsAppliedOnceWhenTheWindowAppears() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.downloader))
        let window = MainWindowStandIn(router: router)
        window.update()
        window.update()
        XCTAssertEqual(window.selections, [.downloader])
    }

    func testAReopenedWindowDoesNotReplayAnOldRequest() {
        let router = QuickAccessRouter()
        let first = MainWindowStandIn(router: router)
        router.execute(.openTool(.stemSeparation))
        first.update()
        XCTAssertEqual(first.selections, [.stemSeparation])

        let reopened = MainWindowStandIn(router: router)
        reopened.update()
        XCTAssertEqual(reopened.selections, [])
    }

    func testEveryToolRequestIsANewSequenceValue() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.wavConverter))
        router.execute(.openTool(.wavConverter))
        router.execute(.openApp)
        router.execute(.revealOutputInbox)
        XCTAssertEqual(router.toolRequest, 2, "only tool requests count")
        router.execute(.focusArchiveSearch)
        router.openConverter(with: [])
        XCTAssertEqual(router.toolRequest, 4)
    }

    func testExecuteOpenToolDoesNotAffectRevealFlag() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.downloader))
        XCTAssertFalse(router.revealOutputInbox)
    }

    // MARK: - .revealOutputInbox routing

    func testExecuteRevealOutputInboxSetsFlag() {
        let router = QuickAccessRouter()
        router.execute(.revealOutputInbox)
        XCTAssertTrue(router.revealOutputInbox)
    }

    func testExecuteRevealOutputInboxDoesNotRequestATool() {
        let router = QuickAccessRouter()
        router.execute(.revealOutputInbox)
        XCTAssertNil(router.pendingTool)
    }

    func testClearRevealOutputInboxResetsFlag() {
        let router = QuickAccessRouter()
        router.execute(.revealOutputInbox)
        router.clearRevealOutputInbox()
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testClearRevealOutputInboxIsIdempotentWhenFlagAlreadyFalse() {
        let router = QuickAccessRouter()
        // flag is already false — calling clear must not crash
        router.clearRevealOutputInbox()
        XCTAssertFalse(router.revealOutputInbox)
    }

    // MARK: - .openApp routing (model-layer no-op in Phase 46)

    func testExecuteOpenAppIsNoOp() {
        let router = QuickAccessRouter()
        router.execute(.openApp)
        XCTAssertNil(router.pendingTool)
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testExecuteOpenAppDoesNotReplaceToolRequest() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.bpmTapper))
        router.execute(.openApp)
        XCTAssertEqual(router.pendingTool, .bpmTapper)
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testExecuteQuitAppDoesNotReplaceToolRequest() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.downloader))
        router.execute(.quitApp)
        XCTAssertEqual(router.pendingTool, .downloader)
        XCTAssertFalse(router.revealOutputInbox)
    }

    // MARK: - Initial state

    func testInitialPendingToolIsNil() {
        let router = QuickAccessRouter()
        XCTAssertNil(router.pendingTool)
    }

    func testInitialRevealOutputInboxIsFalse() {
        let router = QuickAccessRouter()
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testFocusArchiveSearchSelectsExistingArchiveAndLeavesOnePendingRequest() {
        let router = QuickAccessRouter()
        router.execute(.focusArchiveSearch)
        XCTAssertEqual(router.pendingTool, .archiveBrowser)
        XCTAssertTrue(router.archiveSearchFocusPending)
        // Repeats before the archive took it are the same request.
        router.execute(.focusArchiveSearch)
        router.execute(.restoreProject)
        XCTAssertTrue(router.consumeArchiveSearchFocus())
        XCTAssertFalse(router.archiveSearchFocusPending)
        XCTAssertFalse(router.consumeArchiveSearchFocus(), "a reopened window finds nothing to replay")
    }

    func testExecuteFindSelectsArchiveBrowserEachTimeAndAsksAgainAfterTheArchiveTookIt() {
        let router = QuickAccessRouter()
        XCTAssertFalse(router.archiveSearchFocusPending)
        XCTAssertNil(router.pendingTool)
        router.execute(.focusArchiveSearch)
        XCTAssertEqual(router.takePendingTool(), .archiveBrowser)
        XCTAssertTrue(router.consumeArchiveSearchFocus())
        router.execute(.focusArchiveSearch)
        XCTAssertEqual(router.takePendingTool(), .archiveBrowser, "each Find selects the archive again")
        XCTAssertTrue(router.archiveSearchFocusPending, "a new Find after the archive took the last one asks again")
    }

    // MARK: - repeated requests

    func testTheSameToolTwiceBeforeTheWindowTookItIsOneRequest() {
        let router = QuickAccessRouter()
        router.execute(.openTool(.wavConverter))
        router.execute(.openTool(.wavConverter))
        XCTAssertEqual(router.takePendingTool(), .wavConverter)
        XCTAssertNil(router.takePendingTool())
    }

    // MARK: - Converter handoff consume (regression: endless publish ping-pong)

    func testConsumePrefilledConverterURLsDoesNotPublishWhenEmpty() {
        let router = QuickAccessRouter()
        var emissions: [[URL]] = []
        let cancellable = router.$prefilledConverterURLs.dropFirst().sink { emissions.append($0) }
        defer { cancellable.cancel() }

        XCTAssertEqual(router.consumePrefilledConverterURLs(), [])
        XCTAssertEqual(router.consumePrefilledConverterURLs(), [])
        XCTAssertTrue(
            emissions.isEmpty,
            "consume on empty must not publish, got \(emissions.count) emissions"
        )
    }

    func testConsumeAfterOpenConverterReturnsURLsOnceWithoutExtraPublish() {
        let router = QuickAccessRouter()
        var emissions: [[URL]] = []
        let cancellable = router.$prefilledConverterURLs.dropFirst().sink { emissions.append($0) }
        defer { cancellable.cancel() }

        let url = URL(fileURLWithPath: "/tmp/Preview.wav")
        router.openConverter(with: [url])
        XCTAssertEqual(emissions.count, 1, "openConverter must publish the handoff once")

        let first = router.consumePrefilledConverterURLs()
        XCTAssertEqual(first, [url])
        XCTAssertEqual(emissions.count, 2, "first consume must publish the drain to empty")

        let second = router.consumePrefilledConverterURLs()
        XCTAssertEqual(second, [])
        XCTAssertEqual(
            emissions.count,
            2,
            "second consume on empty must not publish"
        )
    }

    // MARK: - Helper-tool Set Up sheet request

    func testRequestHelperToolSetupIncrementsOneShotCounter() {
        let router = QuickAccessRouter()
        XCTAssertEqual(router.helperSetupRequest, 0)
        router.requestHelperToolSetup()
        XCTAssertEqual(router.helperSetupRequest, 1)
        router.requestHelperToolSetup()
        XCTAssertEqual(router.helperSetupRequest, 2)
    }

}

/// What `AppShellView` does with tool requests: on appear it takes the pending tool; on each
/// later render where `toolRequest` differs from the value it last saw (`onChange`) it takes
/// it again. `update()` is one render.
@MainActor
private final class MainWindowStandIn {
    private let router: QuickAccessRouter
    private var seenRequest: UInt64
    private(set) var selections: [HubTool] = []

    init(router: QuickAccessRouter) {
        self.router = router
        seenRequest = router.toolRequest
        take()
    }

    func update() {
        guard router.toolRequest != seenRequest else { return }
        seenRequest = router.toolRequest
        take()
    }

    private func take() {
        if let tool = router.takePendingTool() { selections.append(tool) }
    }
}
