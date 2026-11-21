import NikoMusicCore
import XCTest
@testable import FeatureArchiveBrowser

final class SongItemCommandsTests: XCTestCase {
    func testMenuOrder() {
        XCTAssertEqual(
            SongItemCommand.menuOrder,
            [.openProject, .playPreview, .revealInFinder, .workflowStatus]
        )
        XCTAssertEqual(
            SongItemCommand.allCases,
            [.openProject, .playPreview, .pausePreview, .revealInFinder, .workflowStatus]
        )
        XCTAssertFalse(
            SongItemCommand.menuOrder.contains(.pausePreview),
            "Pause occupies the Play Preview slot rather than a separate menu row"
        )
    }

    func testPlayTitleDependsOnSession() {
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: false), "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: true), "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.openProject, "Open Project")
        XCTAssertEqual(SongItemCommandCopy.playPreview, "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.pausePreview, "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.revealInFinder, "Reveal in Finder")
    }
}
