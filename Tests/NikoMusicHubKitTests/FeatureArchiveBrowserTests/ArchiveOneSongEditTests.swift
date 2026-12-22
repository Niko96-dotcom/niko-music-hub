@testable import NikoMusicHubKit
import Combine
import Foundation
import NikoMusicCore
import XCTest

/// An edit of one song goes into the browse list, the board lanes and the catalog in place.
/// These tests hold that shortcut to the full pass, over random edits and inputs.
@MainActor
final class ArchiveOneSongEditTests: XCTestCase {
    func testEveryRandomEditGivesTheListAndLanesOfTheFullPass() throws {
        var inPlace = 0, moved = 0, full = 0
        for seed in 1...4 as ClosedRange<UInt64> {
            var random = SeededGenerator(seed: seed)
            let model = ArchiveLibraryStore(context: TestToolContext.make(), archiveRootWatcher: NoopArchiveRootWatcher())
            model.applyCatalogEdit(.load((0..<70).map { randomSong($0, using: &random) }))
            let board = ArchiveBoardProjectionCache(songs: model.browse.filteredSongs, version: model.browse.listVersion)
            // What `ArchiveBoardView` does with each published list.
            let lanes = model.browse.$filteredSongs.sink { songs in
                board.refresh(with: songs, preservingOrder: model.browse.isSearching, version: model.browse.listVersion)
            }
            for step in 0..<500 {
                let before = model.songs, version = model.browse.listVersion
                var what = "input"
                if Int.random(in: 0..<8, using: &random) == 0 {
                    changeInput(of: model.browse, using: &random)
                } else {
                    var song = model.songs[Int.random(in: model.songs.indices, using: &random)]
                    what = edit(&song, using: &random)
                    let songs = Int.random(in: 0..<12, using: &random) == 0 ? [song, model.songs[0]] : [song]
                    model.applyCatalogEdit(.replace(songs))
                    // The slow way to the same catalog.
                    var expected = before
                    for song in songs { expected[try XCTUnwrap(expected.firstIndex { $0.id == song.id })] = song }
                    XCTAssertEqual(model.songs, expected)
                    XCTAssertEqual(model.scannedSongs, expected)
                    if model.browse.listVersion != version {
                        switch model.browse.listVersion.edit {
                        case nil: full += 1
                        case let edit?: if edit.keepsPlace { inPlace += 1 } else { moved += 1 }
                        }
                    }
                }
                let context = "seed \(seed), step \(step), \(what), \(model.browse.selectedShelf), \(model.browse.sortMode)"
                let expected = ArchiveBrowseProjection.project(model.browse.state())
                XCTAssertEqual(model.browse.filteredSongs, expected.filteredSongs, context)
                XCTAssertEqual(model.browse.isSearching, expected.isSearching, context)
                XCTAssertEqual(model.browse.searchMatchSummaries, expected.searchMatchSummaries, context)
                XCTAssertEqual(board.columns, ArchiveBoardProjection.columns(
                    from: expected.filteredSongs, preservingOrder: expected.isSearching), context)
                guard model.browse.filteredSongs == expected.filteredSongs else { return }
            }
            lanes.cancel()
        }
        // Each way really ran, or the comparison above proves nothing.
        XCTAssertGreaterThan(inPlace, 200)
        XCTAssertGreaterThan(moved, 50)
        XCTAssertGreaterThan(full, 100)
    }

    /// The usual edit is not a full pass, and only the lanes that show the song change.
    func testANoteAndAStatusChangeTouchOnlyTheirOwnLanes() {
        var random = SeededGenerator(seed: 9)
        let songs = (0..<40).map { index in
            var song = randomSong(index, using: &random)
            song.workflowStatus = [nil, .songstarterBeat, .song, .prod][index % 4]
            song.boardPosition = Double(index)
            return song
        }
        let model = ArchiveLibraryStore(context: TestToolContext.make(), archiveRootWatcher: NoopArchiveRootWatcher())
        model.applyCatalogEdit(.load(songs))
        let board = ArchiveBoardProjectionCache(songs: model.browse.filteredSongs, version: model.browse.listVersion)
        func laneIDs(changedBy edit: (inout Song) -> Void) -> [String] {
            let held = board.columns
            var song = songs[5]
            edit(&song)
            model.applyCatalogEdit(.replace([song]))
            XCTAssertNotNil(model.browse.listVersion.edit)
            XCTAssertTrue(board.refresh(with: model.browse.filteredSongs, version: model.browse.listVersion))
            return zip(held, board.columns).filter { !$0.songs.sharesStorage(with: $1.songs) }.map(\.0.id)
        }

        XCTAssertEqual(laneIDs { $0.appNote = "A note" }, ["songstarter_beat"])
        XCTAssertEqual(Set(laneIDs { $0.workflowStatus = .prod }), ["songstarter_beat", "prod"])
        XCTAssertTrue(model.songs.sharesStorage(with: model.scannedSongs), "the catalog keeps one copy")
    }

