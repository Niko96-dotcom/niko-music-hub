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

    func testTakingThePendingToolPublishesForTheOpenWindow() {
        let router = QuickAccessRouter()
        var published: [HubTool?] = []
        let cancellable = router.$pendingTool.dropFirst().sink { published.append($0) }
        router.execute(.openTool(.bpmTapper))
        _ = router.takePendingTool()
        router.execute(.openTool(.bpmTapper))
        XCTAssertEqual(published, [.bpmTapper, nil, .bpmTapper], "a repeat after the window took it is a new change")
        cancellable.cancel()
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
