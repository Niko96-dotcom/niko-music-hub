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

        // The shell hands a claimed request on once the archive is the visible tool; the board and the
        // list read it from the router they get by initializer. The hosted run is ArchiveFindFocusTests.
        let shell = try SourceTestSupport.read("Sources/NikoMusicHub/AppShell/AppShellView.swift")
        XCTAssertTrue(shell.contains("router.deliverArchiveSearchFocus()"))

        let sidebar = try SourceTestSupport.read("Sources/FeatureArchiveBrowser/ArchiveSidebarView.swift")
        XCTAssertTrue(sidebar.contains(".onReceive(router.$archiveSearchFocus.dropFirst())"))
        XCTAssertTrue(sidebar.contains("keyboardFocus = .search"))

        let board = try SourceTestSupport.read("Sources/FeatureArchiveBrowser/ArchiveBoardView.swift")
        XCTAssertTrue(board.contains(".onReceive(router.$archiveSearchFocus.dropFirst())"))
        XCTAssertTrue(board.contains("keyboardFocus = .search"))
    }

    /// Find asks for the archive and its search focus at once; the focus reaches the archive only when the
    /// shell delivers it, one main-queue turn after it selected the archive. Each delivery is a new value.
    func testFindFocusReachesTheArchiveOnlyWhenTheShellDeliversIt() {
        let router = QuickAccessRouter()
        var delivered: [UInt64] = []
        let focus = expectation(description: "the archive receives the search focus")
        focus.expectedFulfillmentCount = 2
        let subscription = router.$archiveSearchFocus.dropFirst().sink { value in
            delivered.append(value)
            focus.fulfill()
        }
        defer { subscription.cancel() }

        router.execute(.focusArchiveSearch)
        XCTAssertEqual(router.requestedToolID, .archiveBrowser)
        XCTAssertEqual(router.archiveSearchFocusRequest, 1)
        XCTAssertEqual(delivered, [], "the request alone must not move the keyboard: the archive may still be hidden")

        DispatchQueue.main.async { router.deliverArchiveSearchFocus() }
        router.execute(.focusArchiveSearch)
        DispatchQueue.main.async { router.deliverArchiveSearchFocus() }
        wait(for: [focus], timeout: 10)

        XCTAssertEqual(router.archiveSearchFocusRequest, 2)
        XCTAssertEqual(delivered, [1, 2], "a repeated Find is a new focus value")
    }
}