    /// Lists the board did not see in between are never taken for the edit of the held one.
    func testAMissedListIsAFullPass() {
        var random = SeededGenerator(seed: 11)
        let model = ArchiveLibraryStore(context: TestToolContext.make(), archiveRootWatcher: NoopArchiveRootWatcher())
        model.applyCatalogEdit(.load((0..<10).map { randomSong($0, using: &random) }))
        let board = ArchiveBoardProjectionCache(songs: model.browse.filteredSongs, version: model.browse.listVersion)
        for index in [2, 3] {
            var song = model.songs[index]
            song.appNote = "Edit \(index)"
            model.applyCatalogEdit(.replace([song]))
        }
        board.refresh(with: model.browse.filteredSongs, version: model.browse.listVersion)
        XCTAssertEqual(board.columns, ArchiveBoardProjection.columns(from: model.browse.filteredSongs))
    }

    /// A drop asks for its own lane only.
    func testOneColumnIsTheSameColumnOfTheFullProjection() {
        var random = SeededGenerator(seed: 12)
        let songs = (0..<200).map { randomSong($0, using: &random) }
        for preservingOrder in [false, true] {
            for column in ArchiveBoardProjection.columns(from: songs, preservingOrder: preservingOrder) {
                XCTAssertFalse(column.songs.isEmpty)
                XCTAssertEqual(ArchiveBoardProjection.column(column.status, from: songs, preservingOrder: preservingOrder), column)
            }
        }
    }

