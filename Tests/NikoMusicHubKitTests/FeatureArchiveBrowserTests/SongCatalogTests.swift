@testable import NikoMusicHubKit
import Foundation
import NikoMusicCore
import XCTest

/// The catalog's lists, index and change rules, without a view model.
final class SongCatalogTests: XCTestCase {
    private func song(_ name: String, title: String? = nil) -> Song {
        Song(
            folderPath: URL(fileURLWithPath: "/tmp/song-catalog/\(name)", isDirectory: true),
            originalFolderName: name,
            displayTitle: title ?? name
        )
    }

    private func loaded(_ songs: [Song]) -> SongCatalog {
        var catalog = SongCatalog()
        _ = catalog.replaceAll(scanned: songs, visible: songs)
        return catalog
    }

    func testChangeNamesChangedAndNewSongsWithTheirOldValuesAndRemovedIDs() {
        let a = song("A"), b = song("B"), c = song("C")
        var catalog = loaded([a, b])
        let renamedB = song("B", title: "B renamed")

        let change = catalog.replaceAll(scanned: [renamedB, c], visible: [renamedB, c])

        XCTAssertTrue(change.scannedChanged)
        XCTAssertTrue(change.visibleChanged)
        XCTAssertEqual(change.changed, [SongCatalogChange.ChangedSong(before: b, after: renamedB)],
                       "a new song is not a changed song")
        XCTAssertEqual(change.removed, [a])
    }

    func testScannedAddingSortsANewSongByTitleAndReplacesAKnownOne() {
        let alpha = song("Alpha"), charlie = song("Charlie")
        let catalog = loaded([charlie, alpha])

        XCTAssertEqual(catalog.scannedAdding(song("Bravo")).map(\.originalFolderName), ["Alpha", "Bravo", "Charlie"])
        let renamedAlpha = song("Alpha", title: "Zulu")
        XCTAssertEqual(catalog.scannedAdding(renamedAlpha), [charlie, renamedAlpha], "a known song keeps its place")
    }

    func testRemoveAllReportsEveryVisibleID() {
        let a = song("A"), archived = song("Archived")
        var catalog = loaded([a])
        _ = catalog.replaceAll(scanned: [a], visible: [a, archived])

        let change = catalog.removeAll()

        XCTAssertEqual(change.removed, [a, archived])
        XCTAssertTrue(change.scannedChanged && change.visibleChanged)
        XCTAssertTrue(catalog.visible.isEmpty && catalog.scanned.isEmpty)
        XCTAssertNil(catalog.song(id: a.id))
        XCTAssertTrue(catalog.removeAll().isEmpty, "an empty catalog has nothing to remove")
    }
}
