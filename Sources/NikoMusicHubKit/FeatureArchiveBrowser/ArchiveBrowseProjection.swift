import Foundation
import NikoMusicCore

/// Inputs for deriving browse list state (search, shelf, filters, sort).
struct ArchiveBrowseState: Equatable, Sendable {
    var songs: [Song]
    var showHiddenSongs: Bool
    var selectedShelf: ArchiveSmartShelf
    var selectedCollaboratorID: String?
    var searchQuery: String
    var browseFilter: ArchiveBrowseFilter
    var sortMode: ArchiveBrowseSortMode
    var skippedScanEntries: [SkippedScanEntry]
}

/// Derived browse list and search metadata.
struct ArchiveBrowseResult: Equatable, Sendable {
    var filteredSongs: [Song]
    var searchMatchSummaries: [String: String]
    var skippedSearchMatches: [SkippedEntrySearchResult]
    var isSearching: Bool = false
}

/// One song replaced in a browse list: its value in the list before and after the
/// edit (nil where the list does not show it).
struct ArchiveBrowseListEdit: Equatable, Sendable {
    let before: Song?
    let after: Song?
    /// The list shows the song at the same index as before.
    let keepsPlace: Bool
}

/// Names one applied browse list, so a reader that holds the list before it can
/// take the one-song edit between them instead of projecting the list again.
struct ArchiveBrowseListVersion: Equatable, Sendable {
    private(set) var number: UInt64 = 0
    /// The only difference from the list before; nil when a full pass made the list.
    private(set) var edit: ArchiveBrowseListEdit?

    func next(_ edit: ArchiveBrowseListEdit?) -> Self {
        Self(number: number &+ 1, edit: edit)
    }

    /// The edit that leads from the list `held` names to this one.
    func edit(since held: Self?) -> ArchiveBrowseListEdit? {
        held?.number == number &- 1 ? edit : nil
    }
}

/// Pure browse projection: shelf → search → filter → sort.
enum ArchiveBrowseProjection {
    static func shelfSongs(from state: ArchiveBrowseState) -> [Song] {
        let base = state.showHiddenSongs ? state.songs : state.songs.filter { !$0.isIgnored }
        return ArchiveShelfRanker.filter(
            base,
            shelf: state.selectedShelf,
            collaboratorID: state.selectedShelf == .byCollaborator ? state.selectedCollaboratorID : nil
        )
    }

    /// The list `project(state)` gives when `state.songs` differs from the catalog behind
    /// `shown` only in the one song of `change`: the song is replaced, moved, added or removed
    /// in `shown`. Nil when only the full pass is sure to give the same list:
    ///
    /// - a search (relevance) and the shelves with their own order or their own clock;
    /// - a song whose new place is shared with an equal one, because the catalog order
    ///   decides between them.
    static func replacing(
        _ change: SongCatalogChange.ChangedSong,
        in shown: [Song],
        state: ArchiveBrowseState
    ) -> (songs: [Song], edit: ArchiveBrowseListEdit)? {
        guard state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              state.selectedShelf == .allSongs || state.selectedShelf == .hasStems else { return nil }
        func listed(_ song: Song) -> Song? {
            var alone = state
            alone.songs = [song]
            return project(alone).filteredSongs.first
        }
        let before = listed(change.before), after = listed(change.after)
        guard before != nil || after != nil else {
            return (shown, ArchiveBrowseListEdit(before: nil, after: nil, keepsPlace: true))
        }
        let order = { ArchiveBrowseSortMode.order($0, $1, mode: state.sortMode) }
        var songs = shown
        var oldIndex: Int?
        if let before {
            guard let index = songs.index(ofSongWithID: before.id) else { return nil }
            if let after, order(before, after) == .orderedSame {
                songs[index] = after
                return (songs, ArchiveBrowseListEdit(before: before, after: after, keepsPlace: true))
            }
            songs.remove(at: index)
            oldIndex = index
        }
        if let after {
            guard let index = songs.insertionIndex(of: after, order: order) else { return nil }
            songs.insert(after, at: index)
            return (songs, ArchiveBrowseListEdit(before: before, after: after, keepsPlace: index == oldIndex))
        }
        return (songs, ArchiveBrowseListEdit(before: before, after: nil, keepsPlace: false))
    }

    static func project(
        _ state: ArchiveBrowseState,
        searchIndex: MusicSearchIndex? = nil
    ) -> ArchiveBrowseResult {
        let trimmed = state.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)

        let searched: [Song]
        let summaries: [String: String]
        let skippedMatches: [SkippedEntrySearchResult]

        if trimmed.isEmpty {
            // Empty queries never touch the search index: derive/filter/sort the live shelf.
            searched = shelfSongs(from: state)
            summaries = [:]
            skippedMatches = []
        } else {
            // Pre-scoped index avoids re-deriving the shelf (?? RHS is lazy).
            let index = searchIndex ?? MusicSearchIndex(songs: shelfSongs(from: state))
            // Filter before tier pruning so filtered-out songs cannot hide lower-tier matches.
            let filter = state.browseFilter
            let results = index.searchResults(state.searchQuery) { song in
                !ArchiveBrowseFilter.apply([song], filter: filter).isEmpty
            }
            searched = results.map(\.song)
            summaries = Dictionary(uniqueKeysWithValues: results.map { ($0.song.id, $0.matchSummary) })
            skippedMatches = SkippedEntrySearchMatcher.search(state.searchQuery, in: state.skippedScanEntries)
        }

        let afterFilter = ArchiveBrowseFilter.apply(searched, filter: state.browseFilter)
        // Active search already returns relevance-ranked results — don't re-sort by CPR/bounce.
        let filtered: [Song]
        if trimmed.isEmpty {
            filtered = ArchiveBrowseSortMode.sort(afterFilter, mode: state.sortMode)
        } else {
            filtered = afterFilter
        }
        return ArchiveBrowseResult(
            filteredSongs: filtered,
            searchMatchSummaries: summaries,
            skippedSearchMatches: skippedMatches,
            isSearching: !trimmed.isEmpty
        )
    }
}

extension Array where Element == Song {
    /// The first song with this id. Reads the ids in place: `first(where:)` copies every song it passes.
    func index(ofSongWithID id: String) -> Int? {
        indices.first { self[$0].id == id }
    }

    func song(withID id: String) -> Song? {
        index(ofSongWithID: id).map { self[$0] }
    }

    /// Where a stable sort by `order` puts `song` in this sorted list, or nil when an equal song is
    /// there: which of the two comes first is then not in the order itself.
    func insertionIndex(of song: Song, order: (Song, Song) -> ComparisonResult) -> Int? {
        var low = startIndex, high = endIndex
        while low < high {
            let middle = low + (high - low) / 2
            switch order(self[middle], song) {
            case .orderedAscending: low = middle + 1
            case .orderedDescending: high = middle
            case .orderedSame: return nil
            }
        }
        return low
    }
}
