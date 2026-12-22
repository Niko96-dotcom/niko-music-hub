import NikoMusicHubKit
import XCTest

final class MenuBarMenuModelTests: XCTestCase {
    private let entries = MenuBarMenuModel.menuBarEntries


    // MARK: - Dividers

    func testDividersFollowOpenAppAndFrameTheToolRows() throws {
        let cases: [(entry: String, divider: Bool, why: String)] = [
            ("search-archive", true, "Divider must follow Open Niko Music Hub"),
            ("archive-browser", false, "no divider between Search Archive and the first tool row"),
            ("bpm-tapper", false, "Divider must not be placed before a production tool row"),
            ("output-inbox", true, "Divider must appear when at least one openTool row precedes Output Inbox"),
            ("quit-app", true, "Divider must come before Quit"),
        ]
        for testCase in cases {
            let entry = try XCTUnwrap(entries.first { $0.id == testCase.entry }, "No entry '\(testCase.entry)'")
            XCTAssertEqual(MenuBarMenuModel.shouldShowDivider(before: entry, in: entries), testCase.divider, testCase.why)
        }
    }

    /// MBAR-04 degenerate case: with no tool rows, Output Inbox gets no divider of its own.
    func testNoDividerBeforeOutputInboxWithoutToolRows() throws {
        let withoutTools = entries.filter {
            if case .openTool = $0.command { return false }
            return true
        }
        XCTAssertEqual(withoutTools.map(\.id), ["open-app", "search-archive", "output-inbox", "quit-app"])
        let inbox = try XCTUnwrap(withoutTools.first { $0.id == "output-inbox" })
        XCTAssertFalse(
            MenuBarMenuModel.shouldShowDivider(before: inbox, in: withoutTools),
            "Divider must be omitted when no openTool rows precede Output Inbox"
        )
    }

    // MARK: - Dock menu

    func testDockEntriesAreOpenThenToolsInSidebarOrderThenInbox() {
        let dock = MenuBarMenuModel.dockEntries
        XCTAssertEqual(dock.first?.command, .openApp)
        XCTAssertEqual(dock.first?.label, "Open Niko Music Hub")
        XCTAssertEqual(
            dock.map(\.id),
            ["open-app", "archive-browser", "bpm-tapper", "wav-converter", "audio-recorder", "downloader", "stem-separation", "output-inbox"]
        )
        XCTAssertEqual(dock.last?.command, .revealOutputInbox)
        XCTAssertFalse(dock.contains { $0.id == "settings" })
        XCTAssertFalse(dock.contains { $0.command == .quitApp })
        for tool in HubTool.allCases {
            let entry = dock.first { $0.id == tool.rawValue }
            XCTAssertEqual(entry?.label, tool.title)
            XCTAssertEqual(entry?.systemImage, tool.systemImage)
            XCTAssertEqual(entry?.command, .openTool(tool))
        }
    }
}
