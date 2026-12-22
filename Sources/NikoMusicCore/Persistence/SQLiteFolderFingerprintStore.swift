import Foundation
import SQLite3

/// The fingerprints of `RescanBaseline`, kept from one launch to the next in the app's own database.
///
/// This is a cache in its own table. A lost, old or damaged row only means that its song folder is scanned, so the
/// table can be dropped at any time and no migration is needed.
public struct SQLiteFolderFingerprintStore: Sendable {
    private let database: SQLiteArchiveDatabase
    private let appBuild: String

    /// `appBuild` names the running build: another build starts without fingerprints.
    public init(database: SQLiteArchiveDatabase, appBuild: String) {
        self.database = database
        self.appBuild = appBuild
    }

    /// Call it before the scan starts (`RescanBaseline`).
    public func baseline(for songs: [Song]) throws -> RescanBaseline {
        let startedAt = Date()
        return RescanBaseline(songs: songs, fingerprints: try load(), appBuild: appBuild, startedAt: startedAt)
    }

    /// Makes `next` the stored fingerprints; `baseline` holds the ones stored now. Writes only what differs.
    public func save(_ next: [String: Data], replacing baseline: RescanBaseline) throws {
        let changed = next.filter { baseline.fingerprints[$0.key] != $0.value }
        let removed = baseline.fingerprints.keys.filter { next[$0] == nil }
        guard !changed.isEmpty || !removed.isEmpty else { return }
        try database.withConnection { db in
            try Self.execute("BEGIN IMMEDIATE;", on: db)
            do {
                try Self.run("DELETE FROM archive_folder_fingerprint WHERE song_id = ?;", for: removed, on: db) { statement, id in
                    sqlite3_bind_text(statement, 1, id, -1, SQLiteStatement.transient)
                }
                try Self.run(
                    "INSERT OR REPLACE INTO archive_folder_fingerprint (song_id, fingerprint) VALUES (?, ?);", for: changed, on: db
                ) { statement, row in
                    sqlite3_bind_text(statement, 1, row.key, -1, SQLiteStatement.transient)
                    _ = row.value.withUnsafeBytes {
                        sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), SQLiteStatement.transient)
                    }
                }
                try Self.execute("COMMIT;", on: db)
            } catch {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw error
            }
        }
    }

    private func load() throws -> [String: Data] {
        try database.withConnection { db in
            try Self.execute(
                "CREATE TABLE IF NOT EXISTS archive_folder_fingerprint (song_id TEXT PRIMARY KEY, fingerprint BLOB NOT NULL) WITHOUT ROWID;",
                on: db
            )
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT song_id, fingerprint FROM archive_folder_fingerprint;", -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            var fingerprints: [String: Data] = [:]
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    guard let id = SQLiteStatement.text(statement, column: 0), let bytes = sqlite3_column_blob(statement, 1) else { continue }
                    fingerprints[id] = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1)))
                case SQLITE_DONE:
                    return fingerprints
                default:
                    throw StoreError.step(SQLiteStatement.errorMessage(db))
                }
            }
        }
    }

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.exec(SQLiteStatement.errorMessage(db)) }
    }

    /// Runs one statement for each row.
    private static func run<Rows: Sequence>(
        _ sql: String, for rows: Rows, on db: OpaquePointer, bind: (OpaquePointer?, Rows.Element) -> Void
    ) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        for row in rows {
            sqlite3_reset(statement)
            bind(statement, row)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw StoreError.step(SQLiteStatement.errorMessage(db)) }
        }
    }

    typealias StoreError = SQLiteArchiveDatabase.StoreError
}
