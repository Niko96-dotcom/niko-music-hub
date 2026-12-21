import Foundation
@testable import NikoMusicCore
import SQLite3
import XCTest

final class SQLiteArchiveIndexStoreTests: XCTestCase {
    func testSaveLoadRoundtrip() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Song A", isDirectory: true),
            originalFolderName: "Song A",
            displayTitle: "Song A"
        )
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive/active"],
            songs: [song],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try store.save(snapshot)
        let loaded = try XCTUnwrap(try store.loadLatest())
        XCTAssertEqual(loaded, snapshot)
    }

    func testLargeCatalogSavesTheSerialEncodingInOrderAndRoundTrips() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        // Far past the parallel threshold, with whole-second dates (the index stores whole seconds).
        let songs = (0..<400).map { index -> Song in
            let folder = URL(fileURLWithPath: "/tmp/Parallel Save \(index)", isDirectory: true)
            let version = ProjectVersion(
                filePath: folder.appendingPathComponent("Song \(index).cpr"), fileName: "Song \(index).cpr",
                modifiedAt: base.addingTimeInterval(Double(index) * 3_600), detectedVersionNumber: index % 5)
            return Song(folderPath: folder, originalFolderName: "Parallel Save \(index)", displayTitle: "Parallel Save \(index)",
                        projectVersions: [version], latestCPR: version, aliases: index % 7 == 0 ? ["alias \(index)"] : [])
        }
        let snapshot = ArchiveIndexSnapshot(roots: ["/archive"], songs: songs, scannedAt: base)
        try store.save(snapshot)
        XCTAssertEqual(try XCTUnwrap(try store.loadLatest()), snapshot)

        // The stored rows are byte-for-byte what one serial encoder writes, in catalog order.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let expected = try songs.map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(databaseURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "SELECT song_json FROM archive_snapshot_song ORDER BY position ASC;", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var stored: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            stored.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        XCTAssertEqual(stored, expected)
    }

    func testLoadLatestWhenEmptyReturnsNil() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        XCTAssertNil(try store.loadLatest())
    }

    func testMalformedSnapshotJSONThrows() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let snapshot = ArchiveIndexSnapshot(roots: ["/archive"], songs: [], scannedAt: Date(timeIntervalSince1970: 1))
        try store.save(snapshot)
        try executeSQL("UPDATE archive_snapshot_meta SET roots_json = '{not-json}' WHERE id = 1;", databaseURL: databaseURL)

        XCTAssertThrowsError(try store.loadLatest())
    }

    func testMalformedSongRowJSONThrows() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Song A", isDirectory: true),
            originalFolderName: "Song A",
            displayTitle: "Song A"
        )
        try store.save(ArchiveIndexSnapshot(roots: ["/archive"], songs: [song], scannedAt: Date(timeIntervalSince1970: 1)))
        try executeSQL("UPDATE archive_snapshot_song SET song_json = '{not-json}';", databaseURL: databaseURL)

        XCTAssertThrowsError(try store.loadLatest())
    }

    func testSavePreservesSongOrderAndDropsRemovedSongs() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        func song(_ title: String) -> Song {
            Song(
                folderPath: URL(fileURLWithPath: "/tmp/\(title)", isDirectory: true),
                originalFolderName: title,
                displayTitle: title
            )
        }
        let first = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [song("Zebra"), song("Apple"), song("Mango")],
            scannedAt: Date(timeIntervalSince1970: 1)
        )
        try store.save(first)
        XCTAssertEqual(try store.loadLatest(), first)

        let second = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [song("Mango"), song("Apple")],
            scannedAt: Date(timeIntervalSince1970: 2)
        )
        try store.save(second)
        XCTAssertEqual(try store.loadLatest(), second)
    }

    /// The load reads the rows in table order and sorts them itself. The reference is SQLite's own `ORDER BY`,
    /// also where positions are equal, which only a damaged or hand-edited database holds.
    func testLoadOrderEqualsSQLiteOrderByAlsoForEqualPositions() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let songs = (0..<300).map { index in
            Song(folderPath: URL(fileURLWithPath: "/tmp/Order \(index)", isDirectory: true),
                 originalFolderName: "Order \(index)", displayTitle: "Order \(index)", appNote: String(repeating: "n", count: index * 7))
        }
        let snapshot = { (songs: [Song]) in
            ArchiveIndexSnapshot(roots: ["/archive"], songs: songs, scannedAt: Date(timeIntervalSince1970: 1))
        }
        try SQLiteArchiveIndexStore(databaseURL: databaseURL).save(snapshot(songs))
        // Table order (insertion) and position order now differ.
        try SQLiteArchiveIndexStore(databaseURL: databaseURL).save(snapshot(songs.reversed()))
        XCTAssertEqual(try SQLiteArchiveIndexStore(databaseURL: databaseURL).loadLatest()?.songs, songs.reversed())

        for ties in ["position / 7", "position % 5", "-position / 40", "3"] {
            try executeSQL("UPDATE archive_snapshot_song SET position = \(ties);", databaseURL: databaseURL)
            let expected = try strings("SELECT song_id FROM archive_snapshot_song ORDER BY position ASC;", databaseURL: databaseURL)
            XCTAssertEqual(try SQLiteArchiveIndexStore(databaseURL: databaseURL).loadLatest()?.songs.map(\.id), expected, ties)
        }
    }

    func testDamagedUTF8InARowLoadsWithReplacementCharacters() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        let song = Song(folderPath: URL(fileURLWithPath: "/tmp/Song A", isDirectory: true),
                        originalFolderName: "Song A", displayTitle: "Song A", appNote: "before MARK after")
        try store.save(ArchiveIndexSnapshot(roots: ["/archive"], songs: [song], scannedAt: Date(timeIntervalSince1970: 1)))
        try executeSQL("UPDATE archive_snapshot_song SET song_json = replace(song_json, 'MARK', CAST(x'FF' AS TEXT));", databaseURL: databaseURL)

        XCTAssertEqual(try store.loadLatest()?.songs.map(\.appNote), ["before \u{FFFD} after"])
    }

    // MARK: - Exact file times (`StoredSongRow`)

    private func songWithFileTimes(_ name: String = "Exact", offset: Double) -> Song {
        let folder = URL(fileURLWithPath: "/tmp/\(name)", isDirectory: true)
        let time = { (step: Double) in Date(timeIntervalSinceReferenceDate: 722_000_000 + step * 3_600 + offset * step) }
        let versions = [2.0, 1.0].map { step in
            ProjectVersion(filePath: folder.appendingPathComponent("v\(Int(step)).cpr"), fileName: "v\(Int(step)).cpr", modifiedAt: time(step))
        }
        var previews = [3.0, 4.0, 5.0].map { step in
            PreviewCandidate(filePath: folder.appendingPathComponent("\(step).wav"), fileName: "\(step).wav", folderRole: .mixdown,
                             modifiedAt: time(step), detectedRole: .mainMix, durationSeconds: 1.0 / 3)
        }
        previews[1].namedDeliveryModifiedAt = time(6)
        return Song(folderPath: folder, originalFolderName: name, displayTitle: name, projectVersions: versions,
                    previewCandidates: previews, latestCPR: versions[0])
    }

    /// What every build before the exact times wrote and reads.
    private func olderBuildJSON(_ song: Song) throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(song), as: UTF8.self)
    }

    private func olderBuildSong(_ json: String) throws -> Song {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Song.self, from: Data(json.utf8))
    }

    func testFractionalFileTimesRoundTripWithoutLoss() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        // Offsets of one part in ten million of a second and less: the resolution of a `Date` this far from 2001.
        let songs = [0.1, 1.0 / 3, 0.000_000_1, 0.999_999_9, -0.7, 0].enumerated().map { songWithFileTimes("Exact \($0.offset)", offset: $0.element) }
            + [Song(folderPath: URL(fileURLWithPath: "/tmp/No files", isDirectory: true), originalFolderName: "No files", displayTitle: "No files")]
        let snapshot = ArchiveIndexSnapshot(roots: ["/archive"], songs: songs, scannedAt: Date(timeIntervalSince1970: 1_700_000_000))
        try store.save(snapshot)
        XCTAssertEqual(try store.loadLatest(), snapshot)

        let rows = try strings("SELECT song_json FROM archive_snapshot_song ORDER BY position ASC;", databaseURL: databaseURL)
        XCTAssertEqual(rows.map { $0.contains("exactFileTimes") }, [true, true, true, true, true, false, false],
                       "whole-second times need no second copy")
    }

    /// An older build on the same database reads exactly what it would have read from its own row.
    func testAnOlderBuildReadsARowWithExactTimesAsItsOwn() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let song = songWithFileTimes(offset: 0.37)
        try SQLiteArchiveIndexStore(databaseURL: databaseURL)
            .save(ArchiveIndexSnapshot(roots: ["/archive"], songs: [song], scannedAt: Date(timeIntervalSince1970: 1)))
        let row = try XCTUnwrap(try strings("SELECT song_json FROM archive_snapshot_song;", databaseURL: databaseURL).first)
        XCTAssertTrue(row.contains("exactFileTimes"))
        XCTAssertEqual(try olderBuildSong(row), try olderBuildSong(olderBuildJSON(song)))
    }

    /// A row an older build wrote has whole-second times only, whatever this build stored for the song before.
    func testARowAnOlderBuildRewroteHasNoStaleExactTimes() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let snapshot = { (song: Song) in
            ArchiveIndexSnapshot(roots: ["/archive"], songs: [song], scannedAt: Date(timeIntervalSince1970: 1))
        }
        try SQLiteArchiveIndexStore(databaseURL: databaseURL).save(snapshot(songWithFileTimes(offset: 0.37)))

        // The upsert of the older build: only a different JSON or position writes the row. The first song keeps the
        // whole seconds of the stored one, so nothing but the missing key tells the rows apart.
        for changed in [songWithFileTimes(offset: 0.38), songWithFileTimes(offset: 0.61)] {
            let json = try olderBuildJSON(changed)
            try executeSQL("""
            INSERT INTO archive_snapshot_song (song_id, song_json, position) VALUES ('\(changed.id)', '\(json)', 0)
            ON CONFLICT(song_id) DO UPDATE SET song_json = excluded.song_json, position = excluded.position
            WHERE archive_snapshot_song.song_json IS NOT excluded.song_json OR archive_snapshot_song.position IS NOT excluded.position;
            """, databaseURL: databaseURL)
            let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
            XCTAssertEqual(try store.loadLatest()?.songs, [try olderBuildSong(json)])
            // This build's next scan makes the row exact again.
            try store.save(snapshot(changed))
            XCTAssertEqual(try SQLiteArchiveIndexStore(databaseURL: databaseURL).loadLatest()?.songs, [changed])
        }
    }

    func testExactTimesThatDoNotFitTheSongAreIgnored() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let song = songWithFileTimes(offset: 0.37)
        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        for value in ["[]", "[1.5]", "[1.5,2,3,4,5,6,7,8,9]", "null", "\"later format\"", "[\"a\"]"] {
            try store.save(ArchiveIndexSnapshot(roots: ["/archive"], songs: [song], scannedAt: Date(timeIntervalSince1970: 1)))
            let json = try olderBuildJSON(song).dropLast() + ",\"exactFileTimes\":\(value)}"
            try executeSQL("UPDATE archive_snapshot_song SET song_json = '\(json)';", databaseURL: databaseURL)
            XCTAssertEqual(try store.loadLatest()?.songs, [try olderBuildSong(olderBuildJSON(song))], value)
        }
    }

    func testLegacySingleBlobSnapshotLoadsAndMigratesOnSave() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-index-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Legacy Song", isDirectory: true),
            originalFolderName: "Legacy Song",
            displayTitle: "Legacy Song"
        )
        let legacy = ArchiveIndexSnapshot(
            roots: ["/archive/active"],
            songs: [song],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let rootsJSON = String(data: try encoder.encode(legacy.roots), encoding: .utf8)!
        let songsJSON = String(data: try encoder.encode(legacy.songs), encoding: .utf8)!
        let scannedText = ISO8601DateFormatter().string(from: legacy.scannedAt)
        try executeSQL(
            """
            CREATE TABLE archive_snapshot (
              id INTEGER PRIMARY KEY CHECK (id = 1),
              roots_json TEXT NOT NULL,
              songs_json TEXT NOT NULL,
              scanned_at TEXT NOT NULL
            );
            INSERT INTO archive_snapshot (id, roots_json, songs_json, scanned_at)
            VALUES (1, '\(rootsJSON)', '\(songsJSON)', '\(scannedText)');
            """,
            databaseURL: databaseURL
        )

        let store = try SQLiteArchiveIndexStore(databaseURL: databaseURL)
        XCTAssertEqual(try store.loadLatest(), legacy)

        try store.save(legacy)
        XCTAssertEqual(try store.loadLatest(), legacy)
        XCTAssertThrowsError(
            try executeSQL("SELECT * FROM archive_snapshot;", databaseURL: databaseURL),
            "legacy blob table must be dropped after the first per-song save"
        )
    }

    func testMatchesCurrentRoots() {
        let snapshot = ArchiveIndexSnapshot(roots: ["/b", "/a"], songs: [], scannedAt: .distantPast)
        XCTAssertTrue(snapshot.matchesCurrentRoots([
            URL(fileURLWithPath: "/a"),
            URL(fileURLWithPath: "/b")
        ]))
        XCTAssertFalse(snapshot.matchesCurrentRoots([
            URL(fileURLWithPath: "/a")
        ]))
    }

    func testJournalModeIsWALAfterOpen() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-database-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        XCTAssertEqual(try database.journalMode().lowercased(), "wal")
    }

    func testConcurrentIndexSaveAndMetadataUpsertDoNotSurfaceBusy() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("archive-database-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }

        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        let metadataStore = try SQLiteSongUserMetadataStore(database: database)

        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Concurrent Song", isDirectory: true),
            originalFolderName: "Concurrent Song",
            displayTitle: "Concurrent Song"
        )
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive/active"],
            songs: [song],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let metadata = SongUserMetadata(
            songID: song.id,
            virtualTitle: "Concurrent",
            aliases: ["alias"],
            appNote: "note"
        )

        let group = DispatchGroup()
        let iterations = 24
        let errors = ConcurrentErrorLog()

        for index in 0..<iterations {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    let nextSnapshot = ArchiveIndexSnapshot(
                        roots: snapshot.roots,
                        songs: snapshot.songs,
                        scannedAt: Date(timeIntervalSince1970: Double(1_700_000_000 + index))
                    )
                    try indexStore.save(nextSnapshot)
                } catch {
                    errors.append(error)
                }
            }

            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    var nextMetadata = metadata
                    nextMetadata.updatedAt = Date(timeIntervalSince1970: Double(1_700_000_100 + index))
                    try metadataStore.upsert(nextMetadata)
                } catch {
                    errors.append(error)
                }
            }
        }

        group.wait()

        let capturedErrors = errors.values
        for error in capturedErrors {
            let description = String(describing: error)
            XCTAssertFalse(description.localizedCaseInsensitiveContains("SQLITE_BUSY"), description)
            XCTAssertFalse(description.localizedCaseInsensitiveContains("database is locked"), description)
        }
        XCTAssertTrue(capturedErrors.isEmpty, "Unexpected persistence errors: \(capturedErrors)")
    }

    /// The first column of every row, in the order the query returns them.
    private func strings(_ sql: String, databaseURL: URL) throws -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK, let db else {
            throw SQLiteTestError.open
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw SQLiteTestError.exec }
        defer { sqlite3_finalize(statement) }
        var values: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            values.append(String(cString: sqlite3_column_text(statement, 0)))
        }
        return values
    }

    private func executeSQL(_ sql: String, databaseURL: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open(databaseURL.path, &db) == SQLITE_OK, let db else {
            throw SQLiteTestError.open
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw SQLiteTestError.exec
        }
    }

    private enum SQLiteTestError: Error {
        case open
        case exec
    }
}

private final class ConcurrentErrorLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [any Error] = []

    func append(_ error: any Error) {
        lock.lock()
        defer { lock.unlock() }
        storage.append(error)
    }

    var values: [any Error] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
