import SQLite3
import XCTest
@testable import NikoMusicCore

/// The fingerprints are a cache in the app's database: they survive a relaunch, and losing them only costs a full scan.
final class SQLiteFolderFingerprintStoreTests: XCTestCase {
    private let fm = FileManager.default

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

    private func makeFolder() throws -> URL {
        let folder = fm.temporaryDirectory.appendingPathComponent("NMH-Fingerprints-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}
