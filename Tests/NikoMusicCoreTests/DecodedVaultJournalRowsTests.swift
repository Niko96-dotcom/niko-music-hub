import CoreTestSupport
import Foundation
import SQLite3
import XCTest
@testable import NikoMusicCore

/// The reads that reuse decoded rows must always give what the plain reads give.
final class DecodedVaultJournalRowsTests: XCTestCase {
    private var root: URL!
    private var databaseURL: URL { root.appendingPathComponent("vault.sqlite") }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("decoded-journal-rows-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReusedReadsFollowEveryWriteLikeThePlainReads() throws {
        // The writer has its own connection, as another app instance would.
        let store = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        let writer = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        var transfers = DecodedVaultJournalRows<VaultTransferRecord>()
        var restores = DecodedVaultJournalRows<VaultRestoreRecord>()
        func check(_ step: String, transferCount: Int, restoreCount: Int) throws {
            for read in ["first", "repeated"] {
                let reusedTransfers = try store.allTransferRecords(reusing: &transfers)
                let reusedRestores = try store.recoverableRestoreRecords(reusing: &restores)
                XCTAssertEqual(reusedTransfers, try store.allTransferRecords(), "\(step), \(read)")
                XCTAssertEqual(reusedRestores, try store.recoverableRestoreRecords(), "\(step), \(read)")
                XCTAssertEqual(reusedTransfers.count, transferCount, "\(step), \(read)")
                XCTAssertEqual(reusedRestores.count, restoreCount, "\(step), \(read)")
            }
        }
        try check("empty", transferCount: 0, restoreCount: 0)

        var verified = makeTransfer(state: .archiveVerified, updatedAt: 100)
        let copying = makeTransfer(state: .copyingToArchiveStaging, updatedAt: 200)
        try writer.save(verified)
        try writer.save(copying)
        try check("two transfers", transferCount: 2, restoreCount: 0)

        // A newer date moves the row to the front of the read.
        verified.updatedAt = Date(timeIntervalSince1970: 300)
        try writer.save(verified)
        try check("new date", transferCount: 2, restoreCount: 0)

        // The supplement changes the blob and leaves the plain columns alone.
        let manifest = try XCTUnwrap(verified.manifest)
        _ = try writer.compareAndSetProjectionSupplement(
            VaultProjectionSupplement(
                rootAllocatedByteCount: 1, rootExtendedAttributeBytes: 2,
                entries: manifest.entries.map {
                    .init(relativePath: $0.relativePath, allocatedByteCount: 3, extendedAttributeBytes: 4)
                }
            ),
            transferID: verified.id, expectedManifest: manifest,
            expectedDestinationURL: verified.destinationURL, expectedState: verified.state
        )
        try check("supplement", transferCount: 2, restoreCount: 0)
        XCTAssertNotNil(try store.allTransferRecords(reusing: &transfers).first?.projectionSupplement)

        var restore = makeRestore(manifest)
        try writer.saveRestore(restore)
        try writer.saveRestore(makeRestore(manifest))
        try check("two restores", transferCount: 2, restoreCount: 2)
        restore.completedAt = Date(timeIntervalSince1970: 400)
        try writer.saveRestore(restore)
        try check("restore completed", transferCount: 2, restoreCount: 1)
    }

    /// An unreadable row still fails the read, also when the row held a
    /// readable record before, and the next good read is complete again.
    func testReusedReadFailsOnAnUnreadableRowAndRecovers() throws {
        let store = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        var transfers = DecodedVaultJournalRows<VaultTransferRecord>()
        let first = makeTransfer(state: .archiveVerified, updatedAt: 100)
        let second = makeTransfer(state: .archiveVerified, updatedAt: 200)
        try store.save(first)
        try store.save(second)
        XCTAssertEqual(try store.allTransferRecords(reusing: &transfers), [second, first])

        for blob in ["X'6E6F742D6A736F6E'", "X''"] {
            try execute("UPDATE vault_transfers SET record=\(blob) WHERE id='\(second.id.uuidString)';")
            XCTAssertThrowsError(try store.allTransferRecords(reusing: &transfers), blob) { error in
                guard case SQLiteArchiveDatabase.StoreError.decode = error else {
                    return XCTFail("expected StoreError.decode, got \(error)")
                }
            }
        }
        try store.save(second)
        XCTAssertEqual(try store.allTransferRecords(reusing: &transfers), [second, first])
    }

