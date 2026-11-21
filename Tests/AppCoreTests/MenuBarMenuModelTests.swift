import AppCore
import XCTest

final class MenuBarMenuModelTests: XCTestCase {
    private let entries = MenuBarMenuModel.menuBarEntries

    // MARK: - Menu bar extra (ROUT-01..06)

    func testMenuBarEntriesKeepTheirCuratedOrder() {
        XCTAssertEqual(
            entries.map(\.id),
            ["open-app", "search-archive", "archive-browser", "audio-recorder", "wav-converter", "bpm-tapper", "downloader", "stem-separation", "output-inbox", "quit-app"]
        )
        let tools = entries.compactMap { entry -> HubTool? in
            if case .openTool(let tool) = entry.command { return tool }
            return nil
        }
        XCTAssertEqual(tools, [.archiveBrowser, .audioRecorder, .wavConverter, .bpmTapper, .downloader, .stemSeparation])
        XCTAssertEqual(entries.filter { $0.id == $0.id.lowercased() }.count, entries.count)
        XCTAssertFalse(entries.contains { $0.id == "settings" || $0.label == "Settings" })
        XCTAssertFalse(entries.contains { $0.label == "Restore Project…" })
    }

    func testOpenAndSearchArchiveLead() throws {
        XCTAssertEqual(entries[0].label, "Open Niko Music Hub")
        XCTAssertEqual(entries[0].systemImage, "macwindow")
        XCTAssertEqual(entries[0].command, .openApp)
        XCTAssertEqual(entries[1].label, "Search Archive…")
        XCTAssertEqual(entries[1].systemImage, "arrow.uturn.backward.circle")
        XCTAssertEqual(entries[1].command, .focusArchiveSearch)
    }

    func testQuitEntryIsLast() throws {
        let quit = try XCTUnwrap(entries.last)
        XCTAssertEqual(quit.id, "quit-app")
        XCTAssertEqual(quit.label, "Quit Niko Music Hub")
        XCTAssertEqual(quit.systemImage, "power")
        XCTAssertEqual(quit.command, .quitApp)
    }

    func testToolRowsMapLabelSymbolAndCommand() throws {
        let expected: [(String, String, String, HubTool)] = [
            ("archive-browser", "Archive Browser", "music.note.list", .archiveBrowser),
            ("audio-recorder", "Audio Recorder", "waveform.circle", .audioRecorder),
            ("wav-converter", "WAV Converter", "arrow.triangle.2.circlepath", .wavConverter),
            ("bpm-tapper", "BPM Tapper", "metronome", .bpmTapper),
            ("downloader", "Downloader", "arrow.down.circle", .downloader),
            ("stem-separation", "Stem Separation", "waveform.path", .stemSeparation),
        ]
        for (id, label, symbol, tool) in expected {
            let entry = try XCTUnwrap(entries.first { $0.id == id }, id)
            XCTAssertEqual(entry.label, label, id)
            XCTAssertEqual(entry.systemImage, symbol, id)
            XCTAssertEqual(entry.command, .openTool(tool), id)
        }
    }

    func testOutputInboxRowMapsCorrectly() throws {
        let inbox = try XCTUnwrap(entries.first { $0.id == "output-inbox" })
        XCTAssertEqual(inbox.label, "Output Inbox")
        XCTAssertEqual(inbox.systemImage, "tray.and.arrow.down")
        XCTAssertEqual(inbox.command, .revealOutputInbox)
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
