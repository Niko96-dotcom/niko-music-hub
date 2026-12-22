import Foundation
import SQLite3

public struct SQLiteSongUserMetadataStore: SongUserMetadataStoring, SongUserMetadataRepairing, Sendable {
    private let database: SQLiteArchiveDatabase
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(database: SQLiteArchiveDatabase) throws {
        self.database = database
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
        try prepareDatabase()
    }

    public init(databaseURL: URL, fileManager: FileManager = .default) throws {
        try self.init(database: SQLiteArchiveDatabase(databaseURL: databaseURL, fileManager: fileManager))
    }

    public static func defaultStoreURL(fileManager: FileManager = .default) -> URL {
        SQLiteArchiveIndexStore.defaultStoreURL(fileManager: fileManager)
    }

    /// Tolerant read: every row decodes independently, so one corrupt row
    /// (malformed JSON, undecodable value) is skipped without hiding the good
    /// rows. SQLite-level failures (prepare/step) still throw.
    public func loadAll() throws -> [String: SongUserMetadata] {
        try loadAllWithReport().metadata
    }

    /// Tolerant read with integrity reporting. Corrupt rows are skipped and
    /// their song IDs returned in `corruptSongIDs`; the rows themselves are
    /// left untouched (loads never write). SQLite-level failures still throw.
    public func loadAllWithReport() throws -> SongUserMetadataLoadReport {
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = """
            SELECT song_id, virtual_title, aliases_json, app_note, preview_selection_mode,
                   manual_main_preview_id, ignored_preview_ids_json, updated_at,
                   collaborator_ids_json, is_ignored, cpr_selection_mode,
                   manual_main_cpr_id, ignored_cpr_ids_json, workflow_status, board_position
            FROM song_metadata;
            """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            var result: [String: SongUserMetadata] = [:]
            var corruptSongIDs: [String] = []
            let formatter = ISO8601DateFormatter()
            while true {
                let stepResult = sqlite3_step(statement)
                switch stepResult {
                case SQLITE_ROW:
                    break
                case SQLITE_DONE:
                    return SongUserMetadataLoadReport(metadata: result, corruptSongIDs: corruptSongIDs)
                default:
                    throw StoreError.step(SQLiteStatement.errorMessage(db))
                }
                guard let idCString = sqlite3_column_text(statement, 0) else { continue }
                let songID = String(cString: idCString)
                let virtualTitle = optionalText(statement, column: 1)
                let aliasesJSON = SQLiteStatement.text(statement, column: 2) ?? "[]"
                let appNote = optionalText(statement, column: 3)
                let modeRaw = SQLiteStatement.text(statement, column: 4) ?? PreviewSelectionMode.auto.rawValue
                let manualPreviewID = optionalText(statement, column: 5)
                let ignoredPreviewJSON = SQLiteStatement.text(statement, column: 6) ?? "[]"
                let updatedText = SQLiteStatement.text(statement, column: 7) ?? ""
                let collaboratorJSON = SQLiteStatement.text(statement, column: 8) ?? "[]"
                let isIgnored = sqlite3_column_int(statement, 9) != 0
                let cprModeRaw = SQLiteStatement.text(statement, column: 10) ?? CPRSelectionMode.auto.rawValue
                let manualCPRID = optionalText(statement, column: 11)
                let ignoredCPRJSON = SQLiteStatement.text(statement, column: 12) ?? "[]"
                let workflowStatusRaw = optionalText(statement, column: 13)
                let boardPosition = sqlite3_column_type(statement, 14) == SQLITE_NULL
                    ? nil : sqlite3_column_double(statement, 14)
                let aliases: [String]
                let ignoredPreviews: [String]
                let collaboratorIDs: [String]
                let ignoredCPRs: [String]
                do {
                    aliases = try decodeStringArray(aliasesJSON)
                    ignoredPreviews = try decodeStringArray(ignoredPreviewJSON)
                    collaboratorIDs = try decodeStringArray(collaboratorJSON)
                    ignoredCPRs = try decodeStringArray(ignoredCPRJSON)
                } catch {
                    // One corrupt row must not hide the good rows, and a read
                    // must never delete or rewrite stored data: skip and report.
                    corruptSongIDs.append(songID)
                    continue
                }
                let previewMode = PreviewSelectionMode(rawValue: modeRaw) ?? .auto
                let cprMode = CPRSelectionMode(rawValue: cprModeRaw) ?? .auto
                let workflowStatus = workflowStatusRaw.flatMap(ProjectWorkflowStatus.init(rawValue:))
                let updatedAt = FastISO8601.date(from: updatedText, fallback: formatter) ?? Date()
                result[songID] = SongUserMetadata(
                    songID: songID,
                    virtualTitle: virtualTitle,
                    aliases: aliases,
                    appNote: appNote,
                    previewSelectionMode: previewMode,
                    manualMainPreviewID: manualPreviewID,
                    ignoredPreviewCandidateIDs: ignoredPreviews,
                    collaboratorIDs: collaboratorIDs,
                    workflowStatus: workflowStatus,
                    boardPosition: boardPosition,
                    isIgnored: isIgnored,
                    cprSelectionMode: cprMode,
                    manualMainCPRID: manualCPRID,
                    ignoredCPRVersionIDs: ignoredCPRs,
                    updatedAt: updatedAt
                )
            }
        }
    }

    /// Most rows store empty arrays; `[]` decodes to an empty array without a JSON pass.
    private func decodeStringArray(_ json: String) throws -> [String] {
        if json == "[]" { return [] }
        return try decoder.decode([String].self, from: Data(json.utf8))
    }

    public func upsert(_ metadata: SongUserMetadata) throws {
        try upsertAll([metadata])
    }

    public func migrateRootLevelSongIdentities(for songs: [Song]) throws {
        let targets = Set(songs.compactMap { song -> String? in
            RootLevelSongIdentity.isLooseProjectID(song.id)
                && RootLevelSongIdentity.id(forProjectFile: song.folderPath) == song.id ? song.id : nil
        })
        guard !targets.isEmpty else { return }
        try database.withConnection { db in
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            do {
                // Include history-only and repaired rows, including versions that no longer exist.
                var statement: OpaquePointer?
                let sql = """
                SELECT song_id, 1 FROM song_metadata
                UNION SELECT song_id, 0 FROM song_status_history
                UNION SELECT song_id, 0 FROM song_metadata_repair_backup;
                """
                guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                    throw StoreError.prepare(SQLiteStatement.errorMessage(db))
                }
                var metadataIDs = Set<String>()
                var migrations: [String: String] = [:]
                do {
                    defer { sqlite3_finalize(statement) }
                    while true {
                        let step = sqlite3_step(statement)
                        if step == SQLITE_DONE { break }
                        guard step == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
                            throw StoreError.step(SQLiteStatement.errorMessage(db))
                        }
                        let oldID = String(cString: text)
                        if sqlite3_column_int(statement, 1) == 1 { metadataIDs.insert(oldID) }
                        guard oldID.hasPrefix("/"), ProjectFileFormat.mayName(path: oldID),
                              let target = RootLevelSongIdentity.id(forProjectFile: URL(fileURLWithPath: oldID)),
                              targets.contains(target) else { continue }
                        var isDirectory: ObjCBool = false
                        if FileManager.default.fileExists(atPath: oldID, isDirectory: &isDirectory), isDirectory.boolValue { continue }
                        migrations[oldID] = target
                    }
                }
                let groups = Dictionary(grouping: migrations, by: \.value)
                for (target, sources) in groups {
                    let occupied = sources.filter { metadataIDs.contains($0.key) }.count
                        + (metadataIDs.contains(target) ? 1 : 0)
                    guard occupied <= 1 else {
                        throw StoreError.exec("Conflicting details for a loose project; all original records were kept.")
                    }
                }
                for (source, target) in migrations.sorted(by: { $0.key < $1.key }) {
                    for table in ["song_metadata", "song_status_history", "song_metadata_repair_backup"] {
                        var update: OpaquePointer?
                        defer { sqlite3_finalize(update) }
                        guard sqlite3_prepare_v2(db, "UPDATE \(table) SET song_id = ? WHERE song_id = ?;", -1, &update, nil) == SQLITE_OK else {
                            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
                        }
                        sqlite3_bind_text(update, 1, target, -1, SQLiteStatement.transient)
                        sqlite3_bind_text(update, 2, source, -1, SQLiteStatement.transient)
                        guard sqlite3_step(update) == SQLITE_DONE else { throw StoreError.step(SQLiteStatement.errorMessage(db)) }
                    }
                }
                guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                    throw StoreError.exec(SQLiteStatement.errorMessage(db))
                }
            } catch {
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw error
            }
        }
    }

    public func upsertAll(_ metadata: [SongUserMetadata]) throws {
        guard !metadata.isEmpty else { return }
        let formatter = ISO8601DateFormatter()
        try database.withConnection { db in
            // Scan-time persists write the whole catalog; without an explicit transaction
            // SQLite commits (and fsyncs) once per row.
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            do {
                for item in metadata {
                    try upsertItem(item, formatter: formatter, db: db)
                }
            } catch {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw error
            }
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
        }
    }

    private func upsertItem(_ item: SongUserMetadata, formatter: ISO8601DateFormatter, db: OpaquePointer) throws {
        // Fail-closed backstop (M1): a stored row whose JSON columns no longer
        // decode must never be overwritten with defaulted in-memory values.
        // Single-row read only — ordinary edits never pay for a full-table read.
        // Checked before any status-history insert so refusal mutates nothing.
        if try isStoredRowCorrupt(songID: item.songID, db: db) {
            throw SongUserMetadataCorruptRowError(songID: item.songID)
        }
        let previousStatus = try storedWorkflowStatus(for: item.songID, db: db)
        if previousStatus != item.workflowStatus {
            try insertStatusChange(
                WorkflowStatusChange(
                    songID: item.songID,
                    fromStatus: previousStatus,
                    toStatus: item.workflowStatus,
                    changedAt: item.updatedAt
                ),
                formatter: formatter,
                db: db
            )
        }
        let aliasesData = try encoder.encode(item.aliases)
        let ignoredPreviewData = try encoder.encode(item.ignoredPreviewCandidateIDs)
        let collaboratorData = try encoder.encode(item.collaboratorIDs)
        let ignoredCPRData = try encoder.encode(item.ignoredCPRVersionIDs)
        guard let aliasesJSON = String(data: aliasesData, encoding: .utf8),
              let ignoredPreviewJSON = String(data: ignoredPreviewData, encoding: .utf8),
              let collaboratorJSON = String(data: collaboratorData, encoding: .utf8),
              let ignoredCPRJSON = String(data: ignoredCPRData, encoding: .utf8) else {
            throw StoreError.encode("utf8")
        }
        let updatedText = formatter.string(from: item.updatedAt)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        INSERT INTO song_metadata (
          song_id, virtual_title, aliases_json, app_note, preview_selection_mode,
          manual_main_preview_id, ignored_preview_ids_json, updated_at,
          collaborator_ids_json, is_ignored, cpr_selection_mode,
          manual_main_cpr_id, ignored_cpr_ids_json, workflow_status, board_position
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(song_id) DO UPDATE SET
          virtual_title = excluded.virtual_title,
          aliases_json = excluded.aliases_json,
          app_note = excluded.app_note,
          preview_selection_mode = excluded.preview_selection_mode,
          manual_main_preview_id = excluded.manual_main_preview_id,
          ignored_preview_ids_json = excluded.ignored_preview_ids_json,
          updated_at = excluded.updated_at,
          collaborator_ids_json = excluded.collaborator_ids_json,
          is_ignored = excluded.is_ignored,
          cpr_selection_mode = excluded.cpr_selection_mode,
          manual_main_cpr_id = excluded.manual_main_cpr_id,
          ignored_cpr_ids_json = excluded.ignored_cpr_ids_json,
          workflow_status = excluded.workflow_status,
          board_position = excluded.board_position;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, item.songID, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 2, value: item.virtualTitle)
        sqlite3_bind_text(statement, 3, aliasesJSON, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 4, value: item.appNote)
        sqlite3_bind_text(statement, 5, item.previewSelectionMode.rawValue, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 6, value: item.manualMainPreviewID)
        sqlite3_bind_text(statement, 7, ignoredPreviewJSON, -1, SQLiteStatement.transient)
        sqlite3_bind_text(statement, 8, updatedText, -1, SQLiteStatement.transient)
        sqlite3_bind_text(statement, 9, collaboratorJSON, -1, SQLiteStatement.transient)
        sqlite3_bind_int(statement, 10, item.isIgnored ? 1 : 0)
        sqlite3_bind_text(statement, 11, item.cprSelectionMode.rawValue, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 12, value: item.manualMainCPRID)
        sqlite3_bind_text(statement, 13, ignoredCPRJSON, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 14, value: item.workflowStatus?.rawValue)
        if let boardPosition = item.boardPosition {
            sqlite3_bind_double(statement, 15, boardPosition)
        } else {
            sqlite3_bind_null(statement, 15)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    // MARK: - Repair (explicit, user-initiated only)

    private static let rawRowColumns = [
        "song_id", "virtual_title", "aliases_json", "app_note", "preview_selection_mode",
        "manual_main_preview_id", "ignored_preview_ids_json", "updated_at",
        "collaborator_ids_json", "is_ignored", "cpr_selection_mode",
        "manual_main_cpr_id", "ignored_cpr_ids_json", "workflow_status", "board_position",
    ]

    private static let listColumns: [(column: SongUserMetadataListColumn, name: String)] = [
        (.aliases, "aliases_json"),
        (.ignoredPreviews, "ignored_preview_ids_json"),
        (.collaborators, "collaborator_ids_json"),
        (.hiddenProjectVersions, "ignored_cpr_ids_json"),
    ]

    /// Salvages one corrupt row in a single transaction: the raw row goes to
    /// `song_metadata_repair_backup` first (verified), then only the list
    /// columns that no longer decode are reset to `[]`. Title, note, workflow
    /// status, selection modes, manual picks and the hidden flag are untouched,
    /// and no status-history transition is recorded.
    public func repairCorruptRow(songID: String) throws -> SongUserMetadataRowRepair? {
        try database.withConnection { db in
            guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            do {
                let repair = try repairCorruptRowLocked(songID: songID, db: db)
                guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                    throw StoreError.exec(SQLiteStatement.errorMessage(db))
                }
                return repair
            } catch {
                _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw error
            }
        }
    }

    private func repairCorruptRowLocked(songID: String, db: OpaquePointer) throws -> SongUserMetadataRowRepair? {
        guard let raw = try rawRow(songID: songID, db: db) else { return nil }
        let cleared = Self.listColumns.filter { entry in
            let text = (raw[entry.name] as? String) ?? "[]"
            return (try? decoder.decode([String].self, from: Data(text.utf8))) == nil
        }
        guard !cleared.isEmpty else { return nil }

        let rowData = try JSONSerialization.data(withJSONObject: raw, options: [.sortedKeys])
        guard let rowJSON = String(data: rowData, encoding: .utf8) else {
            throw StoreError.encode("utf8")
        }
        var insert: OpaquePointer?
        defer { sqlite3_finalize(insert) }
        let insertSQL = "INSERT INTO song_metadata_repair_backup (song_id, backed_up_at, row_json) VALUES (?, ?, ?);"
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insert, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(insert, 1, songID, -1, SQLiteStatement.transient)
        sqlite3_bind_text(insert, 2, ISO8601DateFormatter().string(from: Date()), -1, SQLiteStatement.transient)
        sqlite3_bind_text(insert, 3, rowJSON, -1, SQLiteStatement.transient)
        guard sqlite3_step(insert) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }

        let assignments = cleared.map { "\($0.name) = '[]'" }.joined(separator: ", ")
        var update: OpaquePointer?
        defer { sqlite3_finalize(update) }
        let updateSQL = "UPDATE song_metadata SET \(assignments) WHERE song_id = ?;"
        guard sqlite3_prepare_v2(db, updateSQL, -1, &update, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(update, 1, songID, -1, SQLiteStatement.transient)
        guard sqlite3_step(update) == SQLITE_DONE, sqlite3_changes(db) == 1 else {
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
        return SongUserMetadataRowRepair(songID: songID, clearedLists: cleared.map(\.column))
    }

    /// Raw backups written by `repairCorruptRow`, oldest first (JSON objects
    /// keyed by column name; SQL NULL is JSON null).
    public func repairBackups(forSongID songID: String) throws -> [String] {
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "SELECT row_json FROM song_metadata_repair_backup WHERE song_id = ? ORDER BY id ASC;"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            sqlite3_bind_text(statement, 1, songID, -1, SQLiteStatement.transient)
            var result: [String] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_ROW:
                    result.append(SQLiteStatement.text(statement, column: 0) ?? "")
                case SQLITE_DONE:
                    return result
                default:
                    throw StoreError.step(SQLiteStatement.errorMessage(db))
                }
            }
        }
    }

    private func rawRow(songID: String, db: OpaquePointer) throws -> [String: Any]? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT \(Self.rawRowColumns.joined(separator: ", ")) FROM song_metadata WHERE song_id = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, songID, -1, SQLiteStatement.transient)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return nil
        default:
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
        var row: [String: Any] = [:]
        for (index, name) in Self.rawRowColumns.enumerated() {
            row[name] = optionalText(statement, column: Int32(index)) ?? NSNull()
        }
        return row
    }

    /// Recorded workflow status transitions for one song, oldest first.
    public func statusHistory(forSongID songID: String) throws -> [WorkflowStatusChange] {
        try loadStatusHistory(songID: songID)
    }

    /// All recorded workflow status transitions, oldest first.
    public func loadAllStatusHistory() throws -> [WorkflowStatusChange] {
        try loadStatusHistory(songID: nil)
    }

    private func loadStatusHistory(songID: String?) throws -> [WorkflowStatusChange] {
        try database.withConnection { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            var sql = "SELECT song_id, from_status, to_status, changed_at FROM song_status_history"
            if songID != nil { sql += " WHERE song_id = ?" }
            sql += " ORDER BY changed_at ASC, id ASC;"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw StoreError.prepare(SQLiteStatement.errorMessage(db))
            }
            if let songID {
                sqlite3_bind_text(statement, 1, songID, -1, SQLiteStatement.transient)
            }
            let formatter = ISO8601DateFormatter()
            var result: [WorkflowStatusChange] = []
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
                guard let idCString = sqlite3_column_text(statement, 0) else { continue }
                let changedText = SQLiteStatement.text(statement, column: 3) ?? ""
                result.append(
                    WorkflowStatusChange(
                        songID: String(cString: idCString),
                        fromStatus: optionalText(statement, column: 1).flatMap(ProjectWorkflowStatus.init(rawValue:)),
                        toStatus: optionalText(statement, column: 2).flatMap(ProjectWorkflowStatus.init(rawValue:)),
                        changedAt: FastISO8601.date(from: changedText, fallback: formatter) ?? Date()
                    )
                )
            }
        }
    }

    /// True when a stored row exists for `songID` but its JSON columns no longer
    /// decode (the same per-row tolerance as `loadAllWithReport`). Missing rows
    /// (new songs) are not corrupt. Single-row SELECT only.
    private func isStoredRowCorrupt(songID: String, db: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        SELECT aliases_json, ignored_preview_ids_json, collaborator_ids_json, ignored_cpr_ids_json
        FROM song_metadata WHERE song_id = ?;
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, songID, -1, SQLiteStatement.transient)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return false
        default:
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
        let aliasesJSON = SQLiteStatement.text(statement, column: 0) ?? "[]"
        let ignoredPreviewJSON = SQLiteStatement.text(statement, column: 1) ?? "[]"
        let collaboratorJSON = SQLiteStatement.text(statement, column: 2) ?? "[]"
        let ignoredCPRJSON = SQLiteStatement.text(statement, column: 3) ?? "[]"
        do {
            _ = try decoder.decode([String].self, from: Data(aliasesJSON.utf8))
            _ = try decoder.decode([String].self, from: Data(ignoredPreviewJSON.utf8))
            _ = try decoder.decode([String].self, from: Data(collaboratorJSON.utf8))
            _ = try decoder.decode([String].self, from: Data(ignoredCPRJSON.utf8))
        } catch {
            return true
        }
        return false
    }

    private func storedWorkflowStatus(for songID: String, db: OpaquePointer) throws -> ProjectWorkflowStatus? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = "SELECT workflow_status FROM song_metadata WHERE song_id = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, songID, -1, SQLiteStatement.transient)
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            return optionalText(statement, column: 0).flatMap(ProjectWorkflowStatus.init(rawValue:))
        case SQLITE_DONE:
            return nil
        default:
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    private func insertStatusChange(
        _ change: WorkflowStatusChange,
        formatter: ISO8601DateFormatter,
        db: OpaquePointer
    ) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        let sql = """
        INSERT INTO song_status_history (song_id, from_status, to_status, changed_at)
        VALUES (?, ?, ?, ?);
        """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        sqlite3_bind_text(statement, 1, change.songID, -1, SQLiteStatement.transient)
        bindOptionalText(statement, index: 2, value: change.fromStatus?.rawValue)
        bindOptionalText(statement, index: 3, value: change.toStatus?.rawValue)
        sqlite3_bind_text(statement, 4, formatter.string(from: change.changedAt), -1, SQLiteStatement.transient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw StoreError.step(SQLiteStatement.errorMessage(db))
        }
    }

    private func prepareDatabase() throws {
        try database.withConnection { db in
            let sql = """
            CREATE TABLE IF NOT EXISTS song_metadata (
              song_id TEXT PRIMARY KEY,
              virtual_title TEXT,
              aliases_json TEXT NOT NULL DEFAULT '[]',
              app_note TEXT,
              preview_selection_mode TEXT NOT NULL DEFAULT 'auto',
              manual_main_preview_id TEXT,
              ignored_preview_ids_json TEXT NOT NULL DEFAULT '[]',
              updated_at TEXT NOT NULL,
              collaborator_ids_json TEXT NOT NULL DEFAULT '[]',
              is_ignored INTEGER NOT NULL DEFAULT 0,
              cpr_selection_mode TEXT NOT NULL DEFAULT 'auto',
              manual_main_cpr_id TEXT,
              ignored_cpr_ids_json TEXT NOT NULL DEFAULT '[]',
              workflow_status TEXT,
              board_position REAL
            );
            """
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            let historySQL = """
            CREATE TABLE IF NOT EXISTS song_status_history (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              song_id TEXT NOT NULL,
              from_status TEXT,
              to_status TEXT,
              changed_at TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_song_status_history_song_id
              ON song_status_history(song_id);
            """
            guard sqlite3_exec(db, historySQL, nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            // Raw copies of rows taken before an explicit repair reset any of
            // their list columns. Never read by the app; kept for recovery.
            let repairBackupSQL = """
            CREATE TABLE IF NOT EXISTS song_metadata_repair_backup (
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              song_id TEXT NOT NULL,
              backed_up_at TEXT NOT NULL,
              row_json TEXT NOT NULL
            );
            """
            guard sqlite3_exec(db, repairBackupSQL, nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
            try migrateLegacyColumns(db)
        }
    }

    private func migrateLegacyColumns(_ db: OpaquePointer) throws {
        let migrations: [(column: String, ddl: String)] = [
            ("collaborator_ids_json", "ALTER TABLE song_metadata ADD COLUMN collaborator_ids_json TEXT NOT NULL DEFAULT '[]';"),
            ("is_ignored", "ALTER TABLE song_metadata ADD COLUMN is_ignored INTEGER NOT NULL DEFAULT 0;"),
            ("cpr_selection_mode", "ALTER TABLE song_metadata ADD COLUMN cpr_selection_mode TEXT NOT NULL DEFAULT 'auto';"),
            ("manual_main_cpr_id", "ALTER TABLE song_metadata ADD COLUMN manual_main_cpr_id TEXT;"),
            ("ignored_cpr_ids_json", "ALTER TABLE song_metadata ADD COLUMN ignored_cpr_ids_json TEXT NOT NULL DEFAULT '[]';"),
            ("workflow_status", "ALTER TABLE song_metadata ADD COLUMN workflow_status TEXT;"),
            ("board_position", "ALTER TABLE song_metadata ADD COLUMN board_position REAL;"),
        ]
        for migration in migrations {
            if try columnExists(migration.column, db: db) { continue }
            guard sqlite3_exec(db, migration.ddl, nil, nil, nil) == SQLITE_OK else {
                throw StoreError.exec(SQLiteStatement.errorMessage(db))
            }
        }
    }

    private func columnExists(_ name: String, db: OpaquePointer) throws -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(song_metadata);", -1, &statement, nil) == SQLITE_OK else {
            throw StoreError.prepare(SQLiteStatement.errorMessage(db))
        }
        while true {
            let stepResult = sqlite3_step(statement)
            switch stepResult {
            case SQLITE_ROW:
                break
            case SQLITE_DONE:
                return false
            default:
                throw StoreError.step(SQLiteStatement.errorMessage(db))
            }
            guard let cString = sqlite3_column_text(statement, 1) else { continue }
            if String(cString: cString) == name { return true }
        }
    }



    private func optionalText(_ statement: OpaquePointer?, column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return SQLiteStatement.text(statement, column: column)
    }

    private func bindOptionalText(_ statement: OpaquePointer?, index: Int32, value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, SQLiteStatement.transient)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    public typealias StoreError = SQLiteArchiveIndexStore.StoreError
}
