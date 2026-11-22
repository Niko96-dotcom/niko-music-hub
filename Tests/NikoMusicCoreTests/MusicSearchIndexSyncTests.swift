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

    func testSyncMatchesRebuildParity() {
        let songs = [
            makeSong(title: "Neon Hook", aliases: ["Demo"], collaborators: ["Maria Klein"]),
            makeSong(title: "Ocean Drive"),
            makeSong(title: "GLÜHWURM"),
        ]
        var viaSync = MusicSearchIndex()
        viaSync.sync(from: songs)
        let viaInit = MusicSearchIndex(songs: songs)
        var viaRebuild = MusicSearchIndex()
        viaRebuild.rebuild(from: songs)
        for query in ["neon", "neon hook", "ocean", "gluhwurm", "maria", "zzzz absent"] {
            for index in [viaSync, viaInit, viaRebuild] {
                let results = index.searchResults(query)
                let expected = viaInit.searchResults(query)
                XCTAssertEqual(results.map(\.song.id), expected.map(\.song.id), query)
                XCTAssertEqual(results.map(\.score), expected.map(\.score), query)
                XCTAssertEqual(results.map(\.matchSummary), expected.map(\.matchSummary), query)
            }
        }
        XCTAssertEqual(viaSync.songs, songs)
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

    func testSyncReturnsFreshSongForNonSearchMetadataWithoutChangingRanking() {
        var song = makeSong(title: "Neon Hook", collaborators: ["Maria Klein"])
        song.collaboratorIDs = ["id-1"]
        var index = MusicSearchIndex()
        index.sync(from: [song])
        let before = index.searchResults("neon")
        XCTAssertEqual(before.count, 1)

        // Non-searchable changes: collaborator IDs (names unchanged),
        // selection modes, and version timestamps must not change ranking
        // but the returned Song values must be fresh.
        var updated = song
        updated.collaboratorIDs = ["id-2"]
        updated.previewSelectionMode = .manual
        updated.ignoredPreviewCandidateIDs = ["ignored"]
        updated.cprSelectionMode = .manual
        var versioned = ProjectVersion(
            filePath: URL(fileURLWithPath: "/sync-only/Neon Hook/take.cpr"),
            fileName: "take.cpr",
            modifiedAt: .distantPast
        )
        updated.projectVersions = [versioned]
        index.sync(from: [updated])
        // Bump only the timestamp (filename searchable text unchanged).
        versioned = ProjectVersion(
            filePath: URL(fileURLWithPath: "/sync-only/Neon Hook/take.cpr"),
            fileName: "take.cpr",
            modifiedAt: Date(timeIntervalSince1970: 9_999_999)
        )
        var restamped = updated
        restamped.projectVersions = [versioned]
        index.sync(from: [restamped])

        let after = index.searchResults("neon")
        XCTAssertEqual(after.map(\.song.id), before.map(\.song.id))
        XCTAssertEqual(after.map(\.score), before.map(\.score))
        XCTAssertEqual(after.map(\.matchSummary), before.map(\.matchSummary))
        XCTAssertEqual(after.first?.song.collaboratorIDs, ["id-2"])
        XCTAssertEqual(after.first?.song.previewSelectionMode, .manual)
        XCTAssertEqual(after.first?.song.projectVersions.first?.modifiedAt, versioned.modifiedAt)
    }

    func testSyncDropsRemovedSongsAndHandlesReordering() {
        let neon = makeSong(title: "Neon Hook")
        let ocean = makeSong(title: "Ocean Drive")
        let silver = makeSong(title: "Silver Lining")
        var index = MusicSearchIndex()
        index.sync(from: [neon, ocean, silver])
        XCTAssertEqual(index.search("neon").count, 1)

        // Removal drops the id: bounded to the live shelf.
        index.sync(from: [ocean, silver])
        XCTAssertTrue(index.search("neon").isEmpty)
        XCTAssertEqual(index.songs.map(\.id), [ocean.id, silver.id])
        XCTAssertEqual(index.search("ocean").first?.displayTitle, "Ocean Drive")

        // Reordering keeps fresh values and identical relevance results.
        index.sync(from: [silver, ocean])
        XCTAssertEqual(index.songs.map(\.id), [silver.id, ocean.id])
        XCTAssertEqual(index.search("ocean").first?.displayTitle, "Ocean Drive")
        XCTAssertEqual(index.search("silver").first?.displayTitle, "Silver Lining")
    }

    func testSyncEmptyClearsBoundedMemory() {
        var index = MusicSearchIndex()
        index.sync(from: [makeSong(title: "Neon Hook")])
        XCTAssertFalse(index.songs.isEmpty)
        index.sync(from: [])
        XCTAssertTrue(index.songs.isEmpty)
        XCTAssertTrue(index.search("neon").isEmpty)
    }

    // MARK: - Rebuild

    func testRepeatedQueriesUseMetadataFromTheLatestRebuild() {
        var song = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Seed"),
                        originalFolderName: "Seed", displayTitle: "Seed", virtualTitle: "Glühwurm")
        var index = MusicSearchIndex(songs: [song])
        XCTAssertEqual(index.search("gluhwurm").map(\.id), [song.id])
        song.virtualTitle = "Ocean"
        index.rebuild(from: [song])
        XCTAssertTrue(index.search("gluhwurm").isEmpty)
        XCTAssertEqual(index.search("ocean").map(\.id), [song.id])
    }
    func testUnrebuiltIndexIsStableAndRebuildInvalidatesNormalizedCache() {
        // Guards a future normalized-field cache: without rebuild nothing changes;
        // with rebuild the new metadata is visible and the old digest is gone.
        // Covers title, alias, collaborator, note and folder paths in one probe.
        var song = Song(folderPath: URL(fileURLWithPath: "/fixture-only/Cache"),
                        originalFolderName: "Cache Folder", displayTitle: "Cache Title",
                        sidecarNotes: "cache notes", aliases: ["Cache Alias"],
                        appNote: "cache approval", collaboratorNames: ["Cache Maria"])
        let index = MusicSearchIndex(songs: [song])
        func signature(_ results: [MusicSearchResult]) -> String {
            results.map { "\($0.song.id)|\($0.score)|\($0.matchSummary)" }.joined(separator: "\n")
        }
        let before = signature(index.searchResults("cache"))
        XCTAssertFalse(before.isEmpty)
        XCTAssertEqual(signature(index.searchResults("cache")), before)
        // Mutating the caller's copy alone must not leak into the index.
        song.virtualTitle = "ZZ Top Unique Invalidation Title"
        song.aliases = ["Unrelated"]
        song.collaboratorNames = ["Unrelated"]
        song.sidecarNotes = "unrelated"
        song.appNote = "unrelated"
        XCTAssertEqual(signature(index.searchResults("cache")), before)
        XCTAssertTrue(index.searchResults("top").isEmpty)
        var rebuilt = index
        rebuilt.rebuild(from: [song])
        // The folder is unchanged: originalFolderName "Cache Folder" still
        // contains "cache", so the rebuilt index must still match via folder
        // (not empty), but with a new score/explanation because the title,
        // alias, collaborator and notes no longer contain "cache".
        let rebuiltCache = rebuilt.searchResults("cache")
        XCTAssertFalse(rebuiltCache.isEmpty)
        XCTAssertEqual(rebuiltCache.map(\.song.id), [song.id])
        XCTAssertTrue(rebuiltCache.first?.matchSummary.contains("folder") == true)
        XCTAssertNotEqual(signature(rebuiltCache), before)
        // Removed metadata/collaborator must no longer match on their own terms.
        XCTAssertTrue(rebuilt.searchResults("maria").isEmpty)
        XCTAssertTrue(rebuilt.searchResults("alias").isEmpty)
        XCTAssertTrue(rebuilt.searchResults("approval").isEmpty)
        XCTAssertEqual(rebuilt.search("top").map(\.id), [song.id])
        XCTAssertNotEqual(signature(rebuilt.searchResults("top")), before)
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