    /// The plain restore read decodes completed rows too before it drops them,
    /// so an unreadable completed row must fail both reads.
    func testReusedRestoreReadFailsOnAnUnreadableCompletedRowLikeThePlainRead() throws {
        let store = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        var restores = DecodedVaultJournalRows<VaultRestoreRecord>()
        let manifest = try XCTUnwrap(makeTransfer(state: .archiveVerified, updatedAt: 100).manifest)
        let open = makeRestore(manifest)
        var completed = makeRestore(manifest)
        completed.completedAt = Date(timeIntervalSince1970: 200)
        try store.saveRestore(open)
        try store.saveRestore(completed)
        XCTAssertEqual(try store.recoverableRestoreRecords(reusing: &restores), [open])

        try execute("UPDATE vault_restores SET record=X'7B' WHERE id='\(completed.id.uuidString)';")
        for read in [
            { try store.recoverableRestoreRecords() },
            { try store.recoverableRestoreRecords(reusing: &restores) }
        ] {
            XCTAssertThrowsError(try read()) { error in
                guard case SQLiteArchiveDatabase.StoreError.decode = error else {
                    return XCTFail("expected StoreError.decode, got \(error)")
                }
            }
        }
    }

    func testReusedReadsFailClosedOnMidIterationStepError() throws {
        var store = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        var transfers = DecodedVaultJournalRows<VaultTransferRecord>()
        for updatedAt in [100, 200] { try store.save(makeTransfer(state: .archiveVerified, updatedAt: updatedAt)) }
        XCTAssertEqual(try store.allTransferRecords(reusing: &transfers).count, 2)

        let steps = StepCounter()
        store.stepForTesting = { statement in steps.next() == 2 ? SQLITE_BUSY : sqlite3_step(statement) }
        XCTAssertThrowsError(try store.allTransferRecords(reusing: &transfers)) { error in
            guard case SQLiteArchiveDatabase.StoreError.step = error else {
                return XCTFail("expected StoreError.step, got \(error)")
            }
        }
    }

    /// An unchanged row gives the same manifest storage, so it was not decoded
    /// again, and comparing two polls does not walk its entries.
    func testUnchangedRowIsNotDecodedAgain() throws {
        let store = try SQLiteVaultTransferStore(databaseURL: databaseURL)
        var transfers = DecodedVaultJournalRows<VaultTransferRecord>()
        var changing = makeTransfer(state: .copyingToArchiveStaging, updatedAt: 200)
        try store.save(makeTransfer(state: .archiveVerified, updatedAt: 100))
        try store.save(changing)
        func entryStorage() throws -> [UnsafePointer<VaultManifest.Entry>?] {
            try store.allTransferRecords(reusing: &transfers).map { record in
                try XCTUnwrap(record.manifest).entries.withUnsafeBufferPointer(\.baseAddress)
            }
        }

        let before = try entryStorage()
        XCTAssertEqual(try entryStorage(), before)
        changing.completedBytes = 5
        try store.save(changing)
        let after = try entryStorage()
        XCTAssertNotEqual(after[0], before[0], "the changed row")
        XCTAssertEqual(after[1], before[1], "the unchanged row")
    }

    // MARK: - Support

    private func makeTransfer(state: VaultTransferState, updatedAt: Int) -> VaultTransferRecord {
        let id = UUID()
        var record = VaultTransferRecord(
            id: id,
            projectID: ProjectID(),
            sourceURL: root.appendingPathComponent("active/\(id.uuidString)"),
            stagingURL: root.appendingPathComponent("archive/.niko-staging/\(id.uuidString)"),
            destinationURL: root.appendingPathComponent("archive/generations/\(id.uuidString)"),
            state: state,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        record.updatedAt = Date(timeIntervalSince1970: TimeInterval(updatedAt))
        let manifest = VaultManifest(createdAt: Date(timeIntervalSince1970: 50), entries: ["a.wav", "b.wav"].map {
            .init(
                relativePath: $0, type: .regularFile, byteCount: 1,
                modifiedAt: Date(timeIntervalSince1970: 10), sha256: String(repeating: "a", count: 64)
            )
        })
        record.manifestID = manifest.id
        record.manifest = manifest
        return record
    }

    private func makeRestore(_ manifest: VaultManifest) -> VaultRestoreRecord {
        let id = UUID()
        return VaultRestoreRecord(
            projectID: ProjectID(),
            archiveGenerationURL: root.appendingPathComponent("archive/generations/\(id.uuidString)"),
            stagingURL: root.appendingPathComponent("active/.niko-staging/\(id.uuidString)"),
            destinationURL: root.appendingPathComponent("active/\(id.uuidString)"),
            manifest: manifest,
            createdAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func execute(_ sql: String) throws {
        try SQLiteArchiveDatabase(databaseURL: databaseURL).withConnection { db in
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
    }
}

private final class StepCounter: @unchecked Sendable {
    private var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}
