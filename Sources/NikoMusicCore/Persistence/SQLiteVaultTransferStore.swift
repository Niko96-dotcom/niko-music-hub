import CryptoKit
import Foundation
import SQLite3

public struct SQLiteVaultTransferStore: VaultTransferStoring, VaultRestoreStoring, VaultProjectionSupplementStoring, Sendable {
    private let database: SQLiteArchiveDatabase
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    /// Deterministic test seam for mid-iteration `sqlite3_step` failures
    /// (BUSY/IOERR/CORRUPT/FULL). Production stays `nil` and calls
    /// `sqlite3_step` directly; tests inject a failure after N rows to prove
    /// `query`/`queryRestores` fail closed instead of returning partial rows.
    var stepForTesting: (@Sendable (OpaquePointer?) -> Int32)? = nil

    public init(database: SQLiteArchiveDatabase) throws {
        self.database = database
        try database.withConnection { db in
            let sql = """
            CREATE TABLE IF NOT EXISTS vault_transfers (
                id TEXT PRIMARY KEY NOT NULL,
                state TEXT NOT NULL,
                updated_at REAL NOT NULL,
                record BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS vault_transfers_state ON vault_transfers(state);
            CREATE TABLE IF NOT EXISTS vault_restores (
                id TEXT PRIMARY KEY NOT NULL,
                project_id TEXT NOT NULL,
                phase TEXT NOT NULL,
                updated_at REAL NOT NULL,
                record BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS vault_restores_project ON vault_restores(project_id);
            CREATE INDEX IF NOT EXISTS vault_restores_phase ON vault_restores(phase);
            """
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw SQLiteArchiveDatabase.StoreError.exec(SQLiteStatement.errorMessage(db))
            }
        }
    }

    public init(databaseURL: URL, fileManager: FileManager = .default) throws {
        try self.init(database: SQLiteArchiveDatabase(databaseURL: databaseURL, fileManager: fileManager))
    }

    public var mutationLeaseURL: URL {
        database.fileURL.appendingPathExtension("project-vault.lock")
    }

    public func save(_ record: VaultTransferRecord) throws {
        let data = try encoded(record)
        try database.withConnection { db in
            try upsertTransfer(record, data: data, on: db)
        }
    }

    /// Production enforcement of the recovery-evidence barrier. Delegates to
    /// `SQLiteArchiveDatabase.proveRecoveryPersistence()` (strict checkpoint +
    /// file/dir syncs with connection-file binding). Throws fail-closed on any
    /// journal/file/dir failure while leaving read-only catalog/recovery
    /// access available. Never silently claims success.
    public func proveRecoveryPersistence() throws {
        try database.proveRecoveryPersistence()
    }

    public func claimTransfer(_ record: VaultTransferRecord) throws -> VaultTransferClaimResult {
        let data = try encoded(record)
        return try database.withConnection { db in
            try Self.execute("BEGIN IMMEDIATE;", on: db)
            var committed = false
            defer {
                if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
            }
            let source = Self.canonicalPath(record.sourceURL)
            let destination = Self.canonicalPath(record.destinationURL)
            if let existing = try transferRecords(on: db).first(where: {
                VaultTransferOwnershipPolicy.ownsProject($0.state)
                    && ($0.projectID == record.projectID
                        || Self.canonicalPath($0.sourceURL) == source
                        || Self.canonicalPath($0.destinationURL) == destination)
            }) {
                try Self.execute("COMMIT;", on: db)
                committed = true
                return .existing(existing)
            }
            try upsertTransfer(record, data: data, on: db)
            try Self.execute("COMMIT;", on: db)
            committed = true
            return .claimed(record)
        }
    }

    public func record(id: UUID) throws -> VaultTransferRecord? {
        try query("SELECT record FROM vault_transfers WHERE id=? ORDER BY updated_at;", bind: { statement in
            sqlite3_bind_text(statement, 1, id.uuidString, -1, SQLiteStatement.transient)
        }).first
    }

    public func recoverableRecords() throws -> [VaultTransferRecord] {
        try recoverableTransfers(reportingUnreadable: false).records
    }

    public func recoverableRecordsReport() throws -> VaultJournalReadReport<VaultTransferRecord> {
        try recoverableTransfers(reportingUnreadable: true)
    }

    private func recoverableTransfers(reportingUnreadable: Bool) throws -> VaultJournalReadReport<VaultTransferRecord> {
        let terminal = [VaultTransferState.archiveVerified, .archivedLocal, .archivedOnlineOnly, .readyLocal, .openingInCubase, .recoveryRequired, .superseded]
        let placeholders = terminal.map { _ in "?" }.joined(separator: ",")
        return try queryReport("SELECT record,id,state FROM vault_transfers WHERE state NOT IN (\(placeholders)) ORDER BY updated_at;", bind: { statement in
            for (offset, state) in terminal.enumerated() {
                sqlite3_bind_text(statement, Int32(offset + 1), state.rawValue, -1, SQLiteStatement.transient)
            }
        }, reportingUnreadable: reportingUnreadable)
    }

    public func verifiedArchiveGeneration(projectID: ProjectID) throws -> VaultTransferRecord? {
        let states: [VaultTransferState] = [.archiveVerified, .archivedLocal, .archivedOnlineOnly]
        let placeholders = states.map { _ in "?" }.joined(separator: ",")
        let candidates = try query("SELECT record FROM vault_transfers WHERE state IN (\(placeholders));", bind: { statement in
            for (offset, state) in states.enumerated() {
                sqlite3_bind_text(statement, Int32(offset + 1), state.rawValue, -1, SQLiteStatement.transient)
            }
        }).filter { $0.projectID == projectID }
        guard let newest = candidates.max(by: Self.isEarlierVerifiedGeneration) else {
            return nil
        }
        return newest
    }

    public func allTransferRecords() throws -> [VaultTransferRecord] {
        try query("SELECT record FROM vault_transfers ORDER BY updated_at DESC;", bind: { _ in })
    }

    /// `allTransferRecords()` for a caller that reads the journal again and
    /// again: every row is still read, but only a changed one is decoded.
    public func allTransferRecords(
        reusing decoded: inout DecodedVaultJournalRows<VaultTransferRecord>
    ) throws -> [VaultTransferRecord] {
        try records("SELECT record FROM vault_transfers ORDER BY updated_at DESC;", reusing: &decoded)
    }

    public func allTransferRecordsReport() throws -> VaultJournalReadReport<VaultTransferRecord> {
        try queryReport("SELECT record,id,state FROM vault_transfers ORDER BY updated_at DESC;", bind: { _ in }, reportingUnreadable: true)
    }

    public func compareAndSetProjectionSupplement(
        _ supplement: VaultProjectionSupplement,
        transferID: UUID,
        expectedManifest: VaultManifest,
        expectedDestinationURL: URL,
        expectedState: VaultTransferState
    ) throws -> VaultTransferRecord {
        try database.withConnection { db in
            try Self.execute("BEGIN IMMEDIATE;", on: db)
            var committed = false
            defer {
                if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
            }
            guard var record = try transferRecords(on: db).first(where: { $0.id == transferID }),
                  record.manifestID == expectedManifest.id,
                  record.state == expectedState,
                  Self.canonicalPath(record.destinationURL) == Self.canonicalPath(expectedDestinationURL),
                  let manifest = record.manifest,
                  manifest.id == expectedManifest.id,
                  manifest.archiveLayout == expectedManifest.archiveLayout,
                  manifest.hasSameImmutableContent(as: expectedManifest) else {
                throw VaultProjectionSupplementError.conflict
            }
            try supplement.validate(against: manifest)
            if let existing = record.projectionSupplement {
                guard existing == supplement else {
                    throw VaultProjectionSupplementError.conflict
                }
                try Self.execute("COMMIT;", on: db)
                committed = true
                return record
            }

            record.projectionSupplement = supplement
            let data = try encoded(record)
            try updateTransferBlobPreservingMetadata(
                id: transferID,
                data: data,
                on: db
            )
            try Self.execute("COMMIT;", on: db)
            committed = true
            return record
        }
    }

    public func saveRestore(_ record: VaultRestoreRecord) throws {
        let data = try encoded(record)
        try database.withConnection { db in
            try upsertRestore(record, data: data, on: db)
        }
    }

    public func claimRestore(_ record: VaultRestoreRecord) throws -> VaultRestoreClaimResult {
        let data = try encoded(record)
        return try database.withConnection { db in
            try Self.execute("BEGIN IMMEDIATE;", on: db)
            var committed = false
            defer {
                if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
            }
            if let existing = try restoreClaimOwner(
                projectID: record.projectID,
                archiveGenerationURL: record.archiveGenerationURL,
                destinationURL: record.destinationURL,
                on: db
            ) {
                try Self.execute("COMMIT;", on: db)
                committed = true
                return .existing(existing)
            }
            try upsertRestore(record, data: data, on: db)
            try Self.execute("COMMIT;", on: db)
            committed = true
            return .claimed(record)
        }
    }

    /// The answer `claimRestore` gives for a restore of this project, Vault copy
    /// and destination, without writing: the open restore that owns one of
    /// them, or nil. Like the claim it throws `StoreError.decode` while any
    /// restore row is unreadable. Restore & Open asks this before it writes
    /// its Keep Local pin, so a claim that would be refused leaves no pin.
    public func restoreClaimOwner(
        projectID: ProjectID,
        archiveGenerationURL: URL,
        destinationURL: URL
    ) throws -> VaultRestoreRecord? {
        try database.withConnection { db in
            try restoreClaimOwner(
                projectID: projectID,
                archiveGenerationURL: archiveGenerationURL,
                destinationURL: destinationURL,
                on: db
            )
        }
    }

    private func restoreClaimOwner(
        projectID: ProjectID,
        archiveGenerationURL: URL,
        destinationURL: URL,
        on db: OpaquePointer
    ) throws -> VaultRestoreRecord? {
        let archiveGeneration = Self.canonicalPath(archiveGenerationURL)
        let destination = Self.canonicalPath(destinationURL)
        return try restoreRecords(on: db).first {
            $0.completedAt == nil
                && $0.phase != .superseded
                && $0.supersededBy == nil
                && ($0.projectID == projectID
                    || Self.canonicalPath($0.archiveGenerationURL) == archiveGeneration
                    || Self.canonicalPath($0.destinationURL) == destination)
        }
    }

    public func restoreRecord(id: UUID) throws -> VaultRestoreRecord? {
        try queryRestores("SELECT record FROM vault_restores WHERE id=?;", bind: { statement in
            sqlite3_bind_text(statement, 1, id.uuidString, -1, SQLiteStatement.transient)
        }).first
    }

    public func recoverableRestoreRecords() throws -> [VaultRestoreRecord] {
        try queryRestores(
            "SELECT record FROM vault_restores WHERE completed_at IS NULL ORDER BY updated_at;",
            bind: { _ in }
        ).filter { $0.phase != .superseded && $0.supersededBy == nil }
    }

    /// `recoverableRestoreRecords()`, decoding only the rows that changed.
    public func recoverableRestoreRecords(
        reusing decoded: inout DecodedVaultJournalRows<VaultRestoreRecord>
    ) throws -> [VaultRestoreRecord] {
        try records("SELECT record FROM vault_restores ORDER BY updated_at;", reusing: &decoded)
            .filter { $0.completedAt == nil && $0.phase != .superseded && $0.supersededBy == nil }
    }

    public func reconcileRestoreRecordsForRecovery() throws -> [VaultRestoreRecord] {
        try reconcileRestores(reportingUnreadable: false).records
    }

    /// An undecodable row is never rewritten, and while one exists no restore is
    /// retired or returned: its project, Vault copy and destination are in the
    /// blob, so it may conflict with any restore and be the one that should win.
    public func reconcileRestoreRecordsForRecoveryReport() throws -> VaultJournalReadReport<VaultRestoreRecord> {
        try reconcileRestores(reportingUnreadable: true)
    }

    private func reconcileRestores(reportingUnreadable: Bool) throws -> VaultJournalReadReport<VaultRestoreRecord> {
        try database.withConnection { db in
            try Self.execute("BEGIN IMMEDIATE;", on: db)
            var committed = false
            defer {
                if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
            }

            let journal = try decodedRecords(
                on: db,
                sql: "SELECT record,id,phase,project_id FROM vault_restores ORDER BY updated_at DESC;",
                as: VaultRestoreRecord.self,
                reportingUnreadable: reportingUnreadable ? .restores : nil
            )
            // Nothing was written, so the deferred ROLLBACK only ends the read.
            guard journal.unreadableRows.isEmpty else {
                return VaultJournalReadReport(records: [], unreadableRows: journal.unreadableRows)
            }
            let candidates = journal.records.filter {
                $0.completedAt == nil
                    && $0.phase != .superseded
                    && $0.supersededBy == nil
            }
            var parents = Array(candidates.indices)
            func root(of index: Int) -> Int {
                var current = index
                while parents[current] != current { current = parents[current] }
                return current
            }
            if candidates.count > 1 {
                for left in candidates.indices {
                    for right in candidates.indices where right > left {
                        guard Self.restoreRecordsConflict(candidates[left], candidates[right]) else {
                            continue
                        }
                        let leftRoot = root(of: left)
                        let rightRoot = root(of: right)
                        if leftRoot != rightRoot { parents[rightRoot] = leftRoot }
                    }
                }
            }

            var components: [Int: [VaultRestoreRecord]] = [:]
            for index in candidates.indices {
                components[root(of: index), default: []].append(candidates[index])
            }
            var winners: [VaultRestoreRecord] = []
            for component in components.values {
                guard let winner = component.max(by: Self.isOlderRestoreCandidate) else { continue }
                for loser in component where loser.id != winner.id {
                    var retired = loser
                    try retired.changePhase(to: .superseded)
                    retired.supersededBy = winner.id
                    let data = try encoded(retired)
                    try upsertRestore(retired, data: data, on: db)
                }
                winners.append(winner)
            }

            try Self.execute("COMMIT;", on: db)
            committed = true
            return VaultJournalReadReport(
                records: winners.sorted(by: Self.isOlderRestoreCandidate),
                unreadableRows: journal.unreadableRows
            )
        }
    }

    private func query(_ sql: String, bind: (OpaquePointer?) -> Void) throws -> [VaultTransferRecord] {
        try queryReport(sql, bind: bind, reportingUnreadable: false).records
    }

    /// With `reportingUnreadable`, the SQL must select `record,id,state`.
    private func queryReport(
        _ sql: String,
        bind: (OpaquePointer?) -> Void,
        reportingUnreadable: Bool
    ) throws -> VaultJournalReadReport<VaultTransferRecord> {
        let step = stepForTesting ?? { sqlite3_step($0) }
        return try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            bind(statement)
            return try stepRecords(
                statement,
                on: db,
                step: step,
                reportingUnreadable: reportingUnreadable ? .transfers : nil,
                decode: { try decodedRecord(VaultTransferRecord.self, from: $0) }
            )
        }
    }

    /// Every row of `sql`, which selects only `record`. Like the plain reads it
    /// throws when a step or a row's decoding fails; `decoded` then stays as it was.
    private func records<T: Decodable & Sendable>(
        _ sql: String,
        reusing decoded: inout DecodedVaultJournalRows<T>
    ) throws -> [T] {
        let known = decoded.recordsByBlobDigest
        var current: [SHA256Digest: T] = [:]
        let step = stepForTesting ?? { sqlite3_step($0) }
        let records = try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            return try stepRecords(statement, on: db, step: step, reportingUnreadable: nil) { statement in
                let digest = SHA256.hash(data: UnsafeRawBufferPointer(
                    start: sqlite3_column_blob(statement, 0), count: Int(sqlite3_column_bytes(statement, 0))
                ))
                let record = try known[digest] ?? decodedRecord(T.self, from: statement)
                current[digest] = record
                return record
            }.records
        }
        decoded.recordsByBlobDigest = current
        return records
    }

    /// Reads every row of a prepared statement whose column 0 is the `record`
    /// blob. With a journal to report, columns 1 and 2 must be the row's `id`
    /// and `state`/`phase` (and column 3 a restore's `project_id`), and a blob
    /// that fails to decode is reported instead of failing the read. A failed
    /// step always throws.
    private func stepRecords<T: Decodable & Sendable>(
        _ statement: OpaquePointer?,
        on db: OpaquePointer?,
        step: (OpaquePointer?) -> Int32,
        reportingUnreadable journal: VaultJournalUnreadableRow.Journal?,
        decode: (OpaquePointer?) throws -> T
    ) throws -> VaultJournalReadReport<T> {
        var report = VaultJournalReadReport<T>(records: [])
        while true {
            switch step(statement) {
            case SQLITE_ROW:
                do {
                    report.records.append(try decode(statement))
                } catch let error as SQLiteArchiveDatabase.StoreError {
                    guard let journal, case .decode = error else { throw error }
                    report.unreadableRows.append(VaultJournalUnreadableRow(
                        journal: journal,
                        id: SQLiteStatement.text(statement, column: 1) ?? "",
                        state: SQLiteStatement.text(statement, column: 2) ?? "",
                        projectID: journal == .restores ? SQLiteStatement.text(statement, column: 3) ?? "" : nil,
                        reason: String(describing: error)
                    ))
                }
            case SQLITE_DONE:
                return report
            default:
                throw SQLiteArchiveDatabase.StoreError.step(SQLiteStatement.errorMessage(db))
            }
        }
    }

    private func decodedRecord<T: Decodable>(_ type: T.Type, from statement: OpaquePointer?) throws -> T {
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let bytes = sqlite3_column_blob(statement, 0) else {
            throw SQLiteArchiveDatabase.StoreError.decode("record blob is NULL or empty")
        }
        do { return try decoder.decode(type, from: Data(bytes: bytes, count: count)) }
        catch { throw SQLiteArchiveDatabase.StoreError.decode(String(describing: error)) }
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        do { return try encoder.encode(value) }
        catch { throw SQLiteArchiveDatabase.StoreError.encode(String(describing: error)) }
    }

    private func upsertTransfer(_ record: VaultTransferRecord, data: Data, on db: OpaquePointer) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT INTO vault_transfers(id,state,updated_at,record) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state,updated_at=excluded.updated_at,record=excluded.record;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, record.id.uuidString, -1, SQLiteStatement.transient)
        sqlite3_bind_text(statement, 2, record.state.rawValue, -1, SQLiteStatement.transient)
        sqlite3_bind_double(statement, 3, record.updatedAt.timeIntervalSince1970)
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 4, bytes.baseAddress, Int32(bytes.count), SQLiteStatement.transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteArchiveDatabase.StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    private func updateTransferBlobPreservingMetadata(
        id: UUID,
        data: Data,
        on db: OpaquePointer
    ) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(
            db,
            "UPDATE vault_transfers SET record=? WHERE id=?;",
            -1,
            &statement,
            nil
        ) == SQLITE_OK else {
            throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(
                statement,
                1,
                bytes.baseAddress,
                Int32(bytes.count),
                SQLiteStatement.transient
            )
        }
        sqlite3_bind_text(statement, 2, id.uuidString, -1, SQLiteStatement.transient)
        guard sqlite3_step(statement) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw SQLiteArchiveDatabase.StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    private func upsertRestore(_ record: VaultRestoreRecord, data: Data, on db: OpaquePointer) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "INSERT INTO vault_restores(id,project_id,phase,updated_at,record) VALUES(?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET phase=excluded.phase,updated_at=excluded.updated_at,record=excluded.record;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, record.id.uuidString, -1, SQLiteStatement.transient)
        sqlite3_bind_text(statement, 2, record.projectID.description, -1, SQLiteStatement.transient)
        sqlite3_bind_text(statement, 3, record.phase.rawValue, -1, SQLiteStatement.transient)
        sqlite3_bind_double(statement, 4, record.updatedAt.timeIntervalSince1970)
        _ = data.withUnsafeBytes { bytes in
            sqlite3_bind_blob(statement, 5, bytes.baseAddress, Int32(bytes.count), SQLiteStatement.transient)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw SQLiteArchiveDatabase.StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    private func transferRecords(on db: OpaquePointer) throws -> [VaultTransferRecord] {
        try decodedRecords(on: db, sql: "SELECT record FROM vault_transfers ORDER BY updated_at DESC;", as: VaultTransferRecord.self).records
    }

    private func restoreRecords(on db: OpaquePointer) throws -> [VaultRestoreRecord] {
        try decodedRecords(on: db, sql: "SELECT record FROM vault_restores ORDER BY updated_at DESC;", as: VaultRestoreRecord.self).records
    }

    private func decodedRecords<T: Decodable & Sendable>(
        on db: OpaquePointer,
        sql: String,
        as type: T.Type,
        reportingUnreadable journal: VaultJournalUnreadableRow.Journal? = nil
    ) throws -> VaultJournalReadReport<T> {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        return try stepRecords(
            statement, on: db, step: { sqlite3_step($0) }, reportingUnreadable: journal,
            decode: { try decodedRecord(type, from: $0) }
        )
    }

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SQLiteArchiveDatabase.StoreError.exec(SQLiteStatement.errorMessage(db))
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func restoreRecordsConflict(
        _ lhs: VaultRestoreRecord,
        _ rhs: VaultRestoreRecord
    ) -> Bool {
        lhs.projectID == rhs.projectID
            || canonicalPath(lhs.archiveGenerationURL) == canonicalPath(rhs.archiveGenerationURL)
            || canonicalPath(lhs.destinationURL) == canonicalPath(rhs.destinationURL)
    }

    private static func isOlderRestoreCandidate(
        _ lhs: VaultRestoreRecord,
        _ rhs: VaultRestoreRecord
    ) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    /// Verified-generation ordering is immutable. UUID ordering resolves equal
    /// creation timestamps deterministically without consulting mutable state.
    private static func isEarlierVerifiedGeneration(
        _ lhs: VaultTransferRecord,
        _ rhs: VaultTransferRecord
    ) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private func queryRestores(_ sql: String, bind: (OpaquePointer?) -> Void) throws -> [VaultRestoreRecord] {
        // `completed_at` is stored inside the record blob; filter decoded rows so
        // old databases need no column migration.
        let effectiveSQL = sql.replacingOccurrences(of: " WHERE completed_at IS NULL", with: "")
        let step = stepForTesting ?? { sqlite3_step($0) }
        return try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, effectiveSQL, -1, &statement, nil) == SQLITE_OK else {
                throw SQLiteArchiveDatabase.StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            bind(statement)
            var records: [VaultRestoreRecord] = []
            while true {
                switch step(statement) {
                case SQLITE_ROW:
                    let record = try decodedRecord(VaultRestoreRecord.self, from: statement)
                    if !sql.contains("completed_at IS NULL") || record.completedAt == nil { records.append(record) }
                case SQLITE_DONE:
                    return records
                default:
                    throw SQLiteArchiveDatabase.StoreError.step(SQLiteStatement.errorMessage(db))
                }
            }
        }
    }

}

