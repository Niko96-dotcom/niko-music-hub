import Foundation

public struct MusicSearchIndex: Sendable {
    public private(set) var songs: [Song]
    private var entries: [IndexedEntry]

    private struct IndexedEntry: Sendable {
        let song: Song
        let fields: MusicSearchMatcher.IndexedFields
    }

    public init(songs: [Song] = []) {
        self.songs = songs
        self.entries = Self.indexedEntries(for: songs)
    }

    public mutating func rebuild(from songs: [Song]) {
        self.songs = songs
        self.entries = Self.indexedEntries(for: songs)
    }

    /// Normalization stays on one thread on purpose: it folds every field with the current locale, and
    /// across threads that contends on Foundation's locale cache (measured: 10,000 songs took 318 ms
    /// serial and 374 ms with 9x the CPU on 8 threads).
    private static func indexedEntries(for songs: [Song]) -> [IndexedEntry] {
        songs.map { IndexedEntry(song: $0, fields: MusicSearchMatcher.precompute(song: $0)) }
    }

    /// Incremental sync to the current shelf/catalog. Reuses normalized rows
    /// per song id when searchable fields are unchanged, so filter/sort/clear
    /// and unrelated catalog churn do not re-normalize every row. Drops removed
    /// ids, so memory stays bounded by the live shelf (no history cap). Always
    /// stores the latest `Song` values so non-search edits are returned fresh
    /// without forcing re-normalization.
    public mutating func sync(from songs: [Song]) {
        if songs.isEmpty {
            self.songs = []
            self.entries = []
            return
        }
        if songs.equalsConcurrently(self.songs) {
            return
        }
        var reusableByID: [String: IndexedEntry] = [:]
        reusableByID.reserveCapacity(entries.count)
        for entry in entries where reusableByID[entry.song.id] == nil {
            reusableByID[entry.song.id] = entry
        }
        // Deciding whether a cached row can be reused compares whole songs and is independent per song,
        // so it runs on several cores for a large catalog. Re-normalizing the songs that cannot reuse
        // a row stays serial (see `indexedEntries`).
        let reusable = reusableByID
        let reused = ParallelMap.map(songs) { song -> IndexedEntry? in
            guard let cached = reusable[song.id] else { return nil }
            if cached.song == song {
                return cached
            } else if Self.searchableFieldsEqual(cached.song, song) {
                return IndexedEntry(song: song, fields: cached.fields)
            }
            return nil
        }
        var nextEntries: [IndexedEntry] = []
        nextEntries.reserveCapacity(songs.count)
        for (song, entry) in zip(songs, reused) {
            nextEntries.append(entry ?? IndexedEntry(song: song, fields: MusicSearchMatcher.precompute(song: song)))
        }
        self.songs = songs
        self.entries = nextEntries
    }

    /// True when every field read by `MusicSearchMatcher.precompute` matches.
    /// Keep in sync with `precompute(song:)`: title/folder/aliases/
    /// collaborators/workflow/project+preview filenames/warnings/notes.
    private static func searchableFieldsEqual(_ lhs: Song, _ rhs: Song) -> Bool {
        guard lhs.effectiveDisplayTitle == rhs.effectiveDisplayTitle,
              lhs.originalFolderName == rhs.originalFolderName,
              lhs.aliases == rhs.aliases,
              lhs.collaboratorNames == rhs.collaboratorNames,
              lhs.workflowStatus == rhs.workflowStatus,
              lhs.scanWarnings == rhs.scanWarnings,
              lhs.appNote == rhs.appNote,
              lhs.sidecarNotes == rhs.sidecarNotes,
              lhs.projectVersions.map(\.fileName) == rhs.projectVersions.map(\.fileName),
              lhs.projectVersions.map(\.applicationName) == rhs.projectVersions.map(\.applicationName),
              lhs.previewCandidates.map(\.fileName) == rhs.previewCandidates.map(\.fileName)
        else { return false }
        return true
    }

    public func search(_ query: String) -> [Song] {
        searchResults(query).map(\.song)
    }

    /// `include` drops songs before tier pruning, so a caller-side filter
    /// (e.g. browse filters) cannot remove the only best-tier match and
    /// leave valid lower-tier matches suppressed.
    public func searchResults(
        _ query: String,
        where include: @Sendable (Song) -> Bool = { _ in true }
    ) -> [MusicSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokens = MusicSearchMatcher.tokens(from: trimmed)
        guard !tokens.isEmpty else { return [] }

        // A fuzzy hit is the weakest tier, so it only counts when no song matches every token exactly. The exact
        // checks alone are several times cheaper and give the same details; the fuzzy pass runs when they find nothing.
        let query = tokens.map(MusicSearchMatcher.QueryToken.init)
        let exact = scoredResults(query, exactOnly: true, where: include)
        let scored = exact.isEmpty ? scoredResults(query, exactOnly: false, where: include) : exact
        // Return only the best tier that has at least one result.
        guard let bestTier = scored.map({ $0.tier }).min() else { return [] }
        return scored
            .filter { $0.tier == bestTier }
            .map({ $0.result })
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.song.effectiveDisplayTitle.localizedCaseInsensitiveCompare(rhs.song.effectiveDisplayTitle) == .orderedAscending
            }
    }

    /// Every song is scored independently, so a large catalog is matched on several cores. The hits keep the index order.
    private func scoredResults(
        _ query: [MusicSearchMatcher.QueryToken],
        exactOnly: Bool,
        where include: @Sendable (Song) -> Bool
    ) -> [(result: MusicSearchResult, tier: MusicSearchMatchTier)] {
        let chunks = stride(from: 0, to: entries.count, by: Self.matchChunkSize).map { $0..<min($0 + Self.matchChunkSize, entries.count) }
        return ParallelMap.map(chunks, minimumParallelCount: 2) { chunk in
            var hits: [(result: MusicSearchResult, tier: MusicSearchMatchTier)] = []
            for index in chunk {
                guard include(entries[index].song) else { continue }
                let details = MusicSearchMatcher.matchDetails(precomputed: entries[index].fields, query: query, exactOnly: exactOnly)
                let score = details.reduce(0) { $0 + $1.score }
                guard score > 0 else { continue }
                // A result's tier is the weakest tier across its per-token details.
                let tier = details.map(\.kind.tier).max() ?? .primary
                hits.append((MusicSearchResult(song: entries[index].song, score: score, details: details), tier))
            }
            return hits
        }.flatMap { $0 }
    }

    /// Songs matched per task: large enough that handing out the tasks costs nothing, small enough to balance them.
    private static let matchChunkSize = 64
}
