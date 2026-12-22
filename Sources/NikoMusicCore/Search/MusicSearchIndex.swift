import Foundation

public struct MusicSearchIndex: Sendable {
    public private(set) var songs: [Song]
    private var entries: [IndexedEntry]
    /// The locale whose title order the ranks hold. Internal so a test can age them.
    var titleRankLocale = Locale.current

    private struct IndexedEntry: Sendable {
        let song: Song
        let fields: MusicSearchMatcher.IndexedFields
        /// The song's place in title order (`rankTitles`), nil for a title that is compared as text. A row that keeps
        /// its title keeps its place.
        var titleRank: Int?

        static let unranked = -1

        init(song: Song, fields: MusicSearchMatcher.IndexedFields, titleRank: Int?) {
            self.song = song
            self.fields = fields
            self.titleRank = titleRank
        }

        init(song: Song) {
            // Only printable ASCII titles are ranked: `localizedCaseInsensitiveCompare` is not transitive for some
            // others ("AŁ", "Ån", control characters), so one order of all titles could disagree with a direct comparison.
            let isRankable = song.effectiveDisplayTitle.utf8.allSatisfy { (0x20...0x7E).contains($0) }
            self.init(song: song, fields: MusicSearchMatcher.precompute(song: song), titleRank: isRankable ? Self.unranked : nil)
        }
    }

    public init(songs: [Song] = []) {
        self.songs = []
        self.entries = []
        rebuild(from: songs)
    }

    public mutating func rebuild(from songs: [Song]) {
        self.songs = songs
        entries = ParallelMap.map(songs, maximumThreads: Self.indexingThreads) { IndexedEntry(song: $0) }
        rankTitles()
    }

    /// Songs are independent and folding ASCII text takes no lock, so a large catalog is indexed on several cores.
    /// Other text still folds under Foundation's locale lock: past four threads it only burns more CPU.
    private static let indexingThreads = 4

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
        var heldPositions: [String: Int] = [:]
        heldPositions.reserveCapacity(entries.count)
        for (position, entry) in entries.enumerated() where heldPositions[entry.song.id] == nil {
            heldPositions[entry.song.id] = position
        }
        let (held, positions) = (entries, heldPositions)
        entries = ParallelMap.map(songs, maximumThreads: Self.indexingThreads) { song in
            guard let position = positions[song.id] else { return IndexedEntry(song: song) }
            if held[position].song == song { return held[position] }
            guard Self.searchableFieldsEqual(held[position].song, song) else { return IndexedEntry(song: song) }
            return IndexedEntry(song: song, fields: held[position].fields, titleRank: held[position].titleRank)
        }
        self.songs = songs
        if entries.contains(where: { $0.titleRank == IndexedEntry.unranked }) { rankTitles() }
    }

    /// Numbers the rankable entries in title order, as `localizedCaseInsensitiveCompare` sorts them in the current
    /// locale; equal titles share a number. A query then sorts thousands of hits by number instead of by title.
    private mutating func rankTitles() {
        titleRankLocale = .current
        guard Self.ordersASCIITitles(titleRankLocale) else {
            for index in entries.indices { entries[index].titleRank = nil }
            return
        }
        var order = entries.indices.filter { entries[$0].titleRank != nil }
        let titles = entries.map(\.song.effectiveDisplayTitle)
        let normalized = entries.map(\.fields.title)
        // The catalog arrives in title order, or nearly; a shelf by date does not. Sorting such a shelf by the
        // normalized title first is cheap and leaves the localized sort little to move.
        if zip(order, order.dropFirst()).count(where: { normalized[$0] > normalized[$1] }) > order.count / 8 {
            order.sort { normalized[$0] < normalized[$1] }
        }
        order.sort { titles[$0].localizedCaseInsensitiveCompare(titles[$1]) == .orderedAscending }
        var rank = 0
        for (position, index) in order.enumerated() {
            if position > 0, titles[order[position - 1]].localizedCaseInsensitiveCompare(titles[index]) != .orderedSame { rank += 1 }
            entries[index].titleRank = rank
        }
    }

    /// Languages where `localizedCaseInsensitiveCompare` is checked to give all printable ASCII titles one order. Some
    /// others sort letter pairs ("ng" in Welsh, "sh" in Albanian) in a way that is not transitive.
    static func ordersASCIITitles(_ locale: Locale) -> Bool {
        let sortOrder = locale.collatorIdentifier.map(Locale.init(identifier:)) ?? locale
        return ["de", "en"].contains(sortOrder.language.languageCode?.identifier)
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
        let exact = hits(query, exactOnly: true, where: include)
        let hits = exact.isEmpty ? hits(query, exactOnly: false, where: include) : exact
        // Return only the best tier that has at least one result.
        guard let bestTier = hits.map(\.tier).min() else { return [] }
        let ranksHold = titleRankLocale == .current && Self.ordersASCIITitles(titleRankLocale)
        return hits
            .filter { $0.tier == bestTier }
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                if ranksHold, let left = entries[lhs.index].titleRank, let right = entries[rhs.index].titleRank { return left < right }
                return entries[lhs.index].song.effectiveDisplayTitle
                    .localizedCaseInsensitiveCompare(entries[rhs.index].song.effectiveDisplayTitle) == .orderedAscending
            }
            .map { MusicSearchResult(song: entries[$0.index].song, score: $0.score, details: $0.details) }
    }

    /// A song that matches the query.
    private struct Hit: Sendable {
        let index: Int
        let score: Int
        let details: [MusicSearchMatchDetail]
        /// The weakest tier across the per-token details.
        let tier: MusicSearchMatchTier
    }

    /// Every song is scored independently, so a large catalog is matched on several cores. The hits keep the index order.
    private func hits(
        _ query: [MusicSearchMatcher.QueryToken],
        exactOnly: Bool,
        where include: @Sendable (Song) -> Bool
    ) -> [Hit] {
        let chunks = stride(from: 0, to: entries.count, by: Self.matchChunkSize).map { $0..<min($0 + Self.matchChunkSize, entries.count) }
        return ParallelMap.map(chunks, minimumParallelCount: 2) { chunk in
            chunk.compactMap { index -> Hit? in
                guard include(entries[index].song) else { return nil }
                let details = MusicSearchMatcher.matchDetails(precomputed: entries[index].fields, query: query, exactOnly: exactOnly)
                let score = details.reduce(0) { $0 + $1.score }
                guard score > 0 else { return nil }
                return Hit(index: index, score: score, details: details, tier: details.map(\.kind.tier).max() ?? .primary)
            }
        }.flatMap { $0 }
    }

    /// Songs matched per task: large enough that handing out the tasks costs nothing, small enough to balance them.
    private static let matchChunkSize = 64
}
