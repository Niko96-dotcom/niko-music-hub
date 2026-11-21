import Combine
import Foundation
import NikoMusicCore

/// One kanban column on the archive board.
///
/// SwiftUI compares a column's value with the previous one at several levels of the board for every
/// update (the column view, its drop host's render key, the song list). On a 10,000-song board that is
/// a deep comparison of thousands of songs each time, so `==` runs on several threads and
/// `ArchiveBoardProjectionCache` hands back the previous column when nothing in it changed, which makes
/// the later comparisons same-storage identity checks.
struct ArchiveBoardColumn: Equatable, Identifiable {
    /// `nil` status is the leading "No Status" triage column.
    let status: ProjectWorkflowStatus?
    var songs: [Song]

    var id: String { status?.rawValue ?? "no_status" }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.status == rhs.status && lhs.songs.equalsConcurrently(rhs.songs)
    }

    var title: String { status?.displayTitle ?? "No Status" }

    /// VoiceOver label and AX handle: "Done column, 1 song".
    var accessibilityLabel: String { "\(title) column, \(CountCopy.count(songs.count, "song"))" }
}

/// Pure board projection: the browse list split into workflow columns,
/// preserving search relevance, or in each lane's board order.
///
/// Board order: a song sorts by its sort key, ascending. A song the owner
/// placed (`Song.boardPosition`) keeps that key; any other song's key comes
/// from its most recent CPR activity, the newest first. So a lane reads by
/// recent work until songs are placed, and a placed song keeps its place
/// among the others; a placing only ever writes the moved song
/// (`position(insertingAt:in:)`).
enum ArchiveBoardProjection {
    static func columns(from songs: [Song], preservingOrder: Bool = false) -> [ArchiveBoardColumn] {
        let statuses: [ProjectWorkflowStatus?] = [nil] + ProjectWorkflowStatus.allCases
        return statuses.map { status in
            let matching = songs.filter { $0.workflowStatus == status }
            if preservingOrder {
                return ArchiveBoardColumn(status: status, songs: matching)
            }
            // CPR selection walks version/ignore lists. Derive the key once per member
            // instead of repeating that walk in every comparison, and sort (index, key)
            // pairs: moving `(Song, Double)` tuples copied and retained every song's arrays.
            let keyed = matching.enumerated().map { (index: $0.offset, key: sortKey(for: $0.element)) }
            let members = keyed
                .sorted { lhs, rhs in
                    if lhs.key != rhs.key { return lhs.key < rhs.key }
                    return matching[lhs.index].effectiveDisplayTitle.localizedCaseInsensitiveCompare(matching[rhs.index].effectiveDisplayTitle) == .orderedAscending
                }
                .map { matching[$0.index] }
            return ArchiveBoardColumn(status: status, songs: members)
        }
    }

    /// The lanes that collapse when the owner collapses empty board columns:
    /// those with no song the board can show. A hidden song counts only while
    /// hidden songs show. A search or filter collapses nothing, so lanes keep
    /// their width while the owner types.
    static func emptyColumnIDs(in songs: [Song], includeHidden: Bool) -> Set<String> {
        let used = Set(songs.lazy.filter { includeHidden || !$0.isIgnored }.map(\.workflowStatus))
        let statuses: [ProjectWorkflowStatus?] = [nil] + ProjectWorkflowStatus.allCases
        return Set(statuses.filter { !used.contains($0) }.map { ArchiveBoardColumn(status: $0, songs: []).id })
    }

    /// A placed song's position, or its newest CPR activity in seconds, negated
    /// so the newest sorts first. A song without a CPR sorts last.
    static func sortKey(for song: Song) -> Double {
        if let position = song.boardPosition { return position }
        let date = ArchiveShelfRanker.latestCPRActivity(for: song) ?? .distantPast
        return -date.timeIntervalSinceReferenceDate
    }

    /// The position that places a song at `index` among `lane` (the lane in
    /// board order, without the placed song): between its new neighbours'
    /// keys, one second past the end one at either end.
    static func position(insertingAt index: Int, in lane: [Song]) -> Double {
        let index = min(max(index, 0), lane.count)
        let above = index > 0 ? sortKey(for: lane[index - 1]) : nil
        let below = index < lane.count ? sortKey(for: lane[index]) : nil
        switch (above, below) {
        case let (above?, below?): return (above + below) / 2
        case let (above?, nil): return above + 1
        case let (nil, below?): return below - 1
        case (nil, nil): return -Date().timeIntervalSinceReferenceDate
        }
    }
}

/// View-owned cache for the board's expensive status-column projection.
///
/// `ArchiveLibraryStore` publishes selection changes alongside browse
/// changes. The board listens to `filteredSongs` specifically, so selecting a
/// card never filters or sorts the full catalog again.
@MainActor
final class ArchiveBoardProjectionCache: ObservableObject {
    @Published private(set) var columns: [ArchiveBoardColumn]

    private var cachedPreservingOrder: Bool
    private var cachedSongs: [Song]
    private(set) var projectionGeneration: UInt64 = 0

    init(songs: [Song], preservingOrder: Bool = false) {
        cachedPreservingOrder = preservingOrder
        cachedSongs = songs
        columns = ArchiveBoardProjection.columns(from: songs, preservingOrder: preservingOrder)
        projectionGeneration = 1
    }

    /// Rebuild only when the browse projection actually changed. The cached
    /// input is an array value, so its copy-on-write storage is shared with
    /// the view model until one side changes it.
    @discardableResult
    func refresh(with songs: [Song], preservingOrder: Bool = false) -> Bool {
        guard !songs.equalsConcurrently(cachedSongs) || preservingOrder != cachedPreservingOrder else { return false }

        cachedPreservingOrder = preservingOrder
        cachedSongs = songs
        // A column that did not change keeps its previous value (and array storage): every later
        // comparison of it by SwiftUI is then a same-storage check instead of a walk over its songs.
        let previous = Dictionary(columns.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        columns = ArchiveBoardProjection.columns(from: songs, preservingOrder: preservingOrder).map { next in
            if let old = previous[next.id], old == next { return old }
            return next
        }
        projectionGeneration &+= 1
        return true
    }
}
