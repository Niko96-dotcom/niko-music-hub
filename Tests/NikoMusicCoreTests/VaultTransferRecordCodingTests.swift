import Foundation
import XCTest
@testable import NikoMusicCore

/// Pins the journal JSON of a transfer row (keys sorted: the store's default
/// encoder orders keys by hash), so the encoder can change shape (hand-written
/// or synthesized) without changing a key or a value that SQLite stores.
final class VaultTransferRecordCodingTests: XCTestCase {
    func testMinimalRecordEncodesTheSameJSONAndRoundTrips() throws {
        let record = minimalRecord()

        let json = try encodedJSON(record)

        XCTAssertEqual(json, Self.minimalJSON)
        XCTAssertEqual(try JSONDecoder().decode(VaultTransferRecord.self, from: Data(json.utf8)), record)
    }

    func testFullRecordEncodesTheSameJSONAndRoundTrips() throws {
        var record = minimalRecord()
        record.manifestID = UUID(uuidString: "33333333-3333-3333-3333-333333333333")
        try record.apply(.advance(to: .archiveEligible))
        record.completedBytes = 7
        record.totalBytes = 9
        record.retryCount = 2
        record.nextRetryAt = Date(timeIntervalSince1970: 300)
        record.updatedAt = Date(timeIntervalSince1970: 200)
        record.error = VaultTransferError(origin: .archiveEligible, reason: .providerOffline, message: "offline")
        record.durability = .syncedToProvider
        record.supersededBy = UUID(uuidString: "44444444-4444-4444-4444-444444444444")
        record.preservedActiveCopies = [URL(fileURLWithPath: "/fixture/Active/Kept")]
        record.preservedArchiveCopies = [URL(fileURLWithPath: "/fixture/Archive/Kept")]

        let json = try encodedJSON(record)

        XCTAssertEqual(json, Self.fullJSON)
        XCTAssertEqual(try JSONDecoder().decode(VaultTransferRecord.self, from: Data(json.utf8)), record)
    }

    func testRowWrittenByTheHandWrittenEncoderStillDecodes() throws {
        let decoded = try JSONDecoder().decode(VaultTransferRecord.self, from: Data(Self.fullJSON.utf8))

        XCTAssertEqual(decoded.state, .archiveEligible)
        XCTAssertEqual(decoded.durability, .syncedToProvider)
        XCTAssertEqual(decoded.preservedArchiveCopies, [URL(fileURLWithPath: "/fixture/Archive/Kept")])
        XCTAssertNil(decoded.manifest)
    }

    /// A 1.9.1 build saved allocation evidence beside an older manifest under
    /// `projectionSupplement`. The key is gone; a row that carries it must
    /// still decode, as the same transfer or restore.
    func testRowsThatCarryTheRemovedProjectionSupplementStillDecode() throws {
        let supplement = #""projectionSupplement":{"entries":[{"allocatedByteCount":4096,"extendedAttributeBytes":0,"relativePath":"Song.cpr"}],"rootAllocatedByteCount":0,"rootExtendedAttributeBytes":0},"#
        let transferJSON = Self.fullJSON.replacingOccurrences(of: #""retryCount":2,"#, with: supplement + #""retryCount":2,"#)
        XCTAssertTrue(transferJSON.contains("projectionSupplement"))

        let transfer = try JSONDecoder().decode(VaultTransferRecord.self, from: Data(transferJSON.utf8))

        XCTAssertEqual(transfer, try JSONDecoder().decode(VaultTransferRecord.self, from: Data(Self.fullJSON.utf8)))
        XCTAssertFalse(try encodedJSON(transfer).contains("projectionSupplement"))

        var restore = VaultRestoreRecord(
            projectID: transfer.projectID,
            archiveGenerationURL: transfer.destinationURL,
            stagingURL: URL(fileURLWithPath: "/fixture/Active/.niko-staging/restore"),
            destinationURL: transfer.sourceURL,
            manifest: VaultManifest(entries: [
                .init(relativePath: "Song.cpr", type: .regularFile, byteCount: 3, modifiedAt: .distantPast, sha256: "abc"),
            ]),
            archiveTransferID: transfer.id,
            archiveTransferState: .archiveVerified
        )
        restore.failureReason = .legacyProjectionEvidenceUnavailable
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let restoreJSON = try XCTUnwrap(String(data: encoder.encode(restore), encoding: .utf8))
            .replacingOccurrences(of: #""projectID":"#, with: supplement + #""projectID":"#)
        XCTAssertTrue(restoreJSON.contains("projectionSupplement"))

        let decodedRestore = try JSONDecoder().decode(VaultRestoreRecord.self, from: Data(restoreJSON.utf8))

        XCTAssertEqual(decodedRestore, restore)
        XCTAssertEqual(decodedRestore.failureReason, .legacyProjectionEvidenceUnavailable)
    }

    private func minimalRecord() -> VaultTransferRecord {
        VaultTransferRecord(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            projectID: ProjectID(rawValue: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!),
            sourceURL: URL(fileURLWithPath: "/fixture/Active/Song"),
            stagingURL: URL(fileURLWithPath: "/fixture/Archive/.staging/Song"),
            destinationURL: URL(fileURLWithPath: "/fixture/Archive/generations/Song"),
            createdAt: Date(timeIntervalSince1970: 100)
        )
    }

    private func encodedJSON(_ record: VaultTransferRecord) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(record), as: UTF8.self)
    }

    private static let minimalJSON = #"{"completedBytes":0,"createdAt":-978307100,"destinationURL":"file:\/\/\/fixture\/Archive\/generations\/Song","id":"11111111-1111-1111-1111-111111111111","projectID":{"rawValue":"22222222-2222-2222-2222-222222222222"},"retryCount":0,"sourceURL":"file:\/\/\/fixture\/Active\/Song","stagingURL":"file:\/\/\/fixture\/Archive\/.staging\/Song","state":"activeLocal","totalBytes":0,"updatedAt":-978307100}"#
    private static let fullJSON = #"{"completedBytes":7,"createdAt":-978307100,"destinationURL":"file:\/\/\/fixture\/Archive\/generations\/Song","durability":"syncedToProvider","error":{"message":"offline","origin":"archiveEligible","reason":"providerOffline"},"id":"11111111-1111-1111-1111-111111111111","manifestID":"33333333-3333-3333-3333-333333333333","nextRetryAt":-978306900,"preservedActiveCopies":["file:\/\/\/fixture\/Active\/Kept"],"preservedArchiveCopies":["file:\/\/\/fixture\/Archive\/Kept"],"projectID":{"rawValue":"22222222-2222-2222-2222-222222222222"},"retryCount":2,"sourceURL":"file:\/\/\/fixture\/Active\/Song","stagingURL":"file:\/\/\/fixture\/Archive\/.staging\/Song","state":"archiveEligible","supersededBy":"44444444-4444-4444-4444-444444444444","totalBytes":9,"updatedAt":-978307000}"#
}
