import NikoMusicCore
@testable import FeatureArchiveBrowser
import XCTest

/// How a song's workflow status reads: the board card's move actions and the status history rows.
@MainActor
final class SongWorkflowStatusPresentationTests: XCTestCase {
    func testBoardCardExposesMoveAccessibilityActionNames() {
        XCTAssertEqual(
            SongWorkflowActions.accessibilityActionNames,
            [
                "Move to Songstarter/Beat",
                "Move to Song",
                "Move to Session Prod",
                "Move to Prod",
                "Move to Waiting Feedback",
                "Move to Feedback Todo",
                "Move to Done",
                "Clear Status",
            ]
        )
        XCTAssertEqual(SongWorkflowActions.clearStatusMenuTitle, "No Status")
        XCTAssertEqual(SongWorkflowActions.songMenuTitle, "Move to…")
        XCTAssertEqual(SongWorkflowActions.moveAccessibilityName(for: .prod), "Move to Prod")
    }

    func testRowsShowNewestChangeFirstWithStableIDs() {
        let older = Date(timeIntervalSinceReferenceDate: 1_000)
        let newer = Date(timeIntervalSinceReferenceDate: 2_000)
        let history = [
            WorkflowStatusChange(songID: "/tmp/a", fromStatus: nil, toStatus: .prod, changedAt: older),
            WorkflowStatusChange(songID: "/tmp/a", fromStatus: .prod, toStatus: .done, changedAt: older),
            WorkflowStatusChange(songID: "/tmp/a", fromStatus: .done, toStatus: .prod, changedAt: newer),
        ]

        let rows = SongStatusHistoryList(history: history).rows

        XCTAssertEqual(rows.map(\.change.changedAt), [newer, older, older])
        XCTAssertEqual(rows.map(\.change.toStatus), [.prod, .done, .prod])
        XCTAssertEqual(rows.map(\.id), ["2000.0#0", "1000.0#1", "1000.0#0"])
    }
}
