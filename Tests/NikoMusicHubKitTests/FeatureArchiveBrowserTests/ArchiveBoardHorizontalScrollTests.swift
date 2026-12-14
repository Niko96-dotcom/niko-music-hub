import AppKit
import NikoMusicCore
import SwiftUI
import XCTest
@testable import NikoMusicHubKit

@MainActor
final class ArchiveBoardHorizontalScrollTests: XCTestCase {
    func testHorizontalOffsetMovesDocumentWithoutReplacingExistingColumnHosts() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let document = try XCTUnwrap(fixture.scroll.documentView)
        let columns = document.subviews.map(ObjectIdentifier.init)
        XCTAssertEqual(columns.count, 8)
        XCTAssertTrue(document.subviews.allSatisfy { $0 is any ArchiveBoardColumnFrameSpace },
                      "The document must contain the existing column hosts directly, without another SwiftUI hosting graph")
        XCTAssertEqual(document.frame.width, 1_830, accuracy: 1)
        for step in 1...40 {
            fixture.scroll.contentView.scroll(to: NSPoint(x: step * 12, y: 0))
            fixture.scroll.reflectScrolledClipView(fixture.scroll.contentView)
            fixture.scroll.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(fixture.scroll.contentView.bounds.minX, 480, accuracy: 1)
        XCTAssertEqual(document.subviews.map(ObjectIdentifier.init), columns)
        XCTAssertEqual(document.frame.height, fixture.scroll.contentView.bounds.height, accuracy: 1)
    }

