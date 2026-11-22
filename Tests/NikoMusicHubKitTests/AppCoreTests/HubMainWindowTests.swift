@testable import NikoMusicHubKit
import XCTest

/// The main window's title, and how the Dock reveals it.
///
/// The Dock menu and a Dock click reveal the main window through every `openWindow` that is held: the Tools
/// menu commands' (they exist with no window open) and each open window's. Until 2026-11-09 the open windows
/// answered a notification instead; their actions are the same fallback without one.
@MainActor
final class HubMainWindowTests: XCTestCase {
    func testMainWindowTitleUsesToolTitleOrAppFallback() {
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: .archiveBrowser), "Archive Browser")
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: .downloader), "Downloader")
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: nil), "Niko Music Hub")
        // Clears the repositioned lights (zoom ends ~85) + 14pt gap.
        XCTAssertEqual(HubShellLayout.titleBarLeadingInset, 99)
        XCTAssertEqual(HubShellLayout.trafficAxisX, 31)
    }

    func testWithNoWindowOpenTheToolsCommandsOpenTheMainWindow() {
        let reveal = HubMainWindowReveal()
        var opened: [String] = []
        reveal.keep(opener: { opened.append($0) }, from: .toolsCommands)

        XCTAssertEqual(reveal.openMainWindow(), [.toolsCommands])
        XCTAssertEqual(opened, [HubMainWindowIdentity.sceneID])
    }

    /// The main window closed and only Help open, before the Tools commands handed their action: Help's opens it.
    func testWithOnlyTheHelpWindowOpenItsActionOpensTheMainWindow() {
        let reveal = HubMainWindowReveal()
        var opened: [String] = []
        reveal.keep(opener: { opened.append("help → \($0)") }, from: .helpWindow)

        XCTAssertEqual(reveal.openMainWindow(), [.helpWindow])
        XCTAssertEqual(opened, ["help → \(HubMainWindowIdentity.sceneID)"])
    }

    func testEveryHeldActionIsAskedAndAClosedWindowIsNot() {
        let reveal = HubMainWindowReveal()
        var opened: [HubMainWindowReveal.Source] = []
        reveal.keep(opener: { _ in opened.append(.toolsCommands) }, from: .toolsCommands)
        reveal.keep(opener: { _ in opened.append(.helpWindow) }, from: .helpWindow)
        reveal.keep(opener: { _ in opened.append(.settingsWindow) }, from: .settingsWindow)
        reveal.forget(.settingsWindow)

        XCTAssertEqual(reveal.openMainWindow(), [.toolsCommands, .helpWindow])
        XCTAssertEqual(opened, [.toolsCommands, .helpWindow], "the closed Settings window's action is not asked")
    }

    func testANewerActionFromTheSameSourceReplacesTheOlderOne() {
        let reveal = HubMainWindowReveal()
        var opened: [String] = []
        reveal.keep(opener: { _ in opened.append("first") }, from: .mainWindow)
        reveal.keep(opener: { _ in opened.append("reopened") }, from: .mainWindow)

        reveal.openMainWindow()
        XCTAssertEqual(opened, ["reopened"])
    }
}
