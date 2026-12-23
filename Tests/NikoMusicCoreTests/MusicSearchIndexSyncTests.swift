import XCTest
@testable import NikoMusicCore

/// Keeping the index current: `sync(from:)` and `rebuild(from:)` against a fresh index. Indexing, syncing and
/// matching run on several cores for large catalogs; over a catalog far past the parallel threshold they must
/// return exactly what a one-song-at-a-time pass returns.
final class MusicSearchIndexSyncTests: XCTestCase {
    private func makeSong(
        title: String,
        folder: String? = nil,
        aliases: [String] = [],
        collaborators: [String] = [],
        appNote: String? = nil,
        sidecarNotes: String? = nil,
        warnings: [String] = [],
        workflow: ProjectWorkflowStatus? = nil
    ) -> Song {
        Song(
            folderPath: URL(fileURLWithPath: "/sync-only/\(folder ?? title)"),
            originalFolderName: folder ?? title,
            displayTitle: title,
            scanWarnings: warnings,
            sidecarNotes: sidecarNotes,
            aliases: aliases,
            appNote: appNote,
            collaboratorNames: collaborators,
            workflowStatus: workflow
        )
    }

    func testSyncReflectsTitleAliasFolderAndMetadataEdits() {
        // Folder intentionally distinct from the title so title invalidation
        // is observable (folder text would otherwise still match "neon").
        let base = makeSong(
            title: "Neon Hook",
            folder: "Studio Alpha",
            aliases: ["Working Demo"],
            collaborators: ["Maria Klein"],
            appNote: "Final vocal",
            sidecarNotes: "Chorus idea",
            warnings: ["Missing preview"],
            workflow: .song
        )
        var index = MusicSearchIndex()
        index.sync(from: [base])
        XCTAssertEqual(index.search("neon").count, 1)

        // Title edit invalidates.
        var renamed = base
        renamed.virtualTitle = "Ocean Drive Two"
        index.sync(from: [renamed])
        XCTAssertTrue(index.search("neon").isEmpty)
        XCTAssertEqual(index.search("ocean drive two").count, 1)

        // Alias edit invalidates.
        var aliasEdit = renamed
        aliasEdit.aliases = ["Unique Alias ZZ"]
        index.sync(from: [aliasEdit])
        XCTAssertEqual(index.search("unique alias").count, 1)
        XCTAssertTrue(index.search("working demo").isEmpty)

        // Folder edit invalidates.
        var folderEdit = aliasEdit
        folderEdit = Song(
            folderPath: aliasEdit.folderPath,
            originalFolderName: "Unique Folder ZZ",
            displayTitle: aliasEdit.displayTitle,
            scanWarnings: aliasEdit.scanWarnings,
            sidecarNotes: aliasEdit.sidecarNotes,
            mainPreviewCandidateID: aliasEdit.mainPreviewCandidateID,
            latestCPR: aliasEdit.latestCPR,
            virtualTitle: aliasEdit.virtualTitle,
            aliases: aliasEdit.aliases,
            appNote: aliasEdit.appNote,
            collaboratorNames: aliasEdit.collaboratorNames,
            workflowStatus: aliasEdit.workflowStatus
        )
        index.sync(from: [folderEdit])
        XCTAssertEqual(index.search("unique folder").count, 1)

        // Metadata (app note / workflow) edits invalidate.
        var noteEdit = folderEdit
        noteEdit.appNote = "Completely Different Note ZZ"
        noteEdit.workflowStatus = .done
        index.sync(from: [noteEdit])
        XCTAssertEqual(index.search("completely different").count, 1)
        XCTAssertEqual(index.search("done").count, 1)
    }

    func testSyncEmptyClearsBoundedMemory() {
        var index = MusicSearchIndex()
        index.sync(from: [makeSong(title: "Neon Hook")])
        XCTAssertFalse(index.songs.isEmpty)
        index.sync(from: [])
        XCTAssertTrue(index.songs.isEmpty)
        XCTAssertTrue(index.search("neon").isEmpty)
    }

    // MARK: - Large catalogs (parallel paths)

    private func makeCatalog(count: Int) -> [Song] {
        let adjectives = ["Amber", "Neon", "Velvet", "Hollow", "Golden", "Silent", "Electric", "Paper"]
        let nouns = ["Moth", "Hook", "Tide", "Signal", "Harbor", "Engine", "Garden", "Mirror"]
        return (0..<count).map { index in
            let title = "\(adjectives[index % 8]) \(nouns[(index / 8) % 8]) \(index)"
            return Song(
                folderPath: URL(fileURLWithPath: "/parallel-search/\(title)", isDirectory: true),
                originalFolderName: title, displayTitle: title,
                aliases: index % 11 == 0 ? ["Demo \(index)"] : [],
                appNote: index % 13 == 0 ? "note about \(nouns[index % 8])" : nil,
                collaboratorNames: index % 9 == 0 ? ["Maria Klein"] : [],
                workflowStatus: index % 5 == 0 ? .song : nil
            )
        }
    }

    /// The straightforward one-song-at-a-time search, written against the matcher directly.
    private func serialSearch(_ songs: [Song], _ query: String) -> [MusicSearchResult] {
        let tokens = MusicSearchMatcher.tokens(from: query)
        let scored = songs.compactMap { song -> (MusicSearchResult, MusicSearchMatchTier)? in
            let details = MusicSearchMatcher.matchDetails(song: song, queryTokens: tokens)
            let score = details.reduce(0) { $0 + $1.score }
            guard score > 0 else { return nil }
            return (MusicSearchResult(song: song, score: score, details: details), details.map(\.kind.tier).max() ?? .primary)
        }
        guard let best = scored.map(\.1).min() else { return [] }
        return scored.filter { $0.1 == best }.map(\.0).sorted { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.song.effectiveDisplayTitle.localizedCaseInsensitiveCompare(rhs.song.effectiveDisplayTitle) == .orderedAscending
        }
    }

    func testLargeCatalogSearchMatchesTheSerialPass() {
        let songs = makeCatalog(count: 1_500)
        let index = MusicSearchIndex(songs: songs)
        for query in ["neon", "amber hook", "maria", "demo 11", "nion hok", "song", "zzzz absent", "velvet signal 100"] {
            let parallel = index.searchResults(query)
            let reference = serialSearch(songs, query)
            XCTAssertEqual(parallel.map(\.song.id), reference.map(\.song.id), query)
            XCTAssertEqual(parallel.map(\.score), reference.map(\.score), query)
            XCTAssertEqual(parallel.map(\.matchSummary), reference.map(\.matchSummary), query)
        }
    }

    func testLargeCatalogSyncMatchesAFreshIndexAfterEdits() {
        var songs = makeCatalog(count: 1_500)
        var synced = MusicSearchIndex(songs: songs)
        songs[10].aliases = ["renamed alias"]
        songs[700].displayTitle = "Completely New Title"
        songs[1_200].scanWarnings = ["cannot read stems"]
        songs.remove(at: 5)
        songs.append(makeCatalog(count: 1_501).last!)
        synced.sync(from: songs)
        let fresh = MusicSearchIndex(songs: songs)
        for query in ["renamed", "completely", "stems", "neon", "1500"] {
            XCTAssertEqual(synced.searchResults(query).map(\.song.id), fresh.searchResults(query).map(\.song.id), query)
            XCTAssertEqual(synced.searchResults(query).map(\.score), fresh.searchResults(query).map(\.score), query)
        }
        XCTAssertEqual(synced.songs, songs)
    }
}