    /// A narrow lane keeps its width while a drag is over it, so the lanes
    /// after it stay under the pointer (a drop meant for Done once landed in
    /// the widened Todo lane beside it). Resizing still updates the extent.
    func testCompactLaneKeepsItsWidthUnderADragAndResizeUpdatesNativeExtent() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let emptyIDs = Set(fixture.columns.dropFirst().map(\.id))
        fixture.scroll.apply(input(fixture, compactIDs: emptyIDs))
        fixture.window.setContentSize(NSSize(width: 500, height: 350))
        fixture.scroll.layoutSubtreeIfNeeded()
        let document = try XCTUnwrap(fixture.scroll.documentView)
        XCTAssertEqual(document.frame.width, 682, accuracy: 1)
        let lane = try XCTUnwrap(document.subviews[1] as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent>)
        let next = try XCTUnwrap(document.subviews[2] as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent>)
        let nextOrigin = next.frame.minX
        lane.targeted(true)
        fixture.scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(document.frame.width, 682, accuracy: 1)
        XCTAssertEqual(lane.frame.width, 56, accuracy: 1)
        XCTAssertEqual(next.frame.minX, nextOrigin, accuracy: 0.5)
        lane.targeted(false)
        fixture.scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(document.frame.width, 682, accuracy: 1)
        XCTAssertEqual(lane.frame.width, 56, accuracy: 1)
        XCTAssertEqual(document.frame.height, fixture.scroll.contentView.bounds.height, accuracy: 1)
    }

    func testDroppingLastSongIntoEmptyLaneSwapsNativeWidthsWithoutResizingDocument() throws {
        let fixture = makeFixture(metadata: TestMetadataStore(keepsWrites: true))
        defer { fixture.window.close() }
        let document = try XCTUnwrap(fixture.scroll.documentView)
        let lanes = document.subviews.compactMap { $0 as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent> }
        func lane(_ status: ProjectWorkflowStatus) throws -> ArchiveBoardDropHostingView<ArchiveBoardColumnContent> {
            try XCTUnwrap(lanes.first { $0.rootView.column.status == status })
        }
        func refreshBoard() {
            let songs = fixture.model.songs
            fixture.scroll.apply(input(fixture, columns: ArchiveBoardProjection.columns(from: songs),
                                       compactIDs: ArchiveBoardProjection.emptyColumnIDs(in: songs, includeHidden: false)))
            fixture.scroll.layoutSubtreeIfNeeded()
        }

        let song = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Stamina"), originalFolderName: "Stamina",
                        displayTitle: "Stamina", workflowStatus: .songstarterBeat)
        var other = fixture.columns[0].songs[0]
        other.workflowStatus = .songstarterBeat
        fixture.model.applyCatalogEdit(.load([song, other]))
        refreshBoard()
        let info = FixtureDraggingInfo(id: song.id)
        defer { info.draggingPasteboard.releaseGlobally() }
        for status in [ProjectWorkflowStatus.sessionProd, .prod, .sessionProd] {
            let source = try lane(XCTUnwrap(fixture.model.songs.first { $0.id == song.id }?.workflowStatus))
            let target = try lane(status)
            let emptiesSource = source.rootView.column.songs.count == 1
            let growth = emptiesSource ? 0 : ArchiveBoardLaneLayout.expandedWidth - ArchiveBoardLaneLayout.compactWidth
            let expectedWidth = document.frame.width + growth
            XCTAssertEqual(target.draggingEntered(info), .move)
            XCTAssertEqual(target.frame.width, ArchiveBoardLaneLayout.compactWidth)
            XCTAssertTrue(target.performDragOperation(info))
            refreshBoard()

            XCTAssertEqual(document.frame.width, expectedWidth)
            XCTAssertEqual(source.rootView.isCompact, emptiesSource)
            XCTAssertEqual(source.rootView.column.songs.isEmpty, emptiesSource)
            XCTAssertEqual(source.frame.width, emptiesSource ? ArchiveBoardLaneLayout.compactWidth : ArchiveBoardLaneLayout.expandedWidth)
            XCTAssertFalse(target.rootView.isCompact)
            XCTAssertEqual(target.rootView.column.songs.map(\.id), [song.id])
            XCTAssertEqual(target.frame.width, ArchiveBoardLaneLayout.expandedWidth)
            let list = try XCTUnwrap(descendants(target).compactMap { $0 as? ArchiveBoardNativeSongListView }.first)
            XCTAssertEqual(list.frame.width, ArchiveBoardLaneLayout.rowWidth, accuracy: 1)
        }
    }

    func testSelectionMetadataVisibilityAndLatestInteractionReachRetainedNativeColumns() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let document = try XCTUnwrap(fixture.scroll.documentView)
        let identities = document.subviews.map(ObjectIdentifier.init)
        let lane = try XCTUnwrap(document.subviews.first as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent>)
        let oldInteraction = lane.rootView.onInteract
        var columns = fixture.columns
        columns[0].songs[0].virtualTitle = "Updated title"
        let selected = columns[0].songs[0]
        let state = ArchiveBoardLaneState(selectedSong: selected, vaultPresentations: [:],
                                          vaultActivity: [selected.id: "Copying"], isBoardVisible: true)
        var interactions = 0
        fixture.scroll.apply(input(fixture, columns: columns, state: state, onInteract: { interactions += 10 }))
        fixture.scroll.layoutSubtreeIfNeeded()
        let list = try XCTUnwrap(descendants(lane).compactMap { $0 as? ArchiveBoardNativeSongListView }.first)
        let table = try XCTUnwrap(list.documentView as? NSTableView)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? ArchiveBoardCardCell)
        XCTAssertEqual(cell.displayedContent?.card.song.virtualTitle, "Updated title")
        XCTAssertEqual(cell.displayedContent?.card.isSelected, true)
        XCTAssertEqual(cell.displayedContent?.card.vaultActivityMessage, "Copying")
        oldInteraction()
        XCTAssertEqual(interactions, 10)
        let hidden = ArchiveBoardLaneState(selectedSong: selected, vaultPresentations: [:], vaultActivity: [:], isBoardVisible: false)
        fixture.scroll.apply(input(fixture, columns: columns, state: hidden))
        XCTAssertTrue(document.subviews.allSatisfy(\.isHidden))
        XCTAssertFalse(lane.rootView.isBoardVisible, "Hidden lanes must receive current values rather than retaining an old catalog snapshot")
        fixture.scroll.apply(input(fixture, columns: columns, state: state))
        fixture.scroll.layoutSubtreeIfNeeded()
        XCTAssertFalse(document.subviews.contains(where: \.isHidden))
        XCTAssertEqual(document.subviews.map(ObjectIdentifier.init), identities)
    }

    func testLaneRoutingKeepsOriginalHorizontalEventsAndTerminalMomentumAcrossLanes() {
        let controller = ArchiveBoardScrollController()
        let outer = WheelReceiver()
        controller.scrollView = outer
        let began = wheel(x: -12, y: -2, phase: 1)
        XCTAssertTrue(controller.routeHorizontalWheel(began))
        XCTAssertTrue(outer.events.last === began)
        XCTAssertTrue(controller.routeHorizontalWheel(wheel(x: -1, y: -3, phase: 2)))
        XCTAssertTrue(controller.routeHorizontalWheel(wheel(x: 0, y: 0, phase: 4)))
        XCTAssertTrue(controller.routeHorizontalWheel(wheel(x: -3, y: 0, momentum: 1)))
        XCTAssertTrue(controller.routeHorizontalWheel(wheel(x: 0, y: 0, momentum: 3)))
        XCTAssertFalse(controller.routeHorizontalWheel(wheel(x: 0, y: -12, phase: 1)))
        XCTAssertFalse(controller.routeHorizontalWheel(wheel(x: 0, y: -12)))
        XCTAssertEqual(outer.events.count, 5)
    }

    private func wheel(x: Int32, y: Int32, phase: Int64 = 0, momentum: Int64 = 0) -> NSEvent {
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                            wheel1: y, wheel2: x, wheel3: 0)!
        event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return NSEvent(cgEvent: event)!
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private func makeFixture(metadata: TestMetadataStore? = nil) -> Fixture {
        let controller = ArchiveBoardScrollController()
        let model = ArchiveLibraryStore(context: TestToolContext.make(), songMetadataStore: metadata)
        let songs = (0..<200).map {
            Song(folderPath: URL(fileURLWithPath: "/fixture-only/Song-\($0)"), originalFolderName: "Song", displayTitle: "Song")
        }
        let columns = ArchiveBoardProjection.columns(from: songs)
        let scroll = ArchiveBoardHorizontalScrollView(controller: controller)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        let fixture = Fixture(scroll: scroll, window: window, controller: controller, model: model, columns: columns)
        scroll.apply(input(fixture))
        window.orderFront(nil)
        scroll.layoutSubtreeIfNeeded()
        return fixture
    }

    /// The drag edge auto-scroll needs every lane registered with the controller and each
    /// lane's drag callbacks routed to the board with the lane's id.
    func testLanesRegisterWithTheControllerAndReportDragLocationsWithTheirID() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        var locations: [(id: String, x: CGFloat)] = []
        var endedCount = 0
        fixture.scroll.apply(ArchiveBoardHorizontalScroll(
            controller: fixture.controller,
            presentation: ArchiveBoardLanesPresentation(
                columns: fixture.columns, compactColumnIDs: [],
                colorScheme: .light, reduceMotion: true, layoutDirection: .leftToRight,
                state: ArchiveBoardLaneState(selectedSong: nil, vaultPresentations: [:], vaultActivity: [:], isBoardVisible: true)
            ),
            viewModel: fixture.model, onInteract: {},
            locationChanged: { locations.append(($0, $1)) }, ended: { endedCount += 1 }
        ))
        fixture.scroll.layoutSubtreeIfNeeded()

        let origins = fixture.controller.columnOrigins()
        XCTAssertEqual(Set(origins.keys), Set(fixture.columns.map(\.id)))
        XCTAssertEqual(origins[fixture.columns[0].id] ?? -1, 0, accuracy: 1)
        XCTAssertEqual(fixture.controller.viewportWidth, 600, accuracy: 1)

        let second = fixture.columns[1].id
        fixture.controller.scroll(to: second, animated: false)
        XCTAssertEqual(fixture.controller.columnOrigins()[second] ?? -1, 0, accuracy: 1)
        XCTAssertEqual(fixture.controller.pointerX(columnID: second, localX: 30) ?? -1, 30, accuracy: 1)

        let document = try XCTUnwrap(fixture.scroll.documentView)
        let lane = try XCTUnwrap(document.subviews.compactMap { $0 as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent> }
            .first { $0.renderedKey?.column.id == second })
        lane.locationChanged(30)
        lane.ended()
        XCTAssertEqual(locations.map(\.id), [second])
        XCTAssertEqual(locations.first?.x ?? -1, 30, accuracy: 0.5)
        XCTAssertEqual(endedCount, 1)

        // A board that is hidden in the middle of a drag gets no more drag callbacks:
        // every lane ends the edge scroll when it hides.
        fixture.scroll.apply(ArchiveBoardHorizontalScroll(
            controller: fixture.controller,
            presentation: ArchiveBoardLanesPresentation(
                columns: fixture.columns, compactColumnIDs: [],
                colorScheme: .light, reduceMotion: true, layoutDirection: .leftToRight,
                state: ArchiveBoardLaneState(selectedSong: nil, vaultPresentations: [:], vaultActivity: [:], isBoardVisible: false)
            ),
            viewModel: fixture.model, onInteract: {},
            locationChanged: { locations.append(($0, $1)) }, ended: { endedCount += 1 }
        ))
        XCTAssertEqual(endedCount, 1 + fixture.columns.count)
    }

    /// The whole path through the production lanes view: a drag held in the trailing edge
    /// zone moves the board by a lane, and the board stops moving when the drag ends.
    func testADragHeldAtTheTrailingEdgeScrollsTheBoardAndStopsWhenTheDragEnds() async throws {
        let model = ArchiveLibraryStore(context: TestToolContext.make())
        let songs = (0..<8).map {
            Song(folderPath: URL(fileURLWithPath: "/fixture-only/Song-\($0)"), originalFolderName: "Song", displayTitle: "Song")
        }
        let columns = ArchiveBoardProjection.columns(from: songs)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let activity = ToolActivity()
        let host = NSHostingView(rootView: ActiveToolLanes(activity: activity, columns: columns, model: model))
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(descendants(host).compactMap { $0 as? ArchiveBoardHorizontalScrollView }.first)
        scroll.layoutSubtreeIfNeeded()
        let clip = scroll.contentView
        XCTAssertEqual(clip.bounds.minX, 0, accuracy: 1)

        // The third lane spans 460...680 of the 600-point viewport, so x = 100 inside it
        // is 560 in the viewport: inside the 56-point trailing edge zone.
        let third = try XCTUnwrap(descendants(scroll)
            .compactMap { $0 as? ArchiveBoardDropHostingView<ArchiveBoardColumnContent> }
            .first { $0.renderedKey?.column.id == columns[2].id })
        third.locationChanged(100)
        let deadline = ContinuousClock.now + .seconds(3)
        while clip.bounds.minX < 229, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertGreaterThanOrEqual(clip.bounds.minX, 229, "the board moved by one lane")

        third.ended()
        try await Task.sleep(for: .milliseconds(250)) // a lane jump that already runs finishes
        let settled = clip.bounds.minX
        // Proves a negative: without the stop, the next step comes after 280 ms.
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(clip.bounds.minX, settled, accuracy: 0.5, "the board kept moving after the drag ended")

        // Another tool is shown while a new drag is held at the edge: the archive pane stays
        // mounted and AppKit may send no end of the drag. The board must stop, and a late
        // drag location must not start it again.
        third.locationChanged(100 + settled)
        activity.isActive = false
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(250))
        let whenInactive = clip.bounds.minX
        third.locationChanged(100 + whenInactive)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertEqual(clip.bounds.minX, whenInactive, accuracy: 0.5, "the board kept moving while another tool was shown")
    }

    func testDragOriginsUseLiveClipOffsetAndScrollTargetsAreClamped() {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 1_200, height: 300))
        scroll.documentView = document
        let controller = ArchiveBoardScrollController()
        controller.scrollView = scroll
        let lane = NSView(frame: NSRect(x: 230, y: 0, width: 220, height: 300))
        let last = NSView(frame: NSRect(x: 1_000, y: 0, width: 200, height: 300))
        document.addSubview(lane)
        document.addSubview(last)
        controller.register(lane, columnID: "lane")
        controller.register(last, columnID: "last")
        controller.scroll(to: "lane", animated: false)
        XCTAssertEqual(scroll.contentView.bounds.minX, 230, accuracy: 1)
        XCTAssertEqual(controller.columnOrigins()["lane"] ?? -1, 0, accuracy: 1)
        controller.scroll(to: "last", animated: false)
        XCTAssertEqual(scroll.contentView.bounds.minX, 800, accuracy: 1)
        XCTAssertEqual(controller.columnOrigins()["lane"] ?? 0, -570, accuracy: 1)
        controller.isRightToLeft = true
        controller.scroll(to: "lane", animated: false)
        XCTAssertEqual(scroll.contentView.bounds.minX, 50, accuracy: 1)
        XCTAssertEqual(controller.columnOrigins()["lane"] ?? -1, 0, accuracy: 1)
        XCTAssertEqual(controller.pointerX(columnID: "lane", localX: 210) ?? -1, 10, accuracy: 1)
    }

    private func input(_ fixture: Fixture, columns: [ArchiveBoardColumn]? = nil,
                       state: ArchiveBoardLaneState? = nil, compactIDs: Set<String> = [],
                       onInteract: @escaping () -> Void = {}) -> ArchiveBoardHorizontalScroll {
        ArchiveBoardHorizontalScroll(
            controller: fixture.controller,
            presentation: ArchiveBoardLanesPresentation(
                columns: columns ?? fixture.columns, compactColumnIDs: compactIDs,
                colorScheme: .light, reduceMotion: true, layoutDirection: .leftToRight,
                state: state ?? ArchiveBoardLaneState(selectedSong: nil, vaultPresentations: [:], vaultActivity: [:], isBoardVisible: true)
            ),
            viewModel: fixture.model, onInteract: onInteract, locationChanged: { _, _ in }, ended: {}
        )
    }

    @MainActor
    private final class ToolActivity: ObservableObject {
        @Published var isActive = true
    }

    /// The production lanes view with the shell's active-tool flag, in a fixed layout direction.
    private struct ActiveToolLanes: View {
        @ObservedObject var activity: ToolActivity
        let columns: [ArchiveBoardColumn]
        let model: ArchiveLibraryStore

        var body: some View {
            ArchiveBoardLanesView(columns: columns, viewModel: model, compactEmptyStages: false, onInteract: {})
                .environment(\.hubToolIsActive, activity.isActive)
                .environment(\.layoutDirection, .leftToRight)
        }
    }

    private struct Fixture {
        let scroll: ArchiveBoardHorizontalScrollView
        let window: NSWindow
        let controller: ArchiveBoardScrollController
        let model: ArchiveLibraryStore
        let columns: [ArchiveBoardColumn]
    }
}

private final class WheelReceiver: NSScrollView {
    var events: [NSEvent] = []
    override func scrollWheel(with event: NSEvent) { events.append(event) }
}