/// The Vault journal rows of a caller's last read, by the SHA-256 of their
/// `record` blob. Decoding depends on the blob alone, so a row whose blob is
/// unchanged gives the same record without decoding its manifest again. Rows
/// that are gone or changed are dropped with the next read.
public struct DecodedVaultJournalRows<Record: Sendable>: Sendable {
    fileprivate var recordsByBlobDigest: [SHA256Digest: Record] = [:]

    public init() {}
}

/// A Vault journal row whose `record` blob could not be decoded: a damaged blob,
/// or a row written by a newer app version. Only its plain SQL columns are
/// known, so launch recovery reports it and leaves it untouched.
public struct VaultJournalUnreadableRow: Equatable, Hashable, Sendable {
    public enum Journal: String, Sendable {
        case transfers
        case restores
    }

    public var journal: Journal
    public var id: String
    /// The row's `state` (transfers) or `phase` (restores) column as stored.
    public var state: String
    /// The `project_id` column. Only `vault_restores` has one.
    public var projectID: String?
    public var reason: String

    public init(journal: Journal, id: String, state: String, projectID: String? = nil, reason: String) {
        self.journal = journal
        self.id = id
        self.state = state
        self.projectID = projectID
        self.reason = reason
    }
}

/// The readable records of one journal read, plus the rows that could not be
/// decoded. A failed statement or connection still throws instead.
public struct VaultJournalReadReport<Record: Sendable>: Sendable {
    public var records: [Record]
    public var unreadableRows: [VaultJournalUnreadableRow]

    public init(records: [Record], unreadableRows: [VaultJournalUnreadableRow] = []) {
        self.records = records
        self.unreadableRows = unreadableRows
    }
}

extension VaultJournalReadReport: Equatable where Record: Equatable {}
