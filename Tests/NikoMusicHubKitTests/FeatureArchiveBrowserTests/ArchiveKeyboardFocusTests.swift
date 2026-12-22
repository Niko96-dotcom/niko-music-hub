@testable import NikoMusicHubKit
import AppKit
import Combine
import CoreTestSupport
import NikoMusicCore
import SwiftUI
import XCTest

/// The archive's keyboard shortcuts (Esc, Return, Space, arrows) need keyboard
/// focus in the archive pane. A click on a card claims it; a page change that
/// does not come from a click must not leave the keyboard elsewhere.
@MainActor
final class ArchiveKeyboardFocusTests: XCTestCase {
    /// SwiftUI runs a key action inside a view update, and a model change published there is undefined
    /// behavior: the app logged that fault on every Esc and Return in the archive (live check, 2026-10-27).
    /// XCTest records the fault only as a warning; here it fails the test. The keys change the page after
    /// the update (`KeyPress.Result.handledAfterViewUpdate`).
    override func record(_ issue: XCTIssue) {
        guard issue.compactDescription.hasPrefix("Publishing changes from within view updates") else {
            return super.record(issue)
        }
        super.record(XCTIssue(
            type: .assertionFailure,
            compactDescription: "A key changed the archive inside a view update: \(issue.compactDescription)",
            sourceCodeContext: issue.sourceCodeContext
        ))
    }

    /// VoiceOver's "Open song detail" (like the Song menu or history Back/Forward)
    /// opens the detail without a click. Esc must still return to the board.
    func testEscClosesADetailOpenedWithoutAClick() async throws {
        let context = TestToolContext.make()
        let model = ArchiveLibraryStore(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        let song = Song(folderPath: URL(fileURLWithPath: "/fixture/keyboard-focus/Song", isDirectory: true),
                        originalFolderName: "Focus Song", displayTitle: "Focus Song")
        model.applyCatalogEdit(.load([song]))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArchiveBrowserView(context: context, viewModel: model)
            .environment(\.hubToolIsActive, true))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        spin()
        // No click since launch: nothing in the archive has the keyboard (the window
        // itself is the first responder).
        window.makeFirstResponder(nil)
        spin()
        XCTAssertTrue(window.firstResponder === window)

        model.openSongDetail(song) // what the card's "Open song detail" action calls
        XCTAssertEqual(model.page.viewMode, .boardDetail)
        // The page change reaches the view on its next update; with the fix the archive takes
        // the keyboard again. Without it this wait runs out and Esc goes nowhere.
        try await waitForArchiveKeyboard(in: window, host: host)

        window.sendEvent(try escapeKey(in: window))
        try await waitUntil("Esc to return to the board", on: model.page) { model.page.viewMode == .board }

        XCTAssertEqual(model.page.viewMode, .board, "Esc must leave a detail that was opened without a click")
    }

    private func escapeKey(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
    }

    /// Lets the hosted view render once after it is put in the window.
    private func spin(_ seconds: TimeInterval = 0.2) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    /// The window's first-responder changes (KVO), including the current one.
    private func firstResponderChanges(of window: NSWindow) -> AnyPublisher<Void, Never> {
        window.publisher(for: \.firstResponder).map { _ in () }.eraseToAnyPublisher()
    }

    /// Waits until a view inside the archive's host has the keyboard.
    private func waitForArchiveKeyboard(
        in window: NSWindow,
        host: NSView,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        try await waitUntil("the archive to take the keyboard", onEachOf: firstResponderChanges(of: window),
                            file: file, line: line) {
            (window.firstResponder as? NSView)?.isDescendant(of: host) == true
        }
    }
}
