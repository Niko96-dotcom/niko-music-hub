import AppKit
import Combine
import SwiftUI
@testable import NikoMusicHubKit
import XCTest

@MainActor
final class ArchiveShortcutFocusPolicyTests: XCTestCase {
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
