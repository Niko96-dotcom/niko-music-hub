import Darwin
import Foundation
import XCTest
@testable import NikoMusicCore

final class VaultCopySourceStabilityTests: XCTestCase {
    func testSameObservedContentIgnoresOnlyAllocation() {
        let fixedDate = Date(timeIntervalSince1970: 1_767_225_600)
        let directory = VaultManifest.Entry(
            relativePath: "Audio",
            type: .directory,
            byteCount: 0,
            modifiedAt: fixedDate,
            sha256: nil,
            allocatedByteCount: 4096,
            extendedAttributeBytes: 0
        )
        let file = VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )
        let before = VaultManifest(entries: [directory, file])
        let directoryAllocChanged = VaultManifest.Entry(
            relativePath: "Audio",
            type: .directory,
            byteCount: 0,
            modifiedAt: fixedDate,
            sha256: nil,
            allocatedByteCount: 12288,
            extendedAttributeBytes: 0
        )
        let fileAllocChanged = VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 16384,
            extendedAttributeBytes: 128
        )
        let allocOnly = VaultManifest(entries: [directoryAllocChanged, fileAllocChanged])
        XCTAssertTrue(before.hasSameObservedContent(as: allocOnly))
        XCTAssertFalse(before.entries == allocOnly.entries, "the old whole-Entry check would fire on allocation alone")

        // Finder writing an ignored .DS_Store touches only the folder's mtime.
        let directoryMtimeChanged = VaultManifest(entries: [VaultManifest.Entry(
            relativePath: "Audio",
            type: .directory,
            byteCount: 0,
            modifiedAt: fixedDate.addingTimeInterval(1),
            sha256: nil,
            allocatedByteCount: 4096,
            extendedAttributeBytes: 0
        ), file])
        XCTAssertTrue(before.hasSameObservedContent(as: directoryMtimeChanged), "directory modifiedAt alone must pass")

        let pathChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take2.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: pathChanged), "relativePath change must fail")

        let typeChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .directory,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: typeChanged), "type change must fail")

        let sizeChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 6,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: sizeChanged), "byteCount change must fail")

        let mtimeChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate.addingTimeInterval(1),
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: mtimeChanged), "modifiedAt change must fail")

        let hashChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "b", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 128
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: hashChanged), "sha256 change must fail")

        let xattrChanged = VaultManifest(entries: [directory, VaultManifest.Entry(
            relativePath: "Audio/take.wav",
            type: .regularFile,
            byteCount: 5,
            modifiedAt: fixedDate,
            sha256: String(repeating: "a", count: 64),
            allocatedByteCount: 8192,
            extendedAttributeBytes: 129
        )])
        XCTAssertFalse(before.hasSameObservedContent(as: xattrChanged), "extendedAttributeBytes change must fail")

        let extraEntry = VaultManifest.Entry(
            relativePath: "Audio/extra.wav",
            type: .regularFile,
            byteCount: 1,
            modifiedAt: fixedDate,
            sha256: String(repeating: "c", count: 64),
            allocatedByteCount: 4096,
            extendedAttributeBytes: 0
        )
        let extra = VaultManifest(entries: [directory, file, extraEntry])
        XCTAssertFalse(before.hasSameObservedContent(as: extra), "extra entry must fail")

        let rooted = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 4096, rootExtendedAttributeBytes: 32)
        let rootAllocationChanged = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 8192, rootExtendedAttributeBytes: 32)
        let rootAttributesChanged = VaultManifest(entries: [directory, file], rootAllocatedByteCount: 4096, rootExtendedAttributeBytes: 64)
        XCTAssertTrue(rooted.hasSameObservedContent(as: rootAllocationChanged), "root allocation alone must pass")
        XCTAssertFalse(rooted.hasSameObservedContent(as: rootAttributesChanged), "root extendedAttributeBytes change must fail")
    }
}
