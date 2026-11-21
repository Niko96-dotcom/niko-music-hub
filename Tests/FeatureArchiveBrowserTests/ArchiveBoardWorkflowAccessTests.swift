import NikoMusicCore
import XCTest
@testable import FeatureArchiveBrowser

final class ArchiveBoardWorkflowAccessTests: XCTestCase {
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
}
