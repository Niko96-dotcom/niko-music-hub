import AppCore
import XCTest

final class QuickAccessCommandTests: XCTestCase {

    // MARK: - QuickAccessCommand enum

    func testCommandIsHashable() {
        let a = QuickAccessCommand.openTool(.audioRecorder)
        let b = QuickAccessCommand.openTool(.audioRecorder)
        let c = QuickAccessCommand.openTool(.wavConverter)
        XCTAssertEqual(a, b)
        XCTAssertNotEqual(a, c)
    }

    func testFocusArchiveSearchMapsFormerRestoreProjectCommand() {
        XCTAssertEqual(QuickAccessCommand.restoreProject, .focusArchiveSearch)
    }
}
