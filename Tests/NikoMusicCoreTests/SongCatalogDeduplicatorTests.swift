import Foundation
@testable import NikoMusicCore
import XCTest

/// Catalog-level song comparison: `SongCatalogDeduplicator` (repeats, shared storage) and `songsDiffering(from:)`.
final class SongCatalogDeduplicatorTests: XCTestCase {
    private func song(_ name: String, note: String? = nil) -> Song {
        Song(folderPath: URL(fileURLWithPath: "/tmp/catalog/\(name)", isDirectory: true),
             originalFolderName: name, displayTitle: name, appNote: note)
    }

    /// A song with a project version and a preview, so storage sharing covers the nested arrays.
    private func fullSong(_ name: String) -> Song {
        let folder = URL(fileURLWithPath: "/fixture-only/\(name)", isDirectory: true)
        let version = ProjectVersion(filePath: folder.appendingPathComponent("\(name).cpr"), fileName: "\(name).cpr", modifiedAt: .distantPast)
        let preview = PreviewCandidate(filePath: folder.appendingPathComponent("\(name).wav"), fileName: "\(name).wav", folderRole: .mixdown, modifiedAt: .distantPast, detectedRole: .mainMix)
        return Song(folderPath: folder, originalFolderName: name, displayTitle: name, projectVersions: [version], previewCandidates: [preview], latestCPR: version)
    }

    // MARK: - Unique by ID

    func testUniqueCatalogIsReturnedAsItIsWithTheSameStorage() {
        let songs = (0..<50).map { song("S\($0)") }
        let result = SongCatalogDeduplicator.uniqueByID(songs)
        XCTAssertEqual(result, songs)
        XCTAssertTrue(songs.withUnsafeBufferPointer { a in result.withUnsafeBufferPointer { b in a.baseAddress == b.baseAddress } })
    }

    func testRepeatsAnywhereKeepTheFirstOccurrenceInCatalogOrder() {
        let input = [song("a"), song("b", note: "first b"), song("c"), song("b", note: "second b"), song("d"), song("a", note: "second a"), song("e")]
        let result = SongCatalogDeduplicator.uniqueByID(input)
        XCTAssertEqual(result.map(\.originalFolderName), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(result[1].appNote, "first b")
        XCTAssertNil(result[0].appNote)
        XCTAssertEqual(SongCatalogDeduplicator.uniqueByID([song("x"), song("x")]).count, 1)
        XCTAssertEqual(SongCatalogDeduplicator.uniqueByID([]).count, 0)
    }

    /// Two records with the same ID but different display titles: the first record's title survives.
    func testRepeatWithAConflictingTitleKeepsTheFirstTitle() {
        func titled(_ path: String, _ title: String) -> Song {
            Song(folderPath: URL(fileURLWithPath: path, isDirectory: true), originalFolderName: title, displayTitle: title)
        }
        let first = titled("/tmp/catalog/song-a", "First")
        let repeated = titled("/tmp/catalog/song-a", "Duplicate")
        XCTAssertEqual(first.id, repeated.id)
        let result = SongCatalogDeduplicator.uniqueByID([first, repeated, titled("/tmp/catalog/song-b", "Second")])
        XCTAssertEqual(result.map(\.effectiveDisplayTitle), ["First", "Second"])
    }

    // MARK: - Sharing unchanged values

    func testIdenticalDecodedSnapshotSharesThePreviousArray() throws {
        let previous = [fullSong("A"), fullSong("B")]
        let incoming = try JSONDecoder().decode([Song].self, from: JSONEncoder().encode(previous))
        let shared = SongCatalogDeduplicator.sharingUnchangedValues(incoming, from: previous)
        XCTAssertEqual(shared, incoming)
        previous.withUnsafeBufferPointer { old in
            shared.withUnsafeBufferPointer { new in XCTAssertEqual(old.baseAddress, new.baseAddress) }
        }
    }

    func testChangedMetadataFilesMembershipAndOrderFollowTheIncomingSnapshot() throws {
        let previous = [fullSong("A"), fullSong("B"), fullSong("Removed")]
        var changed = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(previous[1]))
        changed.virtualTitle = "New title"
        changed.workflowStatus = .done
        changed.appNote = "New note"
        changed.previewCandidates = []
        changed.latestCPR = nil
        changed.projectVersions = []
        let same = try JSONDecoder().decode(Song.self, from: JSONEncoder().encode(previous[0]))
        let incoming = [changed, fullSong("Added"), same]
        let shared = SongCatalogDeduplicator.sharingUnchangedValues(incoming, from: previous)
        XCTAssertEqual(shared, incoming)
        previous[0].previewCandidates.withUnsafeBufferPointer { old in
            shared[2].previewCandidates.withUnsafeBufferPointer { new in XCTAssertEqual(old.baseAddress, new.baseAddress) }
        }
        XCTAssertTrue(SongCatalogDeduplicator.sharingUnchangedValues([], from: previous).isEmpty)
    }

    // MARK: - Songs differing from the held catalog

    private func held(_ count: Int) -> [String: Song] {
        Dictionary(uniqueKeysWithValues: (0..<count).map { (song("S\($0)").id, song("S\($0)")) })
    }

    func testEqualSongsThatShareNoStorageAreNotDifferent() {
        XCTAssertEqual((0..<2_000).map { song("S\($0)") }.songsDiffering(from: held(2_000)), [])
    }

    func testChangedAndNewSongsAreReturnedInOrder() {
        var incoming = (0..<2_000).map { song("S\($0)") }
        incoming[1_500] = song("S1500", note: "edited")
        incoming[3] = song("S3", note: "edited")
        incoming.append(song("S5000"))
        XCTAssertEqual(incoming.songsDiffering(from: held(2_000)).map(\.id), [song("S3").id, song("S1500").id, song("S5000").id])
    }

    func testEverySongIsNewAgainstAnEmptyCatalog() {
        let incoming = (0..<10).map { song("S\($0)") }
        XCTAssertEqual(incoming.songsDiffering(from: [:]), incoming)
    }
}
