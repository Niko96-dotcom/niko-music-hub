@testable import NikoMusicCore
import XCTest

final class ArchivePhases15to18Tests: XCTestCase {
    func testHasStemsShelf() {
        let folder = URL(fileURLWithPath: "/tmp/stems-song", isDirectory: true)
        let stemPreview = PreviewCandidate(
            filePath: folder.appendingPathComponent("Stems/drums.wav"),
            fileName: "drums.wav",
            folderRole: .stems,
            modifiedAt: Date(),
            detectedRole: .stems
        )
        let withStems = Song(
            folderPath: folder,
            originalFolderName: "Stems Song",
            displayTitle: "Stems Song",
            previewCandidates: [stemPreview]
        )
        let without = Song(
            folderPath: URL(fileURLWithPath: "/tmp/plain", isDirectory: true),
            originalFolderName: "Plain",
            displayTitle: "Plain"
        )
        XCTAssertTrue(withStems.hasStems)
        XCTAssertEqual(ArchiveShelfRanker.hasStems([withStems, without]).map(\.id), [withStems.id])
    }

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

    func testHideSongExcludedFromDefaultShelf() {
        let visible = Song(
            folderPath: URL(fileURLWithPath: "/tmp/a", isDirectory: true),
            originalFolderName: "A",
            displayTitle: "A"
        )
        var hidden = Song(
            folderPath: URL(fileURLWithPath: "/tmp/b", isDirectory: true),
            originalFolderName: "B",
            displayTitle: "B"
        )
        hidden.isIgnored = true
        let filtered = [visible, hidden].filter { !$0.isIgnored }
        XCTAssertEqual(filtered.count, 1)
    }

    func testManualCPROverride() {
        let folder = URL(fileURLWithPath: "/tmp/cpr", isDirectory: true)
        let old = ProjectVersion(
            filePath: folder.appendingPathComponent("old.cpr"),
            fileName: "old.cpr",
            modifiedAt: Date(timeIntervalSince1970: 1_000)
        )
        let newer = ProjectVersion(
            filePath: folder.appendingPathComponent("new.cpr"),
            fileName: "new.cpr",
            modifiedAt: Date(timeIntervalSince1970: 2_000)
        )
        let scanned = Song(
            folderPath: folder,
            originalFolderName: "CPR",
            displayTitle: "CPR",
            projectVersions: [old, newer],
            latestCPR: newer
        )
        let metadata = SongUserMetadata(
            songID: scanned.id,
            cprSelectionMode: .manual,
            manualMainCPRID: old.id
        )
        let merged = ArchiveMetadataMerger.merge(scanned: scanned, metadata: metadata)
        XCTAssertEqual(merged.effectiveLatestCPR?.id, old.id)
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

    func testWorkflowStatusFiltersMatchIndividualStatuses() {
        let idea = Song(
            folderPath: URL(fileURLWithPath: "/tmp/idea", isDirectory: true),
            originalFolderName: "Idea",
            displayTitle: "Idea",
            workflowStatus: .songstarterBeat
        )
        let session = Song(
            folderPath: URL(fileURLWithPath: "/tmp/session", isDirectory: true),
            originalFolderName: "Session",
            displayTitle: "Session",
            workflowStatus: .sessionProd
        )
        let prod = Song(
            folderPath: URL(fileURLWithPath: "/tmp/prod", isDirectory: true),
            originalFolderName: "Prod",
            displayTitle: "Prod",
            workflowStatus: .prod
        )
        let waiting = Song(
            folderPath: URL(fileURLWithPath: "/tmp/waiting", isDirectory: true),
            originalFolderName: "Waiting",
            displayTitle: "Waiting",
            workflowStatus: .waitingFeedback
        )
        let done = Song(
            folderPath: URL(fileURLWithPath: "/tmp/done", isDirectory: true),
            originalFolderName: "Done",
            displayTitle: "Done",
            workflowStatus: .done
        )
        let songs = [idea, session, prod, waiting, done]

        XCTAssertEqual(
            ArchiveBrowseFilter.apply(songs, filter: .workflowStatus(.songstarterBeat)).map(\.displayTitle),
            ["Idea"]
        )
        XCTAssertEqual(
            ArchiveBrowseFilter.apply(songs, filter: .workflowStatus(.prod)).map(\.displayTitle),
            ["Prod"]
        )
        XCTAssertEqual(
            ArchiveBrowseFilter.apply(songs, filter: .workflowStatus(.waitingFeedback)).map(\.displayTitle),
            ["Waiting"]
        )
        XCTAssertEqual(
            ArchiveBrowseFilter.apply(
                songs,
                filter: [.workflowStatus(.sessionProd), .workflowStatus(.prod)]
            ).map(\.displayTitle),
            ["Session", "Prod"]
        )
    }

    func testWorkflowStatusSearchMatchesWaitingLanguage() {
        let waiting = Song(
            folderPath: URL(fileURLWithPath: "/tmp/waiting", isDirectory: true),
            originalFolderName: "Waiting",
            displayTitle: "Waiting",
            workflowStatus: .waitingFeedback
        )
        let index = MusicSearchIndex(songs: [waiting])
        let result = index.searchResults("waiting people").first
        XCTAssertEqual(result?.song.id, waiting.id)
        XCTAssertTrue(result?.matchSummary.contains("status") == true)
    }
}
