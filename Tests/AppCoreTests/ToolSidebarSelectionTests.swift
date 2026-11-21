import AppCore
import SwiftUI
import XCTest

final class ToolSidebarSelectionTests: XCTestCase {
    func testSelectedToolSpeaksSelectedNotShortLabel() {
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: true), "Selected")
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: false), "")
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: true), .isSelected)
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: false), [])
    }

    /// Arrow keys cycle the tools in sidebar order; Helper Tools and Settings are not tools.
    func testArrowKeysCycleTheToolsInSidebarOrder() {
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: .archiveBrowser), .bpmTapper)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .right, selected: .wavConverter), .audioRecorder)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: .stemSeparation), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .up, selected: .archiveBrowser), .stemSeparation)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .left, selected: .bpmTapper), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: nil), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .up, selected: nil), .stemSeparation)
    }
}
