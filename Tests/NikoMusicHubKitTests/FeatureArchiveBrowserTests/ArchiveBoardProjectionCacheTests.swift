import NikoMusicCore
@testable import NikoMusicHubKit
import XCTest

@MainActor
final class ArchiveBoardProjectionCacheTests: XCTestCase {
    func testSearchOrderAndClearingSearchWithIdenticalSongs() {
        let firstMatch = song("/tmp/z", title: "Zebra", status: .done)
        let secondMatch = song("/tmp/a", title: "Alpha", status: .done)
        let songs = [firstMatch, secondMatch]
        let cache = ArchiveBoardProjectionCache(songs: songs, preservingOrder: true)
        XCTAssertEqual(cache.columns.first { $0.status == .done }?.songs.map(\.id), songs.map(\.id))
        XCTAssertFalse(cache.refresh(with: songs, preservingOrder: true))
        XCTAssertTrue(cache.refresh(with: songs, preservingOrder: false))
        XCTAssertEqual(cache.columns.first { $0.status == .done }?.songs.map(\.id), [secondMatch.id, firstMatch.id])
        XCTAssertTrue(cache.refresh(with: songs, preservingOrder: true))
        XCTAssertEqual(cache.columns.first { $0.status == .done }?.songs.map(\.id), songs.map(\.id))
    }

    func testChangedFilteredSongsRebuildsProjectionAndMovesCard() {
        let draft = song("/tmp/draft", title: "Draft", status: nil)
        let cache = ArchiveBoardProjectionCache(songs: [draft])
        let initialGeneration = cache.projectionGeneration

        var finished = draft
        finished.workflowStatus = .done

        XCTAssertTrue(cache.refresh(with: [finished]))
        XCTAssertEqual(cache.projectionGeneration, initialGeneration + 1)
        XCTAssertEqual(
            cache.columns.first(where: { $0.status == .done })?.songs.map(\.id),
            [finished.id]
        )
        XCTAssertTrue(
            cache.columns.first(where: { $0.status == nil })?.songs.isEmpty == true
        )
    }

    private func song(
        _ path: String,
        title: String,
        status: ProjectWorkflowStatus?
    ) -> Song {
        Song(
            folderPath: URL(fileURLWithPath: path, isDirectory: true),
            originalFolderName: title,
            displayTitle: title,
            workflowStatus: status
        )
    }
}
