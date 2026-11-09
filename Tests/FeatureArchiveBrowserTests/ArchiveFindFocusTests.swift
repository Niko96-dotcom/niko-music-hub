import AppCore
import AppKit
import NikoMusicCore
import SwiftUI
import XCTest
@testable import FeatureArchiveBrowser

/// Find (⌘F, ⌥⌘F, Search Archive…) reaches the archive through the router, not a notification: the shell
/// claims the request, selects the archive and one main-queue turn later hands it on
/// (`QuickAccessRouter.deliverArchiveSearchFocus()`). The board and the list read the router they get by
/// initializer and put the keyboard in their search field. Each test waits for that focus change.
@MainActor
final class ArchiveFindFocusTests: XCTestCase {
    func testFindFocusesTheBoardSearchField() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }

        pane.find()

        XCTAssertTrue(pane.waitForSearchFocus(), "Find must put the keyboard in the board's search field; it is in \(pane.keyboardOwner)")
        XCTAssertEqual(pane.model.page.viewMode, .board)
    }

    func testFindFocusesTheListSearchField() throws {
        let pane = try FindPane(listLayout: true)
        defer { pane.close() }

        pane.find()

        XCTAssertTrue(pane.waitForSearchFocus(), "Find must put the keyboard in the list's search field; it is in \(pane.keyboardOwner)")
        XCTAssertEqual(pane.model.page.viewMode, .list)
    }

    /// From another tool the archive pane is mounted but hidden. The shell shows it first, and the pane takes
    /// the keyboard back as it becomes the visible tool; the delivery after that moves it to the search field.
    func testFindFromAnotherToolFocusesTheSearchFieldOnceTheArchiveShows() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }
        XCTAssertTrue(pane.showAnotherTool(), "the hidden archive pane must give the keyboard up")

        pane.find(showingArchiveFirst: true)

        XCTAssertTrue(pane.waitForSearchFocus(), "Find from another tool must end in the archive's search field; it is in \(pane.keyboardOwner)")
    }
}

/// The archive pane in a window, as the shell mounts it, with the shell's half of Find.
@MainActor
private final class FindPane {
    let context = TestToolContext.make()
    let model: ArchiveBrowserViewModel
    private let window: NSWindow
    private let host: NSHostingView<PaneRoot>

    init(listLayout: Bool) throws {
        model = ArchiveBrowserViewModel(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        // The fixture archive's songs enable the search field; with a folder and songs the pane's
        // first appearance neither clears nor rescans the catalog.
        try CubaseFixtures.ensureGenerated()
        model.addRoots([CubaseFixtures.archiveRoot])
        model.scanSync()
        XCTAssertFalse(model.songs.isEmpty, "the fixture archive scan found no songs")
        if listLayout { model.setBrowseLayout(list: true) }
        window = KeyTestWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: PaneRoot(context: context, model: model, isActiveTool: true))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        // The shown pane takes the keyboard when it appears.
        let settled = waitUntil { [self] in (window.firstResponder as? NSView)?.isDescendant(of: host) == true }
        XCTAssertTrue(settled, "the hosted archive pane did not take the keyboard")
        XCTAssertTrue(waitUntil { [self] in Self.enabledTextFields(in: host) > 0 }, "the search field is not enabled")
        XCTAssertFalse(searchHasKeyboard)
    }

    private static func enabledTextFields(in view: NSView) -> Int {
        let own = (view as? NSTextField).map { $0.isEditable && $0.isEnabled ? 1 : 0 } ?? 0
        return view.subviews.reduce(own) { $0 + enabledTextFields(in: $1) }
    }

    /// Another tool is selected: the pane stays mounted, hidden, and gives the keyboard up.
    func showAnotherTool() -> Bool {
        host.rootView = PaneRoot(context: context, model: model, isActiveTool: false)
        return waitUntil { [self] in window.firstResponder === window }
    }

    /// The field editor of a search field inside the pane has the keyboard.
    var searchHasKeyboard: Bool {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor else { return false }
        return (editor.delegate as? NSView)?.isDescendant(of: host) == true
    }

    /// What Find does: the command's request, then the shell's delivery one main-queue turn later
    /// (`AppShellView`). When another tool was selected, the shell shows the archive first; the delivery
    /// comes once the shown pane has taken the keyboard back.
    func find(showingArchiveFirst: Bool = false) {
        context.router.execute(.focusArchiveSearch)
        if showingArchiveFirst {
            host.rootView = PaneRoot(context: context, model: model, isActiveTool: true)
            let shown = waitUntil { [self] in (window.firstResponder as? NSView)?.isDescendant(of: host) == true }
            XCTAssertTrue(shown, "the shown archive pane did not take the keyboard back")
        }
        let router = context.router
        DispatchQueue.main.async { router.deliverArchiveSearchFocus() }
    }

    /// What has the keyboard, for a failure message.
    var keyboardOwner: String {
        let responder = window.firstResponder
        let field = (responder as? NSTextView)?.delegate
        return "\(String(describing: responder)), editing \(String(describing: field))"
    }

    func waitForSearchFocus() -> Bool {
        waitUntil { [self] in searchHasKeyboard }
    }

    func close() {
        window.close()
    }

    /// Runs the main run loop until `condition` holds, or 10 s pass on a loaded machine.
    private func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        return condition()
    }
}

/// A test process is not the active app, so AppKit makes no window key. Without a key window SwiftUI did not
/// move the keyboard into the search field of a pane shown again after another tool; this window reads as key,
/// as the main window does in the app.
private final class KeyTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

private struct PaneRoot: View {
    let context: ToolContext
    let model: ArchiveBrowserViewModel
    let isActiveTool: Bool

    var body: some View {
        ArchiveBrowserView(context: context, viewModel: model)
            .environment(\.hubToolIsActive, isActiveTool)
    }
}
