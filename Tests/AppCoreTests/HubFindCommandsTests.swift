import AppCore
import Combine
import XCTest

@MainActor
final class HubFindCommandsTests: XCTestCase {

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
        XCTAssertEqual(router.requestedToolID, .archiveBrowser)
        XCTAssertEqual(pendingWhenAsked, [true], "the event must come after the request is pending")
        XCTAssertTrue(router.archiveSearchFocusPending, "nothing took it yet: the archive may still be hidden or unbuilt")

        XCTAssertTrue(router.consumeArchiveSearchFocus())
        XCTAssertFalse(router.consumeArchiveSearchFocus())
    }
}
