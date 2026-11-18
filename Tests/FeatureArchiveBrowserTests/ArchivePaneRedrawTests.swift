import AppCore
import AppKit
import NikoMusicCore
import SwiftUI
import XCTest
@testable import FeatureArchiveBrowser

/// A publish of the archive view model redraws the archive page, and the board's lanes only when their own
/// inputs changed. Each lane is a hosting view of its own inside the board's AppKit scroller. While the pane's
/// key handlers sat on the page and its Song menu value never compared equal, every redraw handed new ones
/// down, and every lane (and each lane's rows) updated again: a redraw with 10,000 songs took 24–26 ms, and
/// about 2 ms without that (the `redraw-10k.sh` benchmark). Either one alone still marks every lane.
@MainActor
final class ArchivePaneRedrawTests: XCTestCase {
    func testAPublishThatChangesNoLaneLeavesTheBoardLanesAlone() throws {
        let context = TestToolContext.make()
        let model = ArchiveBrowserViewModel(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        // The fixture archive, scanned: with a folder and songs the pane's first appearance neither clears nor
        // rescans the catalog.
        try CubaseFixtures.ensureGenerated()
        model.completeArchiveOnboarding()
        model.addRoots([CubaseFixtures.archiveRoot])
        model.scanSync()
        XCTAssertFalse(model.songs.isEmpty, "the fixture archive scan found no songs")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArchiveBrowserView(context: context, viewModel: model)
            .environment(\.hubToolIsActive, true))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        render(host, in: window)
        let lanes = Self.laneHosts(under: host)
        XCTAssertGreaterThanOrEqual(lanes.count, 2, "the board shows its lanes")
        XCTAssertTrue(lanes.allSatisfy { !$0.needsUpdateConstraints && !$0.needsLayout }, "the lanes settled first")

        // What every owner's publish does through `forwardChanges(of:)`; no lane's songs, selection or Vault
        // state changes. Only the root's own update runs, so a lane marked now was marked by that update.
        model.objectWillChange.send()
        host.layout()

        let marked = lanes.filter { $0.needsUpdateConstraints || $0.needsLayout }
        XCTAssertEqual(marked.count, 0, "a publish that changes no lane made \(marked.count) of \(lanes.count) lanes update again")

        // The control: a change the lanes show (the selection is in every lane's render key) does reach them
        // through the same root update, so the check above is not empty.
        render(host, in: window)
        model.selectSongOnBoard(try XCTUnwrap(model.songs.first))
        host.layout()
        XCTAssertTrue(lanes.contains { $0.needsUpdateConstraints || $0.needsLayout }, "a selection reaches the lanes")
    }

    private func render(_ host: NSView, in window: NSWindow) {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    private static func laneHosts(under view: NSView) -> [NSView] {
        view.subviews.flatMap { subview -> [NSView] in
            subview is ArchiveBoardDropHostingView<ArchiveBoardColumnContent> ? [subview] : laneHosts(under: subview)
        }
    }
}
