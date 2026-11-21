import AppCore
import XCTest

final class MenuBarDividerLogicTests: XCTestCase {
    private let entries = MenuBarMenuModel.menuBarEntries

    private func entry(_ id: String, in entries: [QuickAccessEntry]) throws -> QuickAccessEntry {
        try XCTUnwrap(entries.first { $0.id == id }, "No entry '\(id)'")
    }

    // MARK: - Divider absent when no tool rows (MBAR-04 degenerate case)

    func testNoDividerBeforeOutputInboxWithoutToolRows() throws {
        let withoutTools = entries.filter {
            if case .openTool = $0.command { return false }
            return true
        }
        XCTAssertEqual(withoutTools.map(\.id), ["open-app", "search-archive", "output-inbox", "quit-app"])
        let inbox = try entry("output-inbox", in: withoutTools)
        XCTAssertFalse(
            MenuBarMenuModel.shouldShowDivider(before: inbox, in: withoutTools),
            "Divider must be omitted when no openTool rows precede Output Inbox"
        )
    }

    // MARK: - Divider present when tool rows precede inbox

    func testDividerShownWhenToolRowsPrecedeOutputInbox() throws {
        XCTAssertTrue(
            MenuBarMenuModel.shouldShowDivider(before: try entry("output-inbox", in: entries), in: entries),
            "Divider must appear when at least one openTool row precedes Output Inbox"
        )
    }

    // MARK: - Divider not triggered by non-inbox entries

    func testNoDividerForOpenToolEntry() throws {
        XCTAssertFalse(
            MenuBarMenuModel.shouldShowDivider(before: try entry("bpm-tapper", in: entries), in: entries),
            "Divider must not be placed before a production tool row"
        )
    }

    func testDividerAfterOpenApp() throws {
        XCTAssertTrue(
            MenuBarMenuModel.shouldShowDivider(before: try entry("search-archive", in: entries), in: entries),
            "Divider must follow Open Niko Music Hub"
        )
        XCTAssertFalse(MenuBarMenuModel.shouldShowDivider(before: try entry("archive-browser", in: entries), in: entries))
    }

    func testDividerBeforeQuit() throws {
        XCTAssertTrue(MenuBarMenuModel.shouldShowDivider(before: try entry("quit-app", in: entries), in: entries))
    }
}
