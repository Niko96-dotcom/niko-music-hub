import NikoMusicCore
import SQLite3
import XCTest

/// D2: a corrupt song-metadata row can be salvaged on an explicit repair.
/// Every column that still decodes is kept; only the undecodable JSON list
/// columns are reset to []. The old raw row is backed up first.
final class SQLiteSongUserMetadataRepairTests: XCTestCase {
    func testRepairClearsEveryBrokenListColumn() throws {
        let (store, databaseURL) = try makeStore()
        try store.upsert(SongUserMetadata(songID: "/tmp/All", virtualTitle: "All", aliases: ["keep"]))
        try executeSQL(
            """
            UPDATE song_metadata SET ignored_preview_ids_json = 'x', collaborator_ids_json = '[1,2]',
              ignored_cpr_ids_json = '{' WHERE song_id = '/tmp/All';
            """,
            databaseURL: databaseURL
        )

        let repair = try XCTUnwrap(try store.repairCorruptRow(songID: "/tmp/All"))

        XCTAssertEqual(repair.clearedLists, [.ignoredPreviews, .collaborators, .hiddenProjectVersions])
        let repaired = try XCTUnwrap(try store.loadAll()["/tmp/All"])
        XCTAssertEqual(repaired.aliases, ["keep"])
        XCTAssertEqual(repaired.virtualTitle, "All")
    }

    // MARK: - Helpers

    private func makeStore() throws -> (SQLiteSongUserMetadataStore, URL) {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("song-metadata-repair-\(UUID().uuidString).sqlite")
        addTeardownBlock { try? FileManager.default.removeItem(at: databaseURL) }
        return (try SQLiteSongUserMetadataStore(databaseURL: databaseURL), databaseURL)
    }

    private func executeSQL(_ sql: String, databaseURL: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK, let db else {
            throw RepairTestError.sqlite
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw RepairTestError.sqlite
        }
    }

    private enum RepairTestError: Error {
        case sqlite
    }
}
