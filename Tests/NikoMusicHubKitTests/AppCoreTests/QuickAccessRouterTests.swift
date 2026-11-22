import NikoMusicHubKit
import Combine
import XCTest

@MainActor
final class QuickAccessRouterTests: XCTestCase {

    // MARK: - .openTool routing

    func testExecuteOpenToolLeavesThatToolPendingAndRevealsNothing() {
        for tool in [HubTool.stemSeparation, .downloader] {
            let router = QuickAccessRouter()
            router.execute(.openTool(tool))
            XCTAssertEqual(router.pendingTool, tool, "\(tool)")
            XCTAssertFalse(router.revealOutputInbox, "\(tool)")
        }
    }

    /// A later request replaces a pending one; the same tool twice before the window took it is one request.
    func testRequestsBeforeTheWindowTookOneLeaveOnlyTheLast() {
        for (first, second) in [(HubTool.bpmTapper, HubTool.wavConverter), (.wavConverter, .wavConverter)] {
            let router = QuickAccessRouter()
            router.execute(.openTool(first))
            router.execute(.openTool(second))
            XCTAssertEqual(router.takePendingTool(), second, "\(first) then \(second)")
            XCTAssertNil(router.takePendingTool(), "\(first) then \(second)")
        }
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

        // The same, seen from the window: one request applies once, however often it renders.
        let laterRouter = QuickAccessRouter()
        laterRouter.execute(.openTool(.downloader))
        let window = MainWindowStandIn(router: laterRouter)
        window.update()
        window.update()
        XCTAssertEqual(window.selections, [.downloader])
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

    // MARK: - .revealOutputInbox routing

    func testRevealOutputInboxSetsAFlagThatClearResets() {
        let router = QuickAccessRouter()
        // flag is already false — calling clear must not crash
        router.clearRevealOutputInbox()
        XCTAssertFalse(router.revealOutputInbox)

        router.execute(.revealOutputInbox)
        XCTAssertTrue(router.revealOutputInbox)
        XCTAssertNil(router.pendingTool, "revealing the inbox requests no tool")

        router.clearRevealOutputInbox()
        XCTAssertFalse(router.revealOutputInbox)
    }

    // MARK: - Initial state and .openApp / .quitApp (model-layer no-ops)

    func testANewRouterAndOpenAppRequestNothing() {
        let router = QuickAccessRouter()
        XCTAssertNil(router.pendingTool)
        XCTAssertFalse(router.revealOutputInbox)
        router.execute(.openApp)
        XCTAssertNil(router.pendingTool)
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testOpenAppAndQuitAppDoNotReplaceAToolRequest() {
        for (tool, command) in [(HubTool.bpmTapper, QuickAccessCommand.openApp), (.downloader, .quitApp)] {
            let router = QuickAccessRouter()
            router.execute(.openTool(tool))
            router.execute(command)
            XCTAssertEqual(router.pendingTool, tool, "\(command)")
            XCTAssertFalse(router.revealOutputInbox, "\(command)")
        }
    }

    /// Commands compare by value; Restore Project is the former name of Find.
    func testCommandsCompareByValueAndRestoreProjectIsFind() {
        XCTAssertEqual(QuickAccessCommand.openTool(.audioRecorder), .openTool(.audioRecorder))
        XCTAssertNotEqual(QuickAccessCommand.openTool(.audioRecorder), .openTool(.wavConverter))
        XCTAssertEqual(QuickAccessCommand.restoreProject, .focusArchiveSearch)
    }

    // MARK: - Find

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

    /// Find asks for the archive and leaves one request pending, whatever the archive pane's state; the pane
    /// takes it once. The event comes after the request is pending, so a visible pane can take it at once.
    func testFindLeavesOnePendingRequestThatTheArchiveTakesOnce() {
        let router = QuickAccessRouter()
        var pendingWhenAsked: [Bool] = []
        let asked = expectation(description: "the archive is told that Find asks")
        let subscription = router.archiveSearchFocusRequests.sink {
            pendingWhenAsked.append(router.archiveSearchFocusPending)
            asked.fulfill()
        }
        defer { subscription.cancel() }

        router.execute(.focusArchiveSearch)
        wait(for: [asked], timeout: 10)
        XCTAssertEqual(router.pendingTool, .archiveBrowser)
        XCTAssertEqual(pendingWhenAsked, [true], "the event must come after the request is pending")
        XCTAssertTrue(router.archiveSearchFocusPending, "nothing took it yet: the archive may still be hidden or unbuilt")

        XCTAssertTrue(router.consumeArchiveSearchFocus())
        XCTAssertFalse(router.consumeArchiveSearchFocus())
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

    // MARK: - Settings panes

    func testPaneOrder() {
        XCTAssertEqual(HubSettingsPane.allCases.count, 5)
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.self),
            [.general, .archive, .vault, .helpers, .updates]
        )
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.title),
            ["General", "Archive", "Vault", "Helpers", "Updates"]
        )
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.systemImage),
            [
                "gearshape",
                "music.note.house",
                "archivebox",
                "wrench.and.screwdriver",
                "arrow.triangle.2.circlepath",
            ]
        )
        XCTAssertEqual(HubSettingsPane.allCases.map(\.id), HubSettingsPane.allCases.map(\.rawValue))
    }

    /// Asking for a Settings pane selects no tool and reveals nothing; clearing it resets the pending pane.
    func testASettingsPaneRequestSelectsNoToolAndClears() {
        let requests: [(name: String, expected: HubSettingsPane, ask: (QuickAccessRouter) -> Void)] = [
            ("requestSettingsPane(.helpers)", .helpers, { $0.requestSettingsPane(.helpers) }),
            ("openSettingsHelpers()", .helpers, { $0.openSettingsHelpers() }),
            ("requestSettingsPane(.vault)", .vault, { $0.requestSettingsPane(.vault) }),
        ]
        for request in requests {
            let router = QuickAccessRouter()
            request.ask(router)
            XCTAssertEqual(router.openSettingsPane, request.expected, request.name)
            XCTAssertNil(router.pendingTool, request.name)
            XCTAssertFalse(router.revealOutputInbox, request.name)
            router.clearOpenSettingsPane()
            XCTAssertNil(router.openSettingsPane, request.name)
        }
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
