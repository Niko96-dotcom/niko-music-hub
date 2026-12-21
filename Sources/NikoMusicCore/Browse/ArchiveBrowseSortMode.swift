import Foundation

public enum ArchiveBrowseSortMode: String, CaseIterable, Sendable, Codable {
    case recentBounce
    case recentCPR
    case titleAZ

    public var title: String {
        switch self {
        case .recentBounce: "Recent bounce"
        case .recentCPR: "Recent project"
        case .titleAZ: "Title A–Z"
        }
    }

    public static func sort(_ songs: [Song], mode: ArchiveBrowseSortMode) -> [Song] {
        switch mode {
        case .recentBounce:
            return rankWithRemainder(
                songs,
                ranked: ArchiveShelfRanker.recentlyBounced(songs)
            )
        case .recentCPR:
            return rankWithRemainder(
                songs,
                ranked: ArchiveShelfRanker.recentCPRActivity(songs)
            )
        case .titleAZ:
            return songs.sorted {
                $0.effectiveDisplayTitle.localizedCaseInsensitiveCompare($1.effectiveDisplayTitle) == .orderedAscending
            }
        }
    }

    /// The order `sort(_:mode:)` gives two songs. `.orderedSame` means their original order decides.
    /// Both must state the same rule: an edit of one song places it with this order, not with a new sort.
    public static func order(_ lhs: Song, _ rhs: Song, mode: ArchiveBrowseSortMode) -> ComparisonResult {
        let dates: (Date?, Date?)
        switch mode {
        case .recentBounce:
            dates = (ArchiveShelfRanker.latestMixdownActivity(for: lhs), ArchiveShelfRanker.latestMixdownActivity(for: rhs))
        case .recentCPR:
            dates = (ArchiveShelfRanker.latestCPRActivity(for: lhs), ArchiveShelfRanker.latestCPRActivity(for: rhs))
        case .titleAZ:
            dates = (nil, nil)
        }
        switch dates {
        case let (left?, right?):
            return left > right ? .orderedAscending : left < right ? .orderedDescending : .orderedSame
        case (_?, nil):
            return .orderedAscending
        case (nil, _?):
            return .orderedDescending
        case (nil, nil):
            return lhs.effectiveDisplayTitle.localizedCaseInsensitiveCompare(rhs.effectiveDisplayTitle)
        }
    }

    private static func rankWithRemainder(_ songs: [Song], ranked: [Song]) -> [Song] {
        let rankedIDs = Set(ranked.map(\.id))
        let remainder = songs
            .filter { !rankedIDs.contains($0.id) }
            .sorted {
                $0.effectiveDisplayTitle.localizedCaseInsensitiveCompare($1.effectiveDisplayTitle) == .orderedAscending
            }
        return ranked + remainder
    }
}
