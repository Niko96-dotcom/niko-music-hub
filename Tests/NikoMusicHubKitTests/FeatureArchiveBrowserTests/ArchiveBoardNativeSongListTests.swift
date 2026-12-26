@testable import NikoMusicHubKit
import AppKit
import NikoMusicCore
import SwiftUI
import XCTest

@MainActor
final class ArchiveBoardNativeSongListTests: XCTestCase {
    func testLaneForwardsLateralWheelUnchangedAndRetainsResponsiveVerticalScrolling() {
        let controller = ArchiveBoardScrollController()
        let receiver = LaneWheelReceiver()
        controller.scrollView = receiver
        let fixture = makeFixture(boardScroll: controller)
        defer { fixture.window.close() }
        let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                         wheel1: -2, wheel2: -12, wheel3: 0)!
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: 1)
        let event = NSEvent(cgEvent: cg)!
        fixture.list.scrollWheel(with: event)
        XCTAssertTrue(receiver.received === event)
        XCTAssertTrue(ArchiveBoardNativeSongListView.isCompatibleWithResponsiveScrolling)
        XCTAssertEqual(fixture.list.horizontalScrollElasticity, .none)
    }

    /// A song detail hides the board, and a song edited there reaches the lane while it
    /// is hidden. Its card must show the edit as soon as the board is visible again
    /// (the detail's Back), not only after the next unrelated refresh.
    func testCardEditedWhileTheBoardIsHiddenShowsTheEditWhenTheBoardReturns() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        func lane(_ songs: [Song], visible: Bool) -> ArchiveBoardNativeSongList {
            ArchiveBoardNativeSongList(
                songs: songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
                viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true,
                isBoardVisible: visible
            )
        }
        func firstCardTitle() -> String? {
            (table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? ArchiveBoardCardCell)?
                .displayedContent?.card.song.effectiveDisplayTitle
        }
        XCTAssertEqual(firstCardTitle(), "Song")

        // The detail opens: the column host hides the lane (`ArchiveBoardDropHostingView`).
        fixture.container.isHidden = true
        fixture.list.apply(lane(fixture.songs, visible: false), animated: false)
        var edited = fixture.songs
        edited[0].virtualTitle = "Song Edited"
        fixture.list.apply(lane(edited, visible: false), animated: false)

        // Back: the board shows again with the songs it already has.
        fixture.container.isHidden = false
        fixture.list.apply(lane(edited, visible: true), animated: false)
        fixture.window.contentView?.layoutSubtreeIfNeeded()

        XCTAssertEqual(firstCardTitle(), "Song Edited")
    }

    /// The board scrolls lanes sideways out of its viewport. A lane out of view has no
    /// visible rows, but its realized cards must still take a light/dark switch: they
    /// are shown again as they are when the lane scrolls back.
    func testLaneScrolledOutOfViewShowsTheNewColorSchemeWhenItScrollsBack() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        let home = fixture.list.frame
        func lane(_ colorScheme: ColorScheme) -> ArchiveBoardNativeSongList {
            ArchiveBoardNativeSongList(
                songs: fixture.songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
                viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: colorScheme, reduceMotion: true
            )
        }

        // The board scrolls this lane out of its viewport, then the app switches to dark.
        fixture.list.frame = home.offsetBy(dx: -(home.width + 40), dy: 0)
        XCTAssertTrue(table.visibleRect.isEmpty)
        fixture.list.apply(lane(.dark), animated: false)

        // The board scrolls back.
        fixture.list.frame = home
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let rows = table.rows(in: table.visibleRect)
        XCTAssertGreaterThan(rows.length, 0)
        for row in rows.location..<rows.location + rows.length {
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell)
            XCTAssertEqual(cell.displayedContent?.colorScheme, .dark, "row \(row)")
        }
    }

    func testEndOfLongLaneIsRealizedAndRowsTouchWithNoTableInsets() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let first = try XCTUnwrap(fixture.layout.frame(for: fixture.songs[0].id))
        let second = try XCTUnwrap(fixture.layout.frame(for: fixture.songs[1].id))
        XCTAssertEqual(first.minX, 0, accuracy: 0.5)
        XCTAssertEqual(first.minY, 0, accuracy: 0.5)
        XCTAssertEqual(second.minY - first.maxY, 0, accuracy: 0.5, "board songs are rows; the hairline sits between them")
        table.scrollRowToVisible(fixture.songs.count - 1)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let last = try XCTUnwrap(fixture.layout.frame(for: fixture.songs.last!.id))
        XCTAssertTrue(last.intersects(fixture.container.bounds))
        XCTAssertGreaterThan(last.height, 0)
    }

    /// Board songs are rows: a hairline between two rows, none under the last
    /// row and none touching the selected row.
    func testHairlinesSitBetweenRowsButNotUnderTheLastOrAroundTheSelection() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        let songs = Array(fixture.songs.prefix(4))
        func lane(selected: Int?) -> ArchiveBoardNativeSongList {
            ArchiveBoardNativeSongList(
                songs: songs, selectedSongID: selected.map { songs[$0].id }, vaultPresentations: [:],
                vaultActivity: [:], viewModel: fixture.model, dropLayout: fixture.layout,
                colorScheme: .light, reduceMotion: true
            )
        }
        func hairlines() -> [Bool] {
            (0..<table.numberOfRows).map {
                (table.rowView(atRow: $0, makeIfNecessary: false) as? ArchiveBoardCardRow)?.showsSeparator ?? false
            }
        }

        fixture.list.apply(lane(selected: nil), animated: false)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(hairlines(), [true, true, true, false])

        fixture.list.apply(lane(selected: 1), animated: false)
        XCTAssertEqual(hairlines(), [false, false, true, false])

        fixture.list.apply(lane(selected: 3), animated: false)
        XCTAssertEqual(hairlines(), [true, true, false, false])
    }

    /// Lanes sort by recent activity, so a drop can land far down a lane:
    /// the moved row is scrolled into sight where it fades in, marked with the
    /// landed pill unless it is selected (its pill is there already).
    func testRevealDroppedSongScrollsItsRowIntoSightAndMarksIt() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertFalse(table.rows(in: table.visibleRect).contains(150))

        fixture.list.revealDroppedSong(songID: fixture.songs[150].id, reduceMotion: true)
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(150))
        XCTAssertEqual((table.rowView(atRow: 150, makeIfNecessary: false) as? ArchiveBoardCardRow)?.showsLandedMark, true)
        fixture.list.revealDroppedSong(songID: "not-in-this-lane", reduceMotion: true)
        XCTAssertTrue(table.rows(in: table.visibleRect).contains(150))

        fixture.list.apply(ArchiveBoardNativeSongList(
            songs: fixture.songs, selectedSongID: fixture.songs[151].id, vaultPresentations: [:], vaultActivity: [:],
            viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true
        ), animated: false)
        fixture.list.revealDroppedSong(songID: fixture.songs[151].id, reduceMotion: true)
        XCTAssertEqual((table.rowView(atRow: 151, makeIfNecessary: false) as? ArchiveBoardCardRow)?.showsLandedMark, false)
    }

    /// A drop lands above the row under the pointer's upper half and below
    /// its lower half; a song placed elsewhere in its lane is one row move.
    func testDropIndexFollowsThePointerAndAPlacingIsOneRowMove() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let row = table.rect(ofRow: 2)
        func index(atY y: CGFloat) -> Int {
            fixture.list.insertionIndex(at: table.convert(NSPoint(x: row.midX, y: y), to: nil))
        }
        XCTAssertEqual(index(atY: row.minY + 2), 2)
        XCTAssertEqual(index(atY: row.maxY - 2), 3)

        XCTAssertEqual(ArchiveBoardNativeSongListView.singleMove(from: ["a", "b", "c", "d"], to: ["b", "c", "a", "d"])?.from, 0)
        XCTAssertEqual(ArchiveBoardNativeSongListView.singleMove(from: ["a", "b", "c", "d"], to: ["b", "c", "a", "d"])?.to, 2)
        XCTAssertEqual(ArchiveBoardNativeSongListView.singleMove(from: ["a", "b", "c", "d"], to: ["a", "d", "b", "c"])?.from, 3)
        XCTAssertEqual(ArchiveBoardNativeSongListView.singleMove(from: ["a", "b", "c", "d"], to: ["a", "d", "b", "c"])?.to, 1)
        XCTAssertNil(ArchiveBoardNativeSongListView.singleMove(from: ["a", "b", "c", "d"], to: ["b", "a", "d", "c"]))
    }

    func testRealizedCardReceivesLatestMetadataSelectionAndVaultActivity() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        var songs = fixture.songs
        songs[0].virtualTitle = "Updated title"
        songs[0].workflowStatus = .done
        let vault = ProjectVaultCardPresentation(record: ProjectRecord(canonicalTitle: "Song", locations: []))
        fixture.list.apply(ArchiveBoardNativeSongList(
            songs: songs, selectedSongID: songs[0].id,
            vaultPresentations: [songs[0].id: vault], vaultActivity: [songs[0].id: "Copying"],
            viewModel: fixture.model, dropLayout: fixture.layout,
            colorScheme: .dark, reduceMotion: true
        ), animated: false)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? ArchiveBoardCardCell)
        let content = try XCTUnwrap(cell.displayedContent)
        XCTAssertEqual(content.card.song, songs[0])
        XCTAssertTrue(content.card.isSelected)
        XCTAssertEqual(content.card.vaultActivityMessage, "Copying")
        XCTAssertEqual(content.colorScheme, .dark)
        XCTAssertTrue(content.card.viewModel === fixture.model)
    }

    func testHiddenLaneResetsScrollAndOffscreenEditsAreFreshWhenRealized() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let oldHeight = try XCTUnwrap(fixture.layout.frame(for: fixture.songs[0].id)).height
        table.scrollRowToVisible(fixture.songs.count - 1)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        var songs = fixture.songs
        songs[0].virtualTitle = String(repeating: "Long title ", count: 12)
        fixture.list.apply(ArchiveBoardNativeSongList(
            songs: songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
            viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light,
            reduceMotion: true, isBoardVisible: false
        ), animated: false)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        XCTAssertEqual(fixture.list.contentView.bounds.minY, 0, accuracy: 0.5)
        // A row's title holds two lines inside the play button's height, so the
        // edit shows in the realized row's song, not in a taller row.
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? ArchiveBoardCardCell)
        XCTAssertEqual(cell.displayedContent?.card.song, songs[0])
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(fixture.layout.frame(for: songs[0].id)).height, oldHeight)
        XCTAssertTrue(fixture.list.documentView === table)
    }

    func testMembershipChangesAndInteractionOwnerReachReusedRows() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        var songs = Array(fixture.songs.dropFirst())
        let added = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Added"), originalFolderName: "Added", displayTitle: "Added")
        songs.append(added)
        var interactions = 0
        fixture.list.apply(ArchiveBoardNativeSongList(
            songs: songs, selectedSongID: added.id, vaultPresentations: [:], vaultActivity: [:],
            viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: false,
            onInteract: { interactions += 1 }
        ), animated: true)
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        table.scrollRowToVisible(songs.count - 1)
        fixture.window.contentView?.layoutSubtreeIfNeeded()
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: songs.count - 1, makeIfNecessary: false) as? ArchiveBoardCardCell)
        let content = try XCTUnwrap(cell.displayedContent)
        XCTAssertEqual(content.card.song, added)
        content.interaction.perform()
        XCTAssertEqual(interactions, 1)
        fixture.list.apply(ArchiveBoardNativeSongList(
            songs: songs, selectedSongID: added.id, vaultPresentations: [:], vaultActivity: [:],
            viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true,
            onInteract: { interactions += 10 }
        ), animated: false)
        content.interaction.perform()
        XCTAssertEqual(interactions, 11)
        XCTAssertEqual(table.numberOfRows, songs.count)
    }

    /// A status change from a menu, the detail or a key takes one row out of a lane or puts one in.
    /// The other rows stay the same views with their heights and the lane keeps its scroll position;
    /// every row shows its own song, its hairline and its selection.
    func testAStatusChangeWithoutAnimationKeepsTheOtherRowsAndTheScrollPosition() throws {
        let added = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Added"), originalFolderName: "Added", displayTitle: "Added")
        // The row that leaves or joins: above, in and below the rows on screen, and at both ends.
        for scrolledTo in [100, 199] {
            for (leaves, joins) in [(0, nil), (nil, 0), (99, nil), (nil, 99), (101, 101), (199, nil), (nil, 200), (5, nil), (nil, 180)] as [(Int?, Int?)] {
                let context = "scrolled to \(scrolledTo), out \(String(describing: leaves)), in \(String(describing: joins))"
                let fixture = makeFixture()
                defer { fixture.window.close() }
                let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
                fixture.window.contentView?.layoutSubtreeIfNeeded()
                table.scrollRowToVisible(scrolledTo)
                settle(fixture)
                let top = fixture.list.contentView.bounds.minY
                var songs = fixture.songs
                if let leaves { songs.remove(at: leaves) }
                if let joins { songs.insert(added, at: joins) }
                let visible = table.rows(in: table.visibleRect)
                var views: [String: NSTableRowView] = [:]
                for row in visible.location..<NSMaxRange(visible) {
                    views[fixture.songs[row].id] = table.rowView(atRow: row, makeIfNecessary: false)
                }

                let selected = songs[min(visible.location + 2, songs.count - 1)].id
                fixture.list.apply(ArchiveBoardNativeSongList(
                    songs: songs, selectedSongID: selected, vaultPresentations: [:], vaultActivity: [:],
                    viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: false
                ), animated: false)
                settle(fixture)

                XCTAssertEqual(table.numberOfRows, songs.count, context)
                let end = max(0, table.frame.height - fixture.list.contentView.bounds.height)
                XCTAssertEqual(fixture.list.contentView.bounds.minY, min(top, end), accuracy: 0.5, context)
                let rows = table.rows(in: table.visibleRect)
                if top < end { XCTAssertLessThanOrEqual(abs(rows.location - visible.location), 1, context) }
                XCTAssertGreaterThan(rows.length, 5, context)
                for row in rows.location..<NSMaxRange(rows) {
                    let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell, context)
                    let card = try XCTUnwrap(cell.displayedContent?.card)
                    XCTAssertEqual(card.song, songs[row], context)
                    XCTAssertEqual(card.isSelected, songs[row].id == selected, context)
                    let rowView = try XCTUnwrap(table.rowView(atRow: row, makeIfNecessary: false) as? ArchiveBoardCardRow)
                    if let held = views[songs[row].id] { XCTAssertTrue(rowView === held, "row \(row) was built again, \(context)") }
                    XCTAssertEqual(rowView.alphaValue, 1, context)
                    XCTAssertEqual(rowView.frame, table.rect(ofRow: row), context)
                    XCTAssertEqual(rowView.frame.height, 50, accuracy: 0.5, context)
                    XCTAssertEqual(rowView.showsSeparator, ArchiveBoardNativeSongListView.showsSeparator(
                        below: row, count: songs.count, selectedRow: songs.firstIndex { $0.id == selected }), context)
                }
            }
        }
    }

    /// A search, a filter or a sort gives the rows on screen other songs. The rows stay the same views, and the lane
    /// shows what a new lane shows: songs, selection, hairlines, heights and scroll range.
    func testOtherSongsReachTheRowsInPlaceAndShowWhatANewLaneShows() throws {
        let long = String(repeating: "Long title ", count: 12)
        func songs(_ count: Int, _ name: String) -> [Song] {
            (0..<count).map {
                Song(folderPath: URL(fileURLWithPath: "/fixture-only/\(name)-\($0)"), originalFolderName: name,
                     displayTitle: $0 % 3 == 1 ? long : "\(name) \($0)")
            }
        }
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        settle(fixture)
        // Fewer rows than fit, more again, none, and the same songs in another order.
        let steps = [songs(80, "A"), songs(3, "B"), songs(120, "C"), Array(songs(120, "C").reversed()), [], songs(40, "D")]
        for (step, next) in steps.enumerated() {
            let selected = next.count > 4 ? next[4].id : nil
            func lane(_ fixture: Fixture) -> ArchiveBoardNativeSongList {
                ArchiveBoardNativeSongList(
                    songs: next, selectedSongID: selected, vaultPresentations: [:], vaultActivity: [:],
                    viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: false
                )
            }
            let held = table.numberOfRows > 0 ? table.view(atColumn: 0, row: 0, makeIfNecessary: false) : nil
            fixture.list.apply(lane(fixture), animated: false)
            settle(fixture)
            let new = makeFixture()
            defer { new.window.close() }
            new.list.apply(ArchiveBoardNativeSongList(
                songs: [], selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
                viewModel: new.model, dropLayout: new.layout, colorScheme: .light, reduceMotion: false
            ), animated: false)
            settle(new)
            new.list.apply(lane(new), animated: false)
            settle(new)

            let newTable = try XCTUnwrap(new.list.documentView as? NSTableView)
            XCTAssertEqual(table.numberOfRows, next.count, "step \(step)")
            XCTAssertEqual(table.frame.height, newTable.frame.height, accuracy: 0.5, "step \(step)")
            let rows = table.rows(in: table.visibleRect)
            XCTAssertEqual(rows, newTable.rows(in: newTable.visibleRect), "step \(step)")
            for row in rows.location..<NSMaxRange(rows) {
                let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell)
                if row == 0, let held { XCTAssertTrue(cell === held, "step \(step) built the row again") }
                XCTAssertEqual(cell.displayedContent?.card.song, next[row], "step \(step), row \(row)")
                XCTAssertEqual(cell.displayedContent?.card.isSelected, next[row].id == selected, "step \(step), row \(row)")
                XCTAssertEqual(table.rect(ofRow: row), newTable.rect(ofRow: row), "step \(step), row \(row)")
                XCTAssertEqual((table.rowView(atRow: row, makeIfNecessary: false) as? ArchiveBoardCardRow)?.showsSeparator,
                               (newTable.rowView(atRow: row, makeIfNecessary: false) as? ArchiveBoardCardRow)?.showsSeparator,
                               "step \(step), row \(row)")
            }
        }
    }

    /// A row that gets another song keeps its SwiftUI views only when they hold nothing of the old song. A row under
    /// the pointer (hover, a first click, its menu), a selected one, and every row during event tracking start new.
    func testARowThatHoldsStateOfItsSongIsBuiltAgainForAnotherSong() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        settle(fixture)
        @MainActor func apply(_ songs: ArraySlice<Song>, selected: Int? = nil) {
            fixture.list.apply(ArchiveBoardNativeSongList(
                songs: Array(songs), selectedSongID: selected.map { fixture.songs[$0].id }, vaultPresentations: [:], vaultActivity: [:],
                viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true
            ), animated: false)
            settle(fixture)
        }
        func cell(_ row: Int) -> ArchiveBoardCardCell? { table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell }
        func generations() -> [Int?] { (0..<4).map { cell($0)?.displayedContent?.generation } }
        /// Which of the first four rows were built again.
        func rebuilt(_ change: () -> Void) -> [Bool] {
            let before = generations()
            change()
            return zip(before, generations()).map { $0 != $1 }
        }

        XCTAssertEqual(rebuilt { apply(fixture.songs[10...]) }, [false, false, false, false])
        cell(1)?.hover.isInside = true
        XCTAssertEqual(rebuilt { apply(fixture.songs[20...]) }, [false, true, false, false])
        cell(1)?.hover.isInside = false
        XCTAssertEqual(rebuilt { apply(fixture.songs[30...], selected: 32) }, [false, false, true, false], "a selected song comes")
        XCTAssertEqual(rebuilt { apply(fixture.songs[40...]) }, [false, false, true, false], "and goes")
        XCTAssertEqual(rebuilt { apply(fixture.songs[40...], selected: 40) }, [false, false, false, false], "the same song keeps its views")

        // VoiceOver keeps its cursor on a card from another process: an action it holds must not reach another song.
        fixture.list.assistiveCursorIsOn = { true }
        XCTAssertEqual(rebuilt { apply(fixture.songs[40...]) }, [false, false, false, false], "the same songs keep their views")
        let held = (0..<4).compactMap(cell)
        let heldGenerations = held.map { $0.displayedContent?.generation }
        apply(fixture.songs[50...])
        for (cell, generation) in zip(held, heldGenerations) where cell.window != nil {
            XCTAssertNotEqual(cell.displayedContent?.generation, generation)
        }
        fixture.list.assistiveCursorIsOn = { false }
        apply(fixture.songs[40...])

        // An open context menu tracks events: no card may take another song under it.
        let cells = (0..<4).compactMap(cell)
        let before = cells.map { $0.displayedContent?.generation }
        let change: @MainActor () -> Void = { apply(fixture.songs[60...]) }
        RunLoop.main.perform(inModes: [.eventTracking]) { MainActor.assumeIsolated(change) }
        RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(1))
        XCTAssertEqual(cell(3)?.displayedContent?.card.song, fixture.songs[63])
        for (row, (cell, generation)) in zip(cells, before).enumerated()
        where cell.displayedContent?.card.song.id != fixture.songs[40 + row].id {
            XCTAssertNotEqual(cell.displayedContent?.generation, generation, "row \(row)")
        }
    }

    /// The rows stay in the window behind a song detail. A pointer that left a card meanwhile must not leave its
    /// hover there, and the other cards keep their views.
    func testTheReturningBoardBuildsOnlyTheCardThePointerLeftAgain() throws {
        let fixture = makeFixture()
        defer { fixture.window.close() }
        // Far from the real pointer, which decides about one more card.
        fixture.window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        let table = try XCTUnwrap(fixture.list.documentView as? NSTableView)
        settle(fixture)
        @MainActor func show(_ visible: Bool) {
            fixture.list.apply(ArchiveBoardNativeSongList(
                songs: fixture.songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
                viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true,
                isBoardVisible: visible
            ), animated: false)
            settle(fixture)
        }
        func cell(_ row: Int) -> ArchiveBoardCardCell? { table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell }
        let hosts = (0..<4).map { cell($0)?.subviews.first }
        let frames = (0..<4).map { fixture.layout.frame(for: fixture.songs[$0].id) }

        show(false)
        cell(1)?.hover.isInside = true
        show(true)

        XCTAssertEqual(cell(1)?.hover.isInside, false)
        XCTAssertEqual((0..<4).map { cell($0)?.subviews.first === hosts[$0] }, [true, false, true, true])
        XCTAssertEqual(cell(1)?.subviews.count, 1)
        XCTAssertEqual(cell(1)?.displayedContent?.card.song, fixture.songs[1])
        XCTAssertEqual((0..<4).map { fixture.layout.frame(for: fixture.songs[$0].id) }, frames)
    }

    /// A song joins as the first card while the lane is scrolled down by less than a card.
    func testARowThatJoinsAboveNearTheTopLeavesNoGap() throws {
        let added = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Added"), originalFolderName: "Added", displayTitle: "Added")
        for animated in [false, true] {
            for offset in [0, 10, 20, 60] as [CGFloat] {
                let fixture = makeFixture()
                defer { fixture.window.close() }
                let clip = fixture.list.contentView
                settle(fixture)
                clip.scroll(to: NSPoint(x: 0, y: offset))
                fixture.list.reflectScrolledClipView(clip)
                settle(fixture)
                fixture.list.apply(ArchiveBoardNativeSongList(
                    songs: [added] + fixture.songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
                    viewModel: fixture.model, dropLayout: fixture.layout, colorScheme: .light, reduceMotion: true
                ), animated: animated)
                settle(fixture)
                XCTAssertEqual(clip.bounds.minY, offset, accuracy: 0.5, "scrolled by \(offset), animated \(animated)")
            }
        }
    }

    /// The list corrects a scroll position past its end on the next turn.
    private func settle(_ fixture: Fixture) {
        for _ in 0..<2 {
            fixture.window.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private func makeFixture(boardScroll: ArchiveBoardScrollController? = nil) -> Fixture {
        let model = ArchiveLibraryStore(context: TestToolContext.make())
        let songs = (0..<200).map {
            Song(folderPath: URL(fileURLWithPath: "/fixture-only/Song-\($0)"), originalFolderName: "Song", displayTitle: "Song")
        }
        let layout = ArchiveBoardDropLayout()
        let container = ColumnFrameSpace(frame: NSRect(x: 0, y: 0, width: 204, height: 508))
        let list = ArchiveBoardNativeSongListView(frame: container.bounds)
        container.addSubview(list)
        let window = NSWindow(contentRect: container.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = container
        list.apply(ArchiveBoardNativeSongList(
            songs: songs, selectedSongID: nil, vaultPresentations: [:], vaultActivity: [:],
            viewModel: model, dropLayout: layout, colorScheme: .light, reduceMotion: true,
            boardScroll: boardScroll
        ), animated: false)
        window.orderFront(nil)
        return Fixture(window: window, container: container, list: list, songs: songs, layout: layout, model: model)
    }

    private struct Fixture {
        let window: NSWindow
        let container: NSView
        let list: ArchiveBoardNativeSongListView
        let songs: [Song]
        let layout: ArchiveBoardDropLayout
        let model: ArchiveLibraryStore
    }
}

private final class LaneWheelReceiver: NSScrollView {
    var received: NSEvent?
    override func scrollWheel(with event: NSEvent) { received = event }
}

private final class ColumnFrameSpace: NSView, ArchiveBoardColumnFrameSpace {
    override var isFlipped: Bool { true }
}
