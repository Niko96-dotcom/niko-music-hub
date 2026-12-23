@testable import NikoMusicCore
import XCTest

final class ArchivePhases15to18Tests: XCTestCase {
    func testCollaboratorSearchMatch() {
        var song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/collab", isDirectory: true),
            originalFolderName: "Collab Song",
            displayTitle: "Collab Song"
        )
        song.collaboratorNames = ["Alex Producer"]
        let tokens = MusicSearchMatcher.tokens(from: "alex")
        XCTAssertTrue(MusicSearchMatcher.matches(song: song, queryTokens: tokens))
        let details = MusicSearchMatcher.matchDetails(song: song, queryTokens: tokens)
        XCTAssertEqual(details.first?.kind, .collaborator)
    }

    func testSortTitleAZ() {
        let b = Song(folderPath: URL(fileURLWithPath: "/tmp/b", isDirectory: true), originalFolderName: "b", displayTitle: "Bravo")
        let a = Song(folderPath: URL(fileURLWithPath: "/tmp/a", isDirectory: true), originalFolderName: "a", displayTitle: "Alpha")
        let sorted = ArchiveBrowseSortMode.sort([b, a], mode: .titleAZ)
        XCTAssertEqual(sorted.map(\.displayTitle), ["Alpha", "Bravo"])
    }

    func testBrowseFilterNoPreview() {
        let withPreview = Song(
            folderPath: URL(fileURLWithPath: "/tmp/p", isDirectory: true),
            originalFolderName: "p",
            displayTitle: "p",
            mainPreviewCandidateID: "x"
        )
        let without = Song(
            folderPath: URL(fileURLWithPath: "/tmp/n", isDirectory: true),
            originalFolderName: "n",
            displayTitle: "n"
        )
        let filtered = ArchiveBrowseFilter.apply([withPreview, without], filter: .noPreview)
        XCTAssertEqual(filtered.map(\.displayTitle), ["n"])
    }
}
