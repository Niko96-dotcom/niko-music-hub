import Foundation
import XCTest
@testable import NikoMusicCore

/// `validatePersistedContentEnvelope()` checks the folders above a folder only
/// once. The old check, which walked every ancestor of every entry, is kept
/// here: both must accept and refuse the same manifests with the same error.
final class VaultManifestEnvelopeTests: XCTestCase {
    func testRandomManifestsGetTheVerdictOfTheFullAncestorWalk() throws {
        var random = SeededGenerator(state: 20_261_221)
        var accepted = 0
        var refusals: [String: Int] = [:]
        for round in 0..<20_000 {
            let manifest = try randomManifest(using: &random)
            let expected = verdict { try manifest.validateByWalkingEveryAncestor() }
            let actual = verdict { try manifest.validatePersistedContentEnvelope() }
            XCTAssertEqual(actual, expected, "round \(round): \(manifest.entries.map { ($0.relativePath, $0.type) })")
            guard actual == expected else { return }
            switch expected {
            case nil: accepted += 1
            case .invalidRelativePath?: refusals["path", default: 0] += 1
            case .mismatch?: refusals["mismatch", default: 0] += 1
            default: refusals["size", default: 0] += 1
            }
        }
        // The comparison means nothing if one side never occurs.
        XCTAssertGreaterThan(accepted, 2_000)
        XCTAssertGreaterThan(refusals["path", default: 0], 2_000)
        XCTAssertGreaterThan(refusals["mismatch", default: 0], 100)
        XCTAssertGreaterThan(refusals["size", default: 0], 100)
    }

    /// The error names the first entry whose chain of folders is broken, not
    /// the folder that is missing its parent, whatever order the entries have.
    func testErrorNamesTheFirstEntryBelowTheMissingFolder() throws {
        let unsorted = try decodedManifest([
            entry("a/b/c.wav", .regularFile),
            entry("a/b", .directory),
        ])
        XCTAssertEqual(verdict { try unsorted.validatePersistedContentEnvelope() }, .invalidRelativePath("a/b/c.wav"))
        XCTAssertEqual(verdict { try unsorted.validateByWalkingEveryAncestor() }, .invalidRelativePath("a/b/c.wav"))
    }

    // MARK: - Random manifests

    private func randomManifest(using random: inout SeededGenerator) throws -> VaultManifest {
        // Few names, so that parents, duplicates and near misses are common.
        // "é" occurs composed and decomposed, and "/" with a combining mark is
        // not a separator.
        let names = ["a", "b", "Audio", "take.wav", "\u{E9}", "e\u{301}", "a.", "x\u{308}"]
        let oddNames = ["", ".", "..", "nul\0", "\0\u{308}b", "\r\0\n", "\u{308}b", "trailing "]
        var entries: [VaultManifest.Entry] = []
        var folders = [""]
        for _ in 0..<Int.random(in: 0...12, using: &random) {
            var parent = folders.randomElement(using: &random)!
            if Int.random(in: 0..<40, using: &random) == 0 {
                parent += (parent.isEmpty ? "" : "/") + names.randomElement(using: &random)!
            }
            let odd = Int.random(in: 0..<60, using: &random) == 0
            let name = (odd ? oddNames : names).randomElement(using: &random)!
            let path = parent.isEmpty ? name : parent + "/" + name
            let isRepeat = entries.contains { $0.relativePath == path }
            if isRepeat, Int.random(in: 0..<20, using: &random) != 0 { continue }
            let isFolder = Bool.random(using: &random)
            entries.append(entry(
                path, isFolder ? .directory : .regularFile,
                byteCount: Int.random(in: 0..<200, using: &random) == 0 ? -1 : (isFolder ? 0 : 7),
                sha256: Int.random(in: 0..<120, using: &random) == 0 ? "short" : nil
            ))
            // A file is taken as a parent now and then.
            if isFolder || Int.random(in: 0..<30, using: &random) == 0 { folders.append(path) }
        }
        if !entries.isEmpty, Int.random(in: 0..<6, using: &random) == 0 {
            entries.remove(at: Int.random(in: entries.indices, using: &random))
        }
        if Bool.random(using: &random) { entries.shuffle(using: &random) } else { entries.sort { $0.relativePath < $1.relativePath } }
        return try decodedManifest(entries, layout: Bool.random(using: &random) ? .portableNamesV1 : nil)
    }

