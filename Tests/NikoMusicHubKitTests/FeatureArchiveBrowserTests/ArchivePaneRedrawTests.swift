@testable import NikoMusicHubKit
import AppKit
import CoreTestSupport
import NikoMusicCore
import SwiftUI
import XCTest

/// A publish of the archive view model redraws the archive page, and the board's lanes only when their own
/// inputs changed. Each lane is a hosting view of its own inside the board's AppKit scroller. While the pane's
/// key handlers sat on the page and its Song menu value never compared equal, every redraw handed new ones
/// down, and every lane (and each lane's rows) updated again: a redraw with 10,000 songs took 24–26 ms, and
/// about 2 ms without that. Either one alone still marks every lane.
@MainActor
final class ArchivePaneRedrawTests: XCTestCase {
    func testAPublishThatChangesNoLaneLeavesTheBoardLanesAlone() throws {
        let context = TestToolContext.make()
        let model = ArchiveLibraryStore(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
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

        // The control: a change the lanes show (the lane's own selection is in its render key) does reach them
        // through the same root update, so the check above is not empty.
        render(host, in: window)
        model.selectSongOnBoard(try XCTUnwrap(model.songs.first))
        host.layout()
        XCTAssertTrue(lanes.contains { $0.needsUpdateConstraints || $0.needsLayout }, "a selection reaches the lanes")
    }

    /// A selection changes two rows and, while nothing plays, the song the preview transport holds (it follows
    /// the selection). Only the lane that shows the selection and the rows of the old and the new song update.
    /// While each lane's render key held the board's selection, every lane updated; while every row observed the
    /// preview session, every row did. With 10,000 songs a selection took 32–36 ms, and about 9 ms without both.
    func testASelectionUpdatesOnlyItsLaneAndTheRowsItChanges() throws {
        let context = TestToolContext.make()
        let model = ArchiveLibraryStore(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        try CubaseFixtures.ensureGenerated()
        model.completeArchiveOnboarding()
        model.addRoots([CubaseFixtures.archiveRoot])
        model.scanSync()
        // Two songs with a preview in one lane, so the paused transport follows the selection to the second.
        let previewed = model.songs.filter { $0.mainPreviewURL != nil }
        let first = try XCTUnwrap(previewed.first, "the fixture archive has a song with a preview")
        let second = try XCTUnwrap(previewed.first { $0.id != first.id && $0.workflowStatus == first.workflowStatus },
                                   "the fixture archive has two songs with a preview in one lane")
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1400, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArchiveBrowserView(context: context, viewModel: model)
            .environment(\.hubToolIsActive, true))
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        model.selectSongOnBoard(first)
        render(host, in: window)
        XCTAssertEqual(model.previewSession.songID, first.id, "the paused transport follows the selection")
        let lanes = Self.laneHosts(under: host)
        XCTAssertGreaterThanOrEqual(lanes.count, 2, "the board shows its lanes")
        let rows = Self.rowHosts(under: host)
        let changed = Set([first.id, second.id])
        XCTAssertGreaterThan(rows.filter { !changed.contains($0.songID) }.count, 0, "the lane shows other rows too")
        XCTAssertTrue((lanes + rows.map(\.view)).allSatisfy { !$0.needsUpdateConstraints && !$0.needsLayout },
                      "the board settled first")

        // The transport moves at once with the selection; the lanes update in the root's update after it.
        model.selectSongOnBoard(second)
        XCTAssertEqual(model.previewSession.songID, second.id)
        let markedRows = rows.filter { $0.view.needsUpdateConstraints || $0.view.needsLayout }.map(\.songID)
        XCTAssertTrue(Set(markedRows).isSubset(of: changed),
                      "a selection updated \(markedRows.count) of \(rows.count) rows, also rows it did not change")
        // The rows it changed show the transport at once, without waiting for the lane.
        var shown = Self.displayedPlayback(under: host)
        XCTAssertEqual(shown[second.id]?.isLoaded, true, "the newly selected row shows its loaded preview")
        XCTAssertEqual(shown[first.id]?.isLoaded, false, "the row the transport left no longer shows it")
        host.layout()
        let markedLanes = lanes.filter { $0.needsUpdateConstraints || $0.needsLayout }
        XCTAssertEqual(markedLanes.count, 1, "a selection in one lane updated \(markedLanes.count) of \(lanes.count) lanes")

        // A recording blocks every row's play button, and its end frees them again.
        let recording = UUID()
        context.audioCaptureActivity.setActive(true, owner: recording)
        shown = Self.displayedPlayback(under: host)
        XCTAssertEqual(shown.count, rows.count)
        XCTAssertTrue(shown.values.allSatisfy(\.captureActive), "every row shows the recording")
        context.audioCaptureActivity.setActive(false, owner: recording)
        XCTAssertTrue(Self.displayedPlayback(under: host).values.allSatisfy { !$0.captureActive })
    }

    /// A song detail covers the board and leaves its rows in the window. While the board's opacity went to each lane
    /// by itself, every open and every close took all lanes and cards out and back: 142 and 104 ms with 10,000
    /// songs, and 58 and 21 ms without that.
    func testAnOpenedAndClosedSongLeavesTheBoardRowsInTheWindow() throws {
        let context = TestToolContext.make()
        let model = ArchiveLibraryStore(context: context, archiveRootWatcher: NoopArchiveRootWatcher())
        try CubaseFixtures.ensureGenerated()
        model.completeArchiveOnboarding()
        model.addRoots([CubaseFixtures.archiveRoot])
        model.scanSync()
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
        let probes = lanes.map { lane in
            let probe = WindowMoveProbe()
            lane.addSubview(probe)
            probe.moves = 0
            return probe
        }

        model.openSongDetail(try XCTUnwrap(model.songs.first))
        render(host, in: window)
        XCTAssertTrue(lanes.allSatisfy(\.isHiddenOrHasHiddenAncestor), "the detail covers the board")
        model.showBoard()
        render(host, in: window)

        XCTAssertTrue(lanes.allSatisfy { $0.window === window && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertEqual(probes.map(\.moves), probes.map { _ in 0 }, "lanes that left the window or came back")
    }

    private func render(_ host: NSView, in window: NSWindow) {
        for _ in 0..<3 {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
    }

    /// What each realized board row shows of the preview transport, by song.
    private static func displayedPlayback(under view: NSView) -> [String: ArchivePreviewRowState] {
        var shown: [String: ArchivePreviewRowState] = [:]
        func visit(_ view: NSView) {
            if let card = (view as? ArchiveBoardCardCell)?.displayedContent?.card {
                shown[card.song.id] = card.playback
            } else {
                view.subviews.forEach(visit)
            }
        }
        visit(view)
        return shown
    }

    /// Each realized board row's hosting view, with the song it shows.
    private static func rowHosts(under view: NSView) -> [(songID: String, view: NSView)] {
        view.subviews.flatMap { subview -> [(songID: String, view: NSView)] in
            if let cell = subview as? ArchiveBoardCardCell, let song = cell.displayedContent?.card.song,
               let hosted = cell.subviews.first {
                return [(song.id, hosted)]
            }
            return rowHosts(under: subview)
        }
    }

    private static func laneHosts(under view: NSView) -> [NSView] {
        view.subviews.flatMap { subview -> [NSView] in
            subview is ArchiveBoardDropHostingView<ArchiveBoardColumnContent> ? [subview] : laneHosts(under: subview)
        }
    }
}

/// Counts how often the view it sits in leaves or enters a window.
private final class WindowMoveProbe: NSView {
    var moves = 0
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        moves += 1
    }
}
