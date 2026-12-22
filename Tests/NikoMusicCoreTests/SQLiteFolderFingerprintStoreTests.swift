import SQLite3
import XCTest
@testable import NikoMusicCore

/// The fingerprints are a cache in the app's database: they survive a relaunch, and losing them only costs a full scan.
final class SQLiteFolderFingerprintStoreTests: XCTestCase {
    private let fm = FileManager.default

    func testARelaunchReusesTheSongsTheSnapshotKeptExactly() throws {
        let root = try makeArchive(songs: 5)
        let databaseURL = root.deletingLastPathComponent().appendingPathComponent("index.sqlite")
        let scanned: ScanResult
        do {
            let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
            let store = SQLiteFolderFingerprintStore(database: database, appBuild: "1")
            XCTAssertEqual(try store.baseline(for: []).fingerprints, [:])
            let first = try MusicArchiveScanner().scan(roots: [root], reusing: settled(try store.baseline(for: [])))
            scanned = first.result
            XCTAssertEqual(first.fingerprints.count, 5)
            try store.save(first.fingerprints, replacing: try store.baseline(for: []))
            try SQLiteArchiveIndexStore(database: database).save(
                ArchiveIndexSnapshot(roots: [root.path], songs: scanned.songs, scannedAt: Date())
            )
        }

        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        let cached = try XCTUnwrap(try SQLiteArchiveIndexStore(database: database).loadLatest()).songs
        let baseline = try SQLiteFolderFingerprintStore(database: database, appBuild: "1").baseline(for: cached)
        let rescan = try MusicArchiveScanner().scan(roots: [root], reusing: baseline)
        XCTAssertEqual(rescan.result, scanned)
        // The files have sub-second times. A snapshot that rounds them holds other songs, and those are read again.
        XCTAssertEqual(rescan.reusedSongCount, cached == scanned.songs ? 5 : 0)

        let updated = try SQLiteFolderFingerprintStore(database: database, appBuild: "2").baseline(for: scanned.songs)
        XCTAssertEqual(try MusicArchiveScanner().scan(roots: [root], reusing: updated).reusedSongCount, 0)
    }

    func testSaveWritesOnlyTheDifferenceAndADroppedTableIsAnEmptyCache() throws {
        let folder = try makeFolder()
        let database = try SQLiteArchiveDatabase(databaseURL: folder.appendingPathComponent("index.sqlite"))
        let store = SQLiteFolderFingerprintStore(database: database, appBuild: "1")
        try store.save(["a": Data([1]), "b": Data([2]), "c": Data([3])], replacing: try store.baseline(for: []))
        let writes = { try database.withConnection { sqlite3_total_changes($0) } }
        let before = try writes()
        let next = ["a": Data([1]), "b": Data([9]), "é": Data([4])]
        try store.save(next, replacing: try store.baseline(for: []))
        XCTAssertEqual(try writes() - before, 3, "one changed, one added, one removed")
        XCTAssertEqual(try store.baseline(for: []).fingerprints, next)
        try store.save(next, replacing: try store.baseline(for: []))
        XCTAssertEqual(try writes() - before, 3)

        try database.withConnection { db in
            XCTAssertEqual(sqlite3_exec(db, "DROP TABLE archive_folder_fingerprint;", nil, nil, nil), SQLITE_OK)
        }
        XCTAssertEqual(try store.baseline(for: []).fingerprints, [:])
    }

    /// The test's files are new, so the scan is made to start later (`RescanBaseline.settlingSeconds`).
    private func settled(_ baseline: RescanBaseline) -> RescanBaseline {
        RescanBaseline(songs: [], fingerprints: baseline.fingerprints, appBuild: "1", startedAt: .now + 60)
    }

    private func makeFolder() throws -> URL {
        let folder = fm.temporaryDirectory.appendingPathComponent("NMH-Fingerprints-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func makeArchive(songs: Int) throws -> URL {
        let root = try makeFolder().appendingPathComponent("Archive", isDirectory: true)
        for index in 0..<songs {
            let folder = root.appendingPathComponent("Song \(index)", isDirectory: true)
            try fm.createDirectory(at: folder.appendingPathComponent("Mixdown"), withIntermediateDirectories: true)
            for name in ["Song \(index).cpr", "Mixdown/Song \(index) mix.wav"] {
                let file = folder.appendingPathComponent(name)
                try TestAudio.silentWAV(sampleRate: 1_000, frames: 31_000).write(to: file)
                try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.123_457 + Double(index))], ofItemAtPath: file.path)
            }
        }
        return root
    }
}
