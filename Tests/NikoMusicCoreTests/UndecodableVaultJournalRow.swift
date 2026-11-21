import Foundation
import SQLite3
@testable import NikoMusicCore

/// Writes a Vault journal row whose `record` blob is not JSON, the way a damaged
/// blob or a row written by a newer app version looks to this build.
enum UndecodableVaultJournalRow {
    enum FixtureError: Error {
        case exec(String)
    }

    static func insertTransfer(id: UUID, state: String, updatedAt: Double = 300, databaseURL: URL) throws {
        try exec(
            "INSERT INTO vault_transfers(id,state,updated_at,record) VALUES('\(id.uuidString)','\(state)',\(updatedAt),X'6E6F742D6A736F6E');",
            databaseURL: databaseURL
        )
    }

    static func insertRestore(id: UUID, projectID: ProjectID, phase: String, updatedAt: Double = 300, databaseURL: URL) throws {
        try insertRestore(id: id, projectIDColumn: projectID.description, phase: phase, updatedAt: updatedAt, databaseURL: databaseURL)
    }

    static func insertRestore(id: UUID, projectIDColumn: String, phase: String, updatedAt: Double = 300, databaseURL: URL) throws {
        try exec(
            "INSERT INTO vault_restores(id,project_id,phase,updated_at,record) VALUES('\(id.uuidString)','\(projectIDColumn)','\(phase)',\(updatedAt),X'6E6F742D6A736F6E');",
            databaseURL: databaseURL
        )
    }

    /// A restore row whose blob is `record`, as an older app version wrote it.
    static func insertRestore(id: UUID, projectID: ProjectID, phase: String, record: Data, updatedAt: Double = 300, databaseURL: URL) throws {
        let blob = record.map { String(format: "%02X", $0) }.joined()
        try exec(
            "INSERT INTO vault_restores(id,project_id,phase,updated_at,record) VALUES('\(id.uuidString)','\(projectID.description)','\(phase)',\(updatedAt),X'\(blob)');",
            databaseURL: databaseURL
        )
    }

    /// Removes a planted restore row, the way a repaired journal looks.
    static func deleteRestore(id: UUID, databaseURL: URL) throws {
        try exec("DELETE FROM vault_restores WHERE id='\(id.uuidString)';", databaseURL: databaseURL)
    }

    /// A restore row's stored columns and blob, byte for byte, to prove a row was never rewritten.
    struct StoredRow: Equatable {
        var projectID: String
        var phase: String
        var updatedAt: Double
        var record: Data
    }

    static func restoreRow(id: UUID, databaseURL: URL) throws -> StoredRow? {
        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        return try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT project_id,phase,updated_at,record FROM vault_restores WHERE id='\(id.uuidString)';"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw FixtureError.exec(String(cString: sqlite3_errmsg(db)))
            }
            guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
            let bytes = sqlite3_column_blob(statement, 3)
            return StoredRow(
                projectID: String(cString: sqlite3_column_text(statement, 0)),
                phase: String(cString: sqlite3_column_text(statement, 1)),
                updatedAt: sqlite3_column_double(statement, 2),
                record: bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, 3))) } ?? Data()
            )
        }
    }

    private static func exec(_ sql: String, databaseURL: URL) throws {
        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        try database.withConnection { db in
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw FixtureError.exec(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
