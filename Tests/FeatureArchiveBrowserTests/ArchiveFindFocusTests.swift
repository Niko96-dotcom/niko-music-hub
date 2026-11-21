import AppCore
import AppKit
import CoreTestSupport
import NikoMusicCore
import SwiftUI
import XCTest
@testable import FeatureArchiveBrowser

/// Find (⌘F, ⌥⌘F, Search Archive…) reaches the archive through the router, not a notification and not a
/// main-queue turn: the command leaves one request pending (`archiveSearchFocusPending`) and selects the
/// archive. The archive pane decides it once, the first moment it is the visible tool and can decide: an
/// enabled search field takes the keyboard; a page without one drops the request, as on `main`. It waits only
/// for the pane's first focus after a build and for a load that is still running, and any other event drops
/// it, so no later event can move the keyboard. Each test waits for the window's first responder to change.
@MainActor
final class ArchiveFindFocusTests: XCTestCase {
    /// The pane takes the request in its handlers; a model publish inside a view update would be undefined
    /// behavior, and XCTest records that fault only as a warning. Here it fails the test.
    override func record(_ issue: XCTIssue) {
        guard issue.compactDescription.hasPrefix("Publishing changes from within view updates") else {
            return super.record(issue)
        }
        super.record(XCTIssue(
            type: .assertionFailure,
            compactDescription: "Find changed the archive inside a view update: \(issue.compactDescription)",
            sourceCodeContext: issue.sourceCodeContext
        ))
    }

