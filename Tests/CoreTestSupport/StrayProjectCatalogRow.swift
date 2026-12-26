import Foundation
import NikoMusicCore
import SQLite3

/// A `project_catalog` row whose key is not the ID inside its JSON. The store writes every
/// row under its entry's ID, so only a malformed database holds one; with it a catalog can
/// carry one project ID in two rows.
package enum StrayProjectCatalogRow {
    package static func insert(_ entry: ProjectCatalogEntry, underKey key: String, into database: SQLiteArchiveDatabase) throws {
        let json = String(decoding: try JSONEncoder().encode(entry), as: UTF8.self)
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_prepare_v2(db, "INSERT INTO project_catalog (project_id, entry_json) VALUES (?, ?);", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_bind_text(statement, 1, key, -1, transient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 2, json, -1, transient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else {
                throw SQLiteArchiveDatabase.StoreError.exec(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}

package enum SQLiteTestError: Error {
    case open
    case exec
}

/// Opens the database at `databaseURL` on its own connection and runs `sql`; throws if either step fails.
package func executeSQL(_ sql: String, databaseURL: URL) throws {
    var db: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK, let db else {
        throw SQLiteTestError.open
    }
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
        throw SQLiteTestError.exec
    }
}