    private func entry(
        _ path: String, _ type: VaultManifest.EntryType, byteCount: Int64? = nil, sha256: String? = nil
    ) -> VaultManifest.Entry {
        .init(
            relativePath: path, type: type, byteCount: byteCount ?? (type == .directory ? 0 : 7),
            modifiedAt: Date(timeIntervalSince1970: 0),
            sha256: sha256 ?? (type == .directory ? nil : String(repeating: "a", count: 64)),
            allocatedByteCount: 4_096, extendedAttributeBytes: 0
        )
    }

    /// A manifest read from the journal keeps the entry order of its row; the
    /// initializer would sort it.
    private func decodedManifest(
        _ entries: [VaultManifest.Entry], layout: VaultArchiveLayout? = nil
    ) throws -> VaultManifest {
        struct Row: Encodable {
            let id = UUID()
            let createdAt = Date(timeIntervalSince1970: 0)
            let entries: [VaultManifest.Entry]
            let archiveLayout: VaultArchiveLayout?
        }
        let manifest = try JSONDecoder().decode(
            VaultManifest.self, from: JSONEncoder().encode(Row(entries: entries, archiveLayout: layout))
        )
        XCTAssertEqual(manifest.entries, entries)
        return manifest
    }

    private func verdict(_ body: () throws -> Void) -> VaultManifestError? {
        do { try body(); return nil } catch let error as VaultManifestError { return error } catch {
            XCTFail("unexpected error \(error)")
            return nil
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

private extension VaultManifest {
    /// `validatePersistedContentEnvelope()` as it was up to 48b73fc6.
    func validateByWalkingEveryAncestor() throws {
        _ = try validatedTotalBytes()

        var allocationEvidenceTotal: Int64 = 0
        func addAllocationEvidence(_ value: Int64?) throws {
            guard let value else { return }
            guard value >= 0 else { throw VaultManifestError.invalidSize }
            let (next, overflow) = allocationEvidenceTotal.addingReportingOverflow(value)
            guard !overflow else { throw VaultManifestError.invalidSize }
            allocationEvidenceTotal = next
        }

        try addAllocationEvidence(rootAllocatedByteCount)
        try addAllocationEvidence(rootExtendedAttributeBytes)

        var typesByPath: [String: EntryType] = [:]
        for entry in entries {
            let components = entry.relativePath.split(
                separator: "/",
                omittingEmptySubsequences: false
            ).map(String.init)
            guard !entry.relativePath.isEmpty,
                  !entry.relativePath.hasPrefix("/"),
                  !entry.relativePath.contains("\0"),
                  !components.isEmpty,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  components.joined(separator: "/") == entry.relativePath,
                  typesByPath.updateValue(entry.type, forKey: entry.relativePath) == nil else {
                throw VaultManifestError.invalidRelativePath(entry.relativePath)
            }

            try addAllocationEvidence(entry.allocatedByteCount)
            try addAllocationEvidence(entry.extendedAttributeBytes)

            switch entry.type {
            case .directory:
                guard entry.byteCount == 0, entry.sha256 == nil else {
                    throw VaultManifestError.mismatch
                }
            case .regularFile:
                guard entry.byteCount >= 0,
                      let digest = entry.sha256,
                      digest.utf8.count == 64, digest.utf8.allSatisfy({ byte in
                          (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
                      }) else {
                    throw VaultManifestError.mismatch
                }
            }
        }
        if archiveLayout != nil {
            try archiveStorageManifest.validateByWalkingEveryAncestor()
        }

        for entry in entries {
            let components = entry.relativePath.split(separator: "/").map(String.init)
            guard components.count > 1 else { continue }
            for end in 1..<components.count {
                let parent = components.prefix(end).joined(separator: "/")
                guard typesByPath[parent] == .directory else {
                    throw VaultManifestError.invalidRelativePath(entry.relativePath)
                }
            }
        }
    }
}