    func testFindFocusesTheBoardSearchField() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)

        pane.find()

        wait(for: [pane.keyboardInTheSearchField()], timeout: 10)
        XCTAssertTrue(pane.searchHasKeyboard, "Find must put the keyboard in the board's search field")
        XCTAssertFalse(pane.context.router.archiveSearchFocusPending, "the pane took the request")
    }

    func testFindFocusesTheListSearchField() throws {
        let pane = try FindPane(listLayout: true)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)

        pane.find()

        wait(for: [pane.keyboardInTheSearchField()], timeout: 10)
        XCTAssertTrue(pane.searchHasKeyboard, "Find must put the keyboard in the list's search field")
        XCTAssertEqual(pane.model.page.viewMode, .list)
    }

    /// From another tool the archive pane is mounted but hidden. The shell shows it in the same turn as the
    /// command, and the pane takes the keyboard back as it becomes the visible tool; the pending request
    /// comes after that in the same handler, so it wins without any wait between.
    func testFindFromAnotherToolAtTheShellsTimingFocusesTheSearchField() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)
        pane.show(asTheVisibleTool: false)
        wait(for: [pane.keyboardWithTheWindow()], timeout: 10)

        pane.find()
        pane.show(asTheVisibleTool: true)

        wait(for: [pane.keyboardInTheSearchField()], timeout: 10)
        XCTAssertTrue(pane.searchHasKeyboard, "Find from another tool must end in the archive's search field")
    }

    /// The shell builds a pane the first time its tool shows (`ToolPaneCache`). A Find from another tool
    /// before the archive was ever shown comes before the pane exists; the request waits for it.
    func testFindBeforeTheArchivePaneWasEverBuiltFocusesTheSearchField() throws {
        let pane = try FindPane(listLayout: false, findBeforeTheFirstBuild: true)
        defer { pane.close() }

        wait(for: [pane.keyboardInTheSearchField()], timeout: 10)
        XCTAssertTrue(pane.searchHasKeyboard, "the first build must take the pending Find")
        XCTAssertFalse(pane.context.router.archiveSearchFocusPending)
    }

    /// The same, before the first scan: the search field is disabled until the pane's first scan brings the
    /// songs (in the app, the fixture archive is scanned when the pane first shows). The request waits for it.
    func testFindBeforeTheListPaneWasEverBuiltFocusesTheListSearchField() throws {
        let pane = try FindPane(listLayout: true, findBeforeTheFirstBuild: true)
        defer { pane.close() }

        wait(for: [pane.keyboardInTheSearchField()], timeout: 10)
        XCTAssertTrue(pane.searchHasKeyboard, "the list's first build must take the pending Find")
    }

    func testFindBeforeTheFirstScanFocusesTheSearchFieldOnceTheSongsArrive() throws {
        let pane = try FindPane(listLayout: false, findBeforeTheFirstBuild: true, scannedBeforeTheFirstBuild: false)
        defer { pane.close() }

        wait(for: [pane.keyboardInTheSearchField()], timeout: 30)
        XCTAssertTrue(pane.searchHasKeyboard, "the pending Find must wait for the songs, not be spent on a disabled field")
        XCTAssertFalse(pane.model.songs.isEmpty)
    }

    // MARK: - Decided once: no later event takes it

    /// A song detail has no search field: Find is dropped there, so Back (or Esc) later leaves the keyboard
    /// in the archive and Space still plays.
    func testFindInASongDetailIsDroppedAndBackLeavesTheKeyboardInTheArchive() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)
        pane.openDetail()

        pane.find()
        XCTAssertFalse(pane.context.router.archiveSearchFocusPending, "Find in a song detail is decided at once: dropped")
        pane.backToTheBoard()
        wait(for: [pane.keyboardInThePane()], timeout: 10)

        XCTAssertFalse(pane.searchHasKeyboard, "Back must not move the keyboard into the search field")
        pane.assertAFreshFindStillFocusesTheSearchField()
    }

    func testFindInASongDetailThenAnotherToolAndBackLeavesTheKeyboardInTheArchive() throws {
        let pane = try FindPane(listLayout: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)
        pane.openDetail()
        pane.find()

        pane.show(asTheVisibleTool: false)
        wait(for: [pane.keyboardWithTheWindow()], timeout: 10)
        pane.show(asTheVisibleTool: true)
        wait(for: [pane.keyboardInThePane()], timeout: 10)
        pane.backToTheBoard()

        XCTAssertFalse(pane.context.router.archiveSearchFocusPending)
        XCTAssertFalse(pane.searchHasKeyboard, "coming back and pressing Back must not move the keyboard into search")
        pane.assertAFreshFindStillFocusesTheSearchField()
    }

    /// No folder, so no load is on its way: Find is dropped, and songs that arrive later do not take it.
    func testFindWithNoSongsAndNoLoadIsDroppedAndLaterSongsLeaveTheKeyboard() throws {
        let pane = try FindPane(listLayout: false, withArchiveFolder: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)

        pane.find()
        XCTAssertFalse(pane.context.router.archiveSearchFocusPending, "with no songs and no load, Find is dropped")
        try pane.addTheArchiveFolderAndScan()

        XCTAssertFalse(pane.searchHasKeyboard, "the songs arriving later must not move the keyboard into search")
        pane.assertAFreshFindStillFocusesTheSearchField()
    }

    /// The narrow list shows the detail in place of the list column: no search field, so Find is dropped and
    /// "Back to Songs" brings the list back without moving the keyboard.
    func testFindInTheNarrowListDetailIsDroppedAndBackToSongsLeavesTheKeyboard() throws {
        let pane = try FindPane(listLayout: true, width: 700, openingTheDetailFirst: true)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)

        pane.find()
        XCTAssertFalse(pane.context.router.archiveSearchFocusPending, "the narrow list's detail has no search field")
        pane.backToSongs()

        XCTAssertFalse(pane.searchHasKeyboard, "Back to Songs must not move the keyboard into search")
        pane.assertAFreshFindStillFocusesTheSearchField()
    }

    /// A Find that waits for the first load ends when the person picks another tool first.
    func testFindWaitingForTheFirstLoadIsDroppedWhenAnotherToolComesFirst() throws {
        let pane = try FindPane(listLayout: false, findBeforeTheFirstBuild: true, scannedBeforeTheFirstBuild: false)
        defer { pane.close() }
        wait(for: [pane.keyboardInThePane()], timeout: 10)
        XCTAssertTrue(pane.context.router.archiveSearchFocusPending, "it waits: the first scan is on its way")

        pane.show(asTheVisibleTool: false)
        wait(for: [pane.keyboardWithTheWindow()], timeout: 10)

        XCTAssertFalse(pane.context.router.archiveSearchFocusPending, "another tool came first: the request is dropped")
    }
}

/// The archive pane in a window, as the shell mounts it, with the command's half of Find.
@MainActor
private final class FindPane {
    let context = TestToolContext.make()
    let model: ArchiveBrowserViewModel
    private let window: NSWindow
    private var host: NSHostingView<PaneRoot>?
    private var observations: [NSKeyValueObservation] = []

