import AppCore
import Combine
import XCTest

@MainActor
final class HubFindCommandsTests: XCTestCase {

    func testFindMenuSourceContract() throws {
        let commands = try SourceTestSupport.read("Sources/NikoMusicHub/Commands/HubFindCommands.swift")
        XCTAssertTrue(commands.contains("CommandGroup(after: .pasteboard)"))
        XCTAssertTrue(commands.contains("Button(\"Find\")"))
        XCTAssertTrue(commands.contains(".keyboardShortcut(\"f\", modifiers: .command)"))
        XCTAssertTrue(commands.contains("Button(\"Jump to Search Field\")"))
        XCTAssertTrue(commands.contains(".keyboardShortcut(\"f\", modifiers: [.command, .option])"))
        XCTAssertTrue(commands.contains("router.execute(.focusArchiveSearch)"))
        XCTAssertTrue(commands.contains("openWindow(id: \"main\")"))

        let app = try SourceTestSupport.read("Sources/NikoMusicHub/NikoMusicHubApp.swift")
        XCTAssertTrue(app.contains("HubFindCommands(router:"))

        let field = try SourceTestSupport.read("Sources/FeatureArchiveBrowser/ArchiveSearchTextField.swift")
        XCTAssertTrue(field.contains(".focused($keyboardFocus, equals: .search)"))

        // The shell only selects the archive (the router's tool request). The request stays pending until
        // the archive pane takes it, in one place after its own focus. The hosted run is ArchiveFindFocusTests.
        let shell = try SourceTestSupport.read("Sources/NikoMusicHub/AppShell/AppShellView.swift")
        XCTAssertFalse(shell.contains("archiveSearchFocus"), "the shell no longer times the focus")

        let pane = try SourceTestSupport.read("Sources/FeatureArchiveBrowser/ArchiveBrowserView.swift")
        XCTAssertTrue(pane.contains(".onReceive(router.archiveSearchFocusRequests)"))
        XCTAssertTrue(pane.contains("router.consumeArchiveSearchFocus()"))
        XCTAssertTrue(pane.contains("keyboardFocus = .search"))
    }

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