    /// Archive-only projections, doubled ids and songs the lists do not hold.
    func testCatalogReplaceMatchesTheSongBySongRule() {
        for seed in 1...200 as ClosedRange<UInt64> {
            var random = SeededGenerator(seed: seed)
            let baseline = (0..<8).map { randomSong($0, using: &random) }
            let archived = (20..<22).map { randomSong($0, using: &random) }
            var visible = baseline
            if Bool.random(using: &random) { visible += archived }
            if Int.random(in: 0..<4, using: &random) == 0 { visible.append(randomSong(3, using: &random)) }
            var catalog = SongCatalog()
            _ = catalog.replaceAll(scanned: visible.count == 8 ? visible : baseline, visible: visible)
            var scanned = baseline
            var byID = Dictionary(visible.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
            for _ in 0..<12 {
                let batch = (0..<Int.random(in: 0...3, using: &random)).map { _ in
                    randomSong([0, 1, 2, 3, 7, 20, 21, 30].randomElement(using: &random)!, using: &random)
                }
                let archiveIDs = Set(archived.map(\.id))
                let change = catalog.replace(batch, isArchiveOnly: { archiveIDs.contains($0.id) })
                var expected = SongCatalogChange()
                for song in batch {
                    if let held = byID[song.id], held != song, let index = visible.firstIndex(where: { $0.id == song.id }) {
                        expected.visibleChanged = true
                        expected.changed.append(.init(before: held, after: song))
                        visible[index] = song
                        byID[song.id] = song
                    }
                    if let index = scanned.firstIndex(where: { $0.id == song.id }) {
                        if scanned[index] != song { expected.scannedChanged = true; scanned[index] = song }
                    } else if !archiveIDs.contains(song.id) {
                        expected.scannedChanged = true
                        scanned.append(song)
                    }
                }
                XCTAssertEqual(change, expected, "seed \(seed)")
                XCTAssertEqual(catalog.visible, visible, "seed \(seed)")
                XCTAssertEqual(catalog.scanned, scanned, "seed \(seed)")
                for (id, song) in byID { XCTAssertEqual(catalog.song(id: id), song, "seed \(seed)") }
            }
        }
    }

    // MARK: - Random songs and edits

    /// Few values, so equal dates, equal titles, equal places and songs without a date are common.
    private let titles = ["Neon", "neon", "Ocean", "Ócean", "Sunset 2", "Sunset 10", ""] + (0..<30).map { "Take \($0)" }

    private func date(using random: inout SeededGenerator) -> Date {
        Date(timeIntervalSince1970: Double(Int.random(in: 1...60, using: &random)) * 86_400 * 300)
    }

    private func randomSong(_ index: Int, using random: inout SeededGenerator) -> Song {
        let folder = URL(fileURLWithPath: "/tmp/one-song-edit/\(index)", isDirectory: true)
        let versions = (0..<Int.random(in: 0...2, using: &random)).map {
            ProjectVersion(filePath: folder.appendingPathComponent("v\($0).cpr"), fileName: "v\($0).cpr", modifiedAt: date(using: &random))
        }
        let previews = (0..<Int.random(in: 0...2, using: &random)).map {
            PreviewCandidate(filePath: folder.appendingPathComponent("p\($0).wav"), fileName: "p\($0).wav",
                             folderRole: [.mixdown, .stems, .root].randomElement(using: &random)!,
                             modifiedAt: date(using: &random), detectedRole: .mainMix)
        }
        return Song(
            folderPath: folder, originalFolderName: "\(index)", displayTitle: titles.randomElement(using: &random)!,
            projectVersions: versions, previewCandidates: previews,
            scanWarnings: Int.random(in: 0..<4, using: &random) == 0 ? ["warning"] : [],
            mainPreviewCandidateID: previews.first?.id,
            workflowStatus: ([nil] + ProjectWorkflowStatus.allCases).randomElement(using: &random)!
        )
    }

    private func edit(_ song: inout Song, using random: inout SeededGenerator) -> String {
        switch Int.random(in: 0..<9, using: &random) {
        case 0, 1:
            song.appNote = "Note \(Int.random(in: 0..<1_000, using: &random))"
            return "note"
        case 2:
            song.virtualTitle = titles.randomElement(using: &random)
            return "title"
        case 3, 4:
            song.workflowStatus = ([nil] + ProjectWorkflowStatus.allCases).randomElement(using: &random)!
            song.boardPosition = nil
            return "status"
        case 5:
            song.boardPosition = Double(Int.random(in: -3...3, using: &random))
            return "place"
        case 6:
            song.isIgnored.toggle()
            return "hidden"
        case 7:
            song.ignoredCPRVersionIDs = song.projectVersions.filter { _ in Bool.random(using: &random) }.map(\.id)
            return "project"
        default:
            let fresh = randomSong(Int(song.originalFolderName)!, using: &random)
            song.previewCandidates = fresh.previewCandidates
            song.mainPreviewCandidateID = fresh.mainPreviewCandidateID
            return "previews"
        }
    }

    private func changeInput(of browse: ArchiveBrowseModel, using random: inout SeededGenerator) {
        switch Int.random(in: 0..<9, using: &random) {
        case 0, 1:
            browse.setSortMode(ArchiveBrowseSortMode.allCases.randomElement(using: &random)!)
        case 2:
            browse.selectShelf(Bool.random(using: &random) ? .allSongs : ArchiveSmartShelf.allCases.randomElement(using: &random)!,
                               defaultCollaboratorID: nil)
        case 3:
            browse.toggleShowHiddenSongs()
        case 4:
            browse.toggleBrowseFilter([.hasStems, .noPreview, .hasWarnings, .workflowStatus(.songstarterBeat)].randomElement(using: &random)!)
        case 5, 6, 7:
            // The full reset, or the filters soon leave no song.
            [ArchiveBrowseFilter.hasStems, .noPreview, .hasWarnings, .workflowStatus(.songstarterBeat)]
                .filter { browse.browseFilter.contains($0) }.forEach(browse.toggleBrowseFilter)
            browse.selectShelf(.allSongs, defaultCollaboratorID: nil)
            browse.clearSearch()
        default:
            browse.setSearchQuery("neon", immediate: true)
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
