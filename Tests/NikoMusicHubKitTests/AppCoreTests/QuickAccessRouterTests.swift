import NikoMusicHubKit
import Combine
import XCTest

@MainActor
final class QuickAccessRouterTests: XCTestCase {

    // MARK: - .openTool routing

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
