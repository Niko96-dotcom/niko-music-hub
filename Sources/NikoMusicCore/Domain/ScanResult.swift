import Foundation

public struct ScanResult: Sendable, Equatable {
    public var songs: [Song]
    public var globalWarnings: [String]
    public var skippedEntries: [SkippedScanEntry]
    /// Song IDs (standardized song-folder paths, the same spelling as `Song.id`) of folders
    /// the scan left out because the folder itself failed (ENG-13). The incremental merge drops
    /// these songs instead of checking the folder again.
    public var unusableSongFolderIDs: Set<String>

    public init(
        songs: [Song] = [],
        globalWarnings: [String] = [],
        skippedEntries: [SkippedScanEntry] = [],
        unusableSongFolderIDs: Set<String> = []
    ) {
        self.songs = songs
        self.globalWarnings = globalWarnings
        self.skippedEntries = skippedEntries
        self.unusableSongFolderIDs = unusableSongFolderIDs
    }
}

public enum SkippedScanEntryKind: String, Sendable, Codable, Equatable {
    case nonFolderAtRoot
    case invalidRoot
    case unreadableChild
}

public struct SkippedScanEntry: Sendable, Equatable, Codable {
    /// Shared scanner copy for root-level files; skipped search ignores reason-only hits on this text.
    public static let standardNonFolderAtRootReason =
        "Not a folder — only immediate child folders are scanned as songs"

    public let kind: SkippedScanEntryKind
    public let label: String
    public let reason: String

    public init(kind: SkippedScanEntryKind, label: String, reason: String) {
        self.kind = kind
        self.label = label
        self.reason = reason
    }
}
