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

    func testRepeatsAnywhereKeepTheFirstOccurrenceInCatalogOrder() {
        let input = [song("a"), song("b", note: "first b"), song("c"), song("b", note: "second b"), song("d"), song("a", note: "second a"), song("e")]
        let result = SongCatalogDeduplicator.uniqueByID(input)
        XCTAssertEqual(result.map(\.originalFolderName), ["a", "b", "c", "d", "e"])
        XCTAssertEqual(result[1].appNote, "first b")
        XCTAssertNil(result[0].appNote)
        XCTAssertEqual(SongCatalogDeduplicator.uniqueByID([song("x"), song("x")]).count, 1)
        XCTAssertEqual(SongCatalogDeduplicator.uniqueByID([]).count, 0)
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

    // MARK: - Songs differing from the held catalog
}
