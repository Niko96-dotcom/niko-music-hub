import AppKit
import Combine
import SwiftUI
@testable import FeatureArchiveBrowser
import XCTest

@MainActor
final class ArchiveShortcutFocusPolicyTests: XCTestCase {
    func testSearchAndMetadataEditorsKeepPrintableKeysEvenWithStaleContainerFocus() {
        let fieldEditor = NSTextView()
        fieldEditor.isFieldEditor = true
        for responder: NSResponder in [fieldEditor, NSTextView(), NSTextField(), NSSearchField()] {
            XCTAssertFalse(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true, firstResponder: responder))
        }
    }

    func testFocusedArchiveKeepsSongShortcutsOutsideTextEditing() {
        XCTAssertTrue(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true, firstResponder: NSView()))
        XCTAssertFalse(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: false, firstResponder: NSView()))
        XCTAssertFalse(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true, firstResponder: nil))
        XCTAssertFalse(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: false))
    }

    /// Show Versions (the Song menu, the letter d) is a one-shot request on the page model, which the song
    /// detail answers with its Versions tab: a repeat after the person picked another tab is a new value.
    func testShowVersionsIsAOneShotPageRequest() {
        let page = ArchivePageModel(selectionDidChange: { _ in })
        var requests: [UInt64] = []
        let subscription = page.$versionsRequest.dropFirst().sink { requests.append($0) }
        defer { subscription.cancel() }

        page.showVersions()
        page.showVersions()

        XCTAssertEqual(requests, [1, 2])
        XCTAssertTrue(page.songDetailsExpanded)
    }

    /// Space typed into the search field (or a metadata/notes field) is text:
    /// the field editor keeps first responder, even when SwiftUI's container
    /// focus still reports the archive. "neon hk" must not end as "neon".
    func testSpaceNeverTakesFocusFromTextEditing() throws {
        for archiveFocused in [false, true] {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            defer { window.orderOut(nil) }
            let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
            window.contentView?.addSubview(field)
            XCTAssertTrue(window.makeFirstResponder(field))
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertTrue(editor.isFieldEditor)

            var played = false
            let result = ArchiveShortcutFocusPolicy.handleSpaceKey(archiveFocused: archiveFocused, in: window) {
                played = true
            }

            XCTAssertEqual(result, .ignored, "archiveFocused=\(archiveFocused)")
            XCTAssertFalse(played, "archiveFocused=\(archiveFocused)")
            XCTAssertTrue(window.firstResponder === editor, "archiveFocused=\(archiveFocused): Space stole focus from the field")
        }
    }

    func testSpacePlaysPreviewWhenBoardOwnsKeyboard() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        _ = window.makeFirstResponder(nil)

        // The preview changes after the view update, so the test waits for the play itself.
        let played = expectation(description: "Space plays the preview")
        XCTAssertEqual(ArchiveShortcutFocusPolicy.handleSpaceKey(archiveFocused: true, in: window) { played.fulfill() }, .handled)
        wait(for: [played], timeout: 2)
        let mustNotPlay: @MainActor () -> Void = { XCTFail("Space played the preview without the keyboard") }
        XCTAssertEqual(ArchiveShortcutFocusPolicy.handleSpaceKey(archiveFocused: false, in: window, playPause: mustNotPlay), .ignored)
        XCTAssertEqual(ArchiveShortcutFocusPolicy.handleSpaceKey(archiveFocused: true, in: nil, playPause: mustNotPlay), .ignored)
        XCTAssertEqual(ArchiveShortcutFocusPolicy.handleSpaceKey(archiveFocused: true, in: window, playPause: nil), .ignored)
    }

    func testClaimArchiveKeyFocusIsSafeWithoutKeyWindow() {
        // Smoke: no key window in unit tests — must not trap.
        ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
        XCTAssertFalse(ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true, firstResponder: nil))
    }

    /// Space toggles the loaded preview when nothing else is selected (or the selection is the loaded song),
    /// does nothing without a selection or a preview, and auditions a selection that is not loaded: after Down
    /// to another song, Space loads that song, not the stale player (NMH-006).
    func testSpaceResolvesFromSelectionAndLoadedPreview() {
        let cases: [(name: String, selected: String?, loaded: String?, hasPreview: Bool, action: ArchiveSpacePreviewAction)] = [
            ("no selection, preview loaded", nil, "a", true, .toggleLoaded),
            ("no selection, no preview", nil, nil, false, .none),
            ("selection differs from the loaded preview", "amber", "neon", true, .auditionSelected),
            ("selection is the loaded preview", "neon", "neon", true, .toggleLoaded),
            ("nothing loaded yet", "neon", nil, false, .auditionSelected)
        ]
        for testCase in cases {
            XCTAssertEqual(
                ArchiveSpacePreviewAction.resolve(
                    selectedSongID: testCase.selected,
                    loadedSongID: testCase.loaded,
                    hasLoadedPreview: testCase.hasPreview
                ),
                testCase.action,
                testCase.name
            )
        }
    }
}
