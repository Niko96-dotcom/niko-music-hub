import Foundation

public protocol SongUserMetadataStoring: Sendable {
    func loadAll() throws -> [String: SongUserMetadata]
    func upsert(_ metadata: SongUserMetadata) throws
    func upsertAll(_ metadata: [SongUserMetadata]) throws
    /// Per-row integrity: stores that decode rows independently report corrupt
    /// rows instead of failing the whole load on one. The default wraps
    /// `loadAll()` and reports no corrupt rows.
    func loadAllWithReport() throws -> SongUserMetadataLoadReport
    /// One-time key migration, separate from ordinary read-only loads.
    /// Implementations must move metadata, status history and repair backups
    /// atomically and refuse collisions. The default migrates nothing.
    func migrateRootLevelSongIdentities(for songs: [Song]) throws
    /// Workflow status transitions for the per-song history UI. The default
    /// records none.
    func loadAllStatusHistory() throws -> [WorkflowStatusChange]
    func statusHistory(forSongID songID: String) throws -> [WorkflowStatusChange]
}

public extension SongUserMetadataStoring {
    func loadAllWithReport() throws -> SongUserMetadataLoadReport {
        SongUserMetadataLoadReport(metadata: try loadAll())
    }

    func migrateRootLevelSongIdentities(for songs: [Song]) throws {}

    func loadAllStatusHistory() throws -> [WorkflowStatusChange] { [] }

    func statusHistory(forSongID songID: String) throws -> [WorkflowStatusChange] { [] }
}

/// Per-row tolerant load outcome. `metadata` holds every row that decoded
/// cleanly; `corruptSongIDs` identifies stored rows that could not be decoded
/// and were skipped (never deleted or rewritten by the load itself).
public struct SongUserMetadataLoadReport: Sendable, Equatable {
    public let metadata: [String: SongUserMetadata]
    public let corruptSongIDs: [String]

    public init(metadata: [String: SongUserMetadata], corruptSongIDs: [String] = []) {
        self.metadata = metadata
        self.corruptSongIDs = corruptSongIDs
    }
}

/// Fail-closed refusal for per-row corruption. Thrown when an upsert targets a
/// song whose currently stored row is undecodable: overwriting it with values
/// defaulted from a degraded in-memory song would erase the stored title, note
/// and workflow status (and append a bogus status-history transition), so the
/// write — including any status-history insert — must not happen. Coordinators
/// pre-check known-corrupt IDs to surface a visible warning without reaching
/// the store; this error is the backstop for all other call sites.
public struct SongUserMetadataCorruptRowError: Error, Sendable, Equatable {
    public let songIDs: [String]

    public init(songIDs: [String]) {
        self.songIDs = songIDs
    }

    public init(songID: String) {
        self.songIDs = [songID]
    }
}

/// JSON list columns of a song-metadata row. These are the only columns a
/// repair may reset; every scalar column is kept as stored.
public enum SongUserMetadataListColumn: String, CaseIterable, Sendable, Equatable {
    case aliases
    case ignoredPreviews
    case collaborators
    case hiddenProjectVersions

    /// Plain-language name for user-facing repair summaries.
    public var label: String {
        switch self {
        case .aliases: "aliases"
        case .ignoredPreviews: "ignored previews"
        case .collaborators: "collaborators"
        case .hiddenProjectVersions: "hidden project versions"
        }
    }
}

public struct SongUserMetadataRowRepair: Sendable, Equatable {
    public let songID: String
    /// Undecodable list columns that were reset to an empty list, in column order.
    public let clearedLists: [SongUserMetadataListColumn]

    public init(songID: String, clearedLists: [SongUserMetadataListColumn]) {
        self.songID = songID
        self.clearedLists = clearedLists
    }
}

/// Optional capability: explicit, user-initiated salvage of a corrupt row.
/// Loads and ordinary upserts never repair; only this call does.
public protocol SongUserMetadataRepairing: Sendable {
    /// Backs up the raw row, then resets only its undecodable JSON list columns
    /// to `[]`, keeping every other column exactly as stored. Returns nil (and
    /// writes nothing) when the row is missing or already decodes.
    func repairCorruptRow(songID: String) throws -> SongUserMetadataRowRepair?
}
