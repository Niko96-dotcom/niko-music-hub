import Foundation

public struct SongWarningSummary: Sendable, Equatable, Codable {
    public let displayTitle: String
    public let warnings: [String]

    public init(displayTitle: String, warnings: [String]) {
        self.displayTitle = displayTitle
        self.warnings = warnings
    }
}

public struct ArchiveScanDiagnostics: Sendable, Equatable, Codable {
    /// Max song titles listed in `summaryLine` before an "and N more" suffix.
    public static let summaryLineMaxSongWarningTitles = 5

    public let scannedAt: Date
    public let rootPaths: [String]
    public let songCount: Int
    public let songsWithWarningsCount: Int
    public let totalSongWarningCount: Int
    public let globalWarnings: [String]
    public let songWarningSummaries: [SongWarningSummary]
    public let skippedEntries: [SkippedScanEntry]

    public init(
        scannedAt: Date,
        rootPaths: [String],
        songCount: Int,
        songsWithWarningsCount: Int,
        totalSongWarningCount: Int,
        globalWarnings: [String],
        songWarningSummaries: [SongWarningSummary],
        skippedEntries: [SkippedScanEntry]
    ) {
        self.scannedAt = scannedAt
        self.rootPaths = rootPaths
        self.songCount = songCount
        self.songsWithWarningsCount = songsWithWarningsCount
        self.totalSongWarningCount = totalSongWarningCount
        self.globalWarnings = globalWarnings
        self.songWarningSummaries = songWarningSummaries
        self.skippedEntries = skippedEntries
    }

    /// Short status line for the archive footer after a scan.
    public var compactSummaryLine: String {
        let warningPart: String
        if totalSongWarningCount > 0 {
            warningPart = "\(songsWithWarningsCount) with warnings"
        } else {
            warningPart = "no warnings"
        }
        if skippedEntries.isEmpty {
            return "\(songCountPart) · \(warningPart)"
        }
        return "\(songCountPart) · \(warningPart) · \(skippedEntries.count) skipped"
    }

    public var summaryLine: String {
        let warningPart = songWarningSummaryClause
        let skippedPart = skippedEntries.isEmpty
            ? "nothing skipped at roots"
            : "\(skippedEntries.count) skipped at roots"
        return "Scanned \(songCountPart) · \(warningPart) · \(skippedPart)"
    }

    private var songCountPart: String {
        CountCopy.count(songCount, "song")
    }

    private var songWarningSummaryClause: String {
        guard totalSongWarningCount > 0 else { return "no warnings" }
        var clause = "\(CountCopy.count(songsWithWarningsCount, "song")) with \(CountCopy.count(totalSongWarningCount, "warning"))"
        let titles = songWarningSummaries.map(\.displayTitle).sorted()
        if let titleList = Self.formattedSongWarningTitles(titles) {
            clause += " — \(titleList)"
        }
        return clause
    }

    static func formattedSongWarningTitles(_ sortedTitles: [String]) -> String? {
        guard !sortedTitles.isEmpty else { return nil }
        let cap = summaryLineMaxSongWarningTitles
        if sortedTitles.count <= cap {
            return sortedTitles.joined(separator: ", ")
        }
        let shown = sortedTitles.prefix(cap).joined(separator: ", ")
        let remainder = sortedTitles.count - cap
        return "\(shown) and \(remainder) more"
    }
}