    /// With `findBeforeTheFirstBuild` the Find comes before the pane exists, as from another tool before
    /// the archive was ever shown; otherwise the pane is built and shown at once. Without
    /// `scannedBeforeTheFirstBuild` the pane's first appearance scans the archive itself; without
    /// `withArchiveFolder` the library is empty and no load comes.
    init(
        listLayout: Bool,
        findBeforeTheFirstBuild: Bool = false,
        scannedBeforeTheFirstBuild: Bool = true,
        withArchiveFolder: Bool = true,
        width: CGFloat = 1100,
        openingTheDetailFirst: Bool = false
    ) throws {
        model = ArchiveBrowserViewModel(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        // The fixture archive's songs enable the search field; with a folder and songs the pane's
        // first appearance neither clears nor rescans the catalog.
        try CubaseFixtures.ensureGenerated()
        model.completeArchiveOnboarding()
        if withArchiveFolder {
            model.addRoots([CubaseFixtures.archiveRoot])
            if scannedBeforeTheFirstBuild {
                model.scanSync()
                XCTAssertFalse(model.songs.isEmpty, "the fixture archive scan found no songs")
            }
        }
        if listLayout { model.setBrowseLayout(list: true) }
        if openingTheDetailFirst, let song = model.songs.first { model.openSongDetail(song) }
        window = KeyTestWindow(contentRect: CGRect(x: 0, y: 0, width: width, height: 700),
                               styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        if findBeforeTheFirstBuild { find() }
        let host = NSHostingView(rootView: PaneRoot(context: context, model: model, isActiveTool: true))
        self.host = host
        window.contentView = host
    }

    /// What the command does: it asks the router; the router's tool request makes the shell show the archive.
    func find() {
        context.router.execute(.focusArchiveSearch)
    }

    func openDetail() {
        guard let song = model.songs.first else { return XCTFail("no song to open") }
        model.openSongDetail(song)
    }

    func backToTheBoard() {
        model.showBoard()
    }

    /// The narrow list's "Back to Songs".
    func backToSongs() {
        model.clearSelection(stopPlayback: false)
    }

    func addTheArchiveFolderAndScan() throws {
        model.addRoots([CubaseFixtures.archiveRoot])
        model.scanSync()
        XCTAssertFalse(model.songs.isEmpty, "the fixture archive scan found no songs")
    }

    /// The control for a test that shows nothing happened: a new Find, from another tool and back, still
    /// reaches the search field, so the page could take one.
    func assertAFreshFindStillFocusesTheSearchField(file: StaticString = #filePath, line: UInt = #line) {
        show(asTheVisibleTool: false)
        XCTWaiter().wait(for: [keyboardWithTheWindow()], timeout: 10)
        find()
        show(asTheVisibleTool: true)
        let reached = XCTWaiter().wait(for: [keyboardInTheSearchField()], timeout: 10)
        XCTAssertEqual(reached, .completed, "a fresh Find did not reach the search field", file: file, line: line)
    }

    /// What the shell does when the selected tool changes: the pane stays mounted and is shown or hidden.
    func show(asTheVisibleTool visible: Bool) {
        host?.rootView = PaneRoot(context: context, model: model, isActiveTool: visible)
    }

    /// The field editor of a search field inside the pane has the keyboard.
    var searchHasKeyboard: Bool {
        guard let editor = window.firstResponder as? NSTextView, editor.isFieldEditor, let host else { return false }
        return (editor.delegate as? NSView)?.isDescendant(of: host) == true
    }

    func keyboardInThePane() -> XCTestExpectation {
        firstResponder("the shown pane takes the keyboard") { [weak self] responder in
            guard let host = self?.host, let view = responder as? NSView else { return false }
            return view.isDescendant(of: host) && !Self.isFieldEditor(responder)
        }
    }

    func keyboardWithTheWindow() -> XCTestExpectation {
        firstResponder("the hidden pane gives the keyboard up") { [weak self] responder in
            responder === self?.window
        }
    }

    func keyboardInTheSearchField() -> XCTestExpectation {
        firstResponder("Find puts the keyboard in the search field") { responder in
            Self.isFieldEditor(responder)
        }
    }

    func close() {
        observations.removeAll()
        window.close()
    }

    private static func isFieldEditor(_ responder: NSResponder?) -> Bool {
        (responder as? NSTextView)?.isFieldEditor == true
    }

    /// Fulfilled as soon as the window's first responder satisfies `holds`: now, or at a later change.
    private func firstResponder(_ description: String, _ holds: @escaping @MainActor (NSResponder?) -> Bool) -> XCTestExpectation {
        let reached = XCTestExpectation(description: description)
        reached.assertForOverFulfill = false
        observations.append(window.observe(\.firstResponder, options: [.initial, .new]) { window, _ in
            MainActor.assumeIsolated {
                if holds(window.firstResponder) { reached.fulfill() }
            }
        })
        return reached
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
