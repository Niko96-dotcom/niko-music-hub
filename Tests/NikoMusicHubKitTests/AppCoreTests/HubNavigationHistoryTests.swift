import NikoMusicHubKit
import XCTest

@MainActor
final class HubNavigationHistoryTests: XCTestCase {
    func testRecordCollapsesDuplicatesAndTruncatesForward() {
        let history = HubNavigationHistory()
        history.record(toolID: .bpmTapper)
        history.record(toolID: .bpmTapper)
        history.record(toolID: .wavConverter, route: "x")
        XCTAssertEqual(history.entries.count, 2)
        XCTAssertTrue(history.canGoBack)
        XCTAssertFalse(history.canGoForward)

        XCTAssertEqual(history.goBack()?.toolID, .bpmTapper)
        XCTAssertTrue(history.canGoForward)
        history.record(toolID: .audioRecorder)
        XCTAssertEqual(history.entries.map(\.toolID), [.bpmTapper, .audioRecorder])
        XCTAssertFalse(history.canGoForward)
    }

    func testToolSwitchUsesLastKnownRoute() {
        let history = HubNavigationHistory()
        history.noteArchiveRoute("list:9")
        history.record(toolID: .bpmTapper)
        history.record(toolID: .archiveBrowser)
        XCTAssertEqual(history.current?.route, "list:9")
    }
}
