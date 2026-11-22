import Foundation
import NikoMusicCore

/// Song metadata in memory: the one parameterized metadata store fake of the archive tests.
///
/// `loadError` refuses every load. `writeError` refuses every write; a refused write still counts as an
/// attempt. With `keepsWrites` each saved write lands in `stored` and later loads see it; without it loads
/// keep answering the metadata the store started with. `corruptSongIDs` is reported by `loadAllWithReport`.
final class TestMetadataStore: SongUserMetadataStoring, @unchecked Sendable {
    /// Every member below is read and written only under `lock`.
    private let lock = NSLock()
    private let loadError: (any Error)?
    private let keepsWrites: Bool
    private var storedMetadata: [String: SongUserMetadata]
    private var storedWriteError: (any Error)?
    private var storedCorruptSongIDs: [String] = []
    private var upserts = 0
    private var bulkUpserts = 0
    private var saved = 0

    init(
        _ metadata: [String: SongUserMetadata] = [:],
        keepsWrites: Bool = false,
        loadError: (any Error)? = nil,
        writeError: (any Error)? = nil
    ) {
        self.storedMetadata = metadata
        self.keepsWrites = keepsWrites
        self.loadError = loadError
        self.storedWriteError = writeError
    }

    var stored: [String: SongUserMetadata] {
        get { lock.withLock { storedMetadata } }
        set { lock.withLock { storedMetadata = newValue } }
    }

    var writeError: (any Error)? {
        get { lock.withLock { storedWriteError } }
        set { lock.withLock { storedWriteError = newValue } }
    }

    var corruptSongIDs: [String] {
        get { lock.withLock { storedCorruptSongIDs } }
        set { lock.withLock { storedCorruptSongIDs = newValue } }
    }

    /// `upsert` calls, refused ones included.
    var upsertCallCount: Int { lock.withLock { upserts } }
    /// `upsertAll` calls, refused ones included.
    var upsertAllCallCount: Int { lock.withLock { bulkUpserts } }
    /// `upsert` and `upsertAll` calls, refused ones included.
    var writeAttempts: Int { lock.withLock { upserts + bulkUpserts } }
    /// Writes that were not refused.
    var savedWrites: Int { lock.withLock { saved } }

    func loadAll() throws -> [String: SongUserMetadata] {
        if let loadError { throw loadError }
        return stored
    }

    func loadAllWithReport() throws -> SongUserMetadataLoadReport {
        let metadata = try loadAll()
        return SongUserMetadataLoadReport(metadata: metadata, corruptSongIDs: corruptSongIDs)
    }

    func upsert(_ metadata: SongUserMetadata) throws {
        lock.withLock { upserts += 1 }
        try save([metadata])
    }

    func upsertAll(_ metadata: [SongUserMetadata]) throws {
        lock.withLock { bulkUpserts += 1 }
        try save(metadata)
    }

    private func save(_ metadata: [SongUserMetadata]) throws {
        try lock.withLock {
            if let storedWriteError { throw storedWriteError }
            saved += 1
            guard keepsWrites else { return }
            for item in metadata { storedMetadata[item.songID] = item }
        }
    }
}
