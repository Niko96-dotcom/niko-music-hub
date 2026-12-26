import Darwin
import Foundation
import XCTest
@testable import NikoMusicCore

final class VaultCopySourceStabilityTests: XCTestCase {
    func testSameObservedContentIgnoresOnlyAllocation() {
        let fixedDate = Date(timeIntervalSince1970: 1_767_225_600)
        func entry(
            _ path: String = "Audio/take.wav", type: VaultManifest.EntryType = .regularFile, bytes: Int64 = 5,
            modified: Date = fixedDate, sha: String? = String(repeating: "a", count: 64),
            alloc: Int64 = 8192, xattr: Int64 = 128
        ) -> VaultManifest.Entry {
            VaultManifest.Entry(
                relativePath: path, type: type, byteCount: bytes, modifiedAt: modified,
                sha256: sha, allocatedByteCount: alloc, extendedAttributeBytes: xattr
            )
        }
        let directory = entry("Audio", type: .directory, bytes: 0, sha: nil, alloc: 4096, xattr: 0)
        let file = entry()
        let before = VaultManifest(entries: [directory, file])
        let allocOnly = VaultManifest(entries: [
            entry("Audio", type: .directory, bytes: 0, sha: nil, alloc: 12288, xattr: 0), entry(alloc: 16384),
        ])
        XCTAssertTrue(before.hasSameObservedContent(as: allocOnly))
        XCTAssertFalse(before.entries == allocOnly.entries, "the old whole-Entry check would fire on allocation alone")

        // Finder writing an ignored .DS_Store touches only the folder's mtime.
        let directoryMtimeChanged = VaultManifest(entries: [
            entry("Audio", type: .directory, bytes: 0, modified: fixedDate.addingTimeInterval(1), sha: nil, alloc: 4096, xattr: 0), file,
        ])
        XCTAssertTrue(before.hasSameObservedContent(as: directoryMtimeChanged), "directory modifiedAt alone must pass")

        let pathChanged = VaultManifest(entries: [directory, entry("Audio/take2.wav")])
        XCTAssertFalse(before.hasSameObservedContent(as: pathChanged), "relativePath change must fail")

        let typeChanged = VaultManifest(entries: [directory, entry(type: .directory)])
        XCTAssertFalse(before.hasSameObservedContent(as: typeChanged), "type change must fail")

        let sizeChanged = VaultManifest(entries: [directory, entry(bytes: 6)])
        XCTAssertFalse(before.hasSameObservedContent(as: sizeChanged), "byteCount change must fail")

        let mtimeChanged = VaultManifest(entries: [directory, entry(modified: fixedDate.addingTimeInterval(1))])
        XCTAssertFalse(before.hasSameObservedContent(as: mtimeChanged), "modifiedAt change must fail")

        let hashChanged = VaultManifest(entries: [directory, entry(sha: String(repeating: "b", count: 64))])
        XCTAssertFalse(before.hasSameObservedContent(as: hashChanged), "sha256 change must fail")

        let xattrChanged = VaultManifest(entries: [directory, entry(xattr: 129)])
        XCTAssertFalse(before.hasSameObservedContent(as: xattrChanged), "extendedAttributeBytes change must fail")

        let extraEntry = entry("Audio/extra.wav", bytes: 1, sha: String(repeating: "c", count: 64), alloc: 4096, xattr: 0)
        let extra = VaultManifest(entries: [directory, file, extraEntry])
        XCTAssertFalse(before.hasSameObservedContent(as: extra), "extra entry must fail")

        let rooted = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 4096, rootExtendedAttributeBytes: 32)
        let rootAllocationChanged = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 8192, rootExtendedAttributeBytes: 32)
        let rootAttributesChanged = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 4096, rootExtendedAttributeBytes: 64)
        XCTAssertTrue(rooted.hasSameObservedContent(as: rootAllocationChanged), "root allocation alone must pass")
        XCTAssertFalse(rooted.hasSameObservedContent(as: rootAttributesChanged), "root extendedAttributeBytes change must fail")
    }
}
