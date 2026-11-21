import Foundation
import SQLite3

public struct SQLiteCollaboratorStore: CollaboratorStoring, Sendable {
    private let database: SQLiteArchiveDatabase

    public init(database: SQLiteArchiveDatabase) throws {
        self.database = database
        try prepareDatabase()
    }

    public init(databaseURL: URL, fileManager: FileManager = .default) throws {
        try self.init(database: SQLiteArchiveDatabase(databaseURL: databaseURL, fileManager: fileManager))
    }

    public func loadAll() throws -> [Collaborator] {
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT id, display_name, updated_at FROM collaborators ORDER BY display_name COLLATE NOCASE;"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            var result: [Collaborator] = []
            let formatter = ISO8601DateFormatter()
            while true {
                let stepResult = sqlite3_step(statement)
                switch stepResult {
                case SQLITE_ROW:
                    break
                case SQLITE_DONE:
                    return result
                default:
                    throw StoreError.step(SQLiteStatement.errorMessage(db))
                }
                guard let idCString = sqlite3_column_text(statement, 0),
                      let nameCString = sqlite3_column_text(statement, 1) else { continue }
                let id = String(cString: idCString)
                let name = String(cString: nameCString)
                let updatedText = SQLiteStatement.text(statement, column: 2) ?? ""
                let updatedAt = formatter.date(from: updatedText) ?? Date()
                result.append(Collaborator(id: id, displayName: name, updatedAt: updatedAt))
            }
        }
    }

    public func upsert(_ collaborator: Collaborator) throws {
        let formatter = ISO8601DateFormatter()
        let updatedText = formatter.string(from: collaborator.updatedAt)
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = """
            INSERT INTO collaborators (id, display_name, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              display_name = excluded.display_name,
              updated_at = excluded.updated_at;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            sqlite3_bind_text(statement, 1, collaborator.id, -1, SQLiteStatement.transient)
            sqlite3_bind_text(statement, 2, collaborator.displayName, -1, SQLiteStatement.transient)
            sqlite3_bind_text(statement, 3, updatedText, -1, SQLiteStatement.transient)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw StoreError.step(SQLiteStatement.errorMessage(db))
            }
        }
    }

    public func delete(id: String) throws {
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "DELETE FROM collaborators WHERE id = ?;"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            sqlite3_bind_text(statement, 1, id, -1, SQLiteStatement.transient)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw StoreError.step(SQLiteStatement.errorMessage(db))
            }
        }
    }

    private func prepareDatabase() throws {
        try database.withConnection { db in
            let sql = """
            CREATE TABLE IF NOT EXISTS collaborators (
              id TEXT PRIMARY KEY,
              display_name TEXT NOT NULL,
              updated_at TEXT NOT NULL
            );
            """
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
        }
    }



    public typealias StoreError = SQLiteArchiveIndexStore.StoreError
}

public protocol CollaboratorStoring: Sendable {
    func loadAll() throws -> [Collaborator]
    func upsert(_ collaborator: Collaborator) throws
    func delete(id: String) throws
}
