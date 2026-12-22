import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import NikoMusicCore

/// A manifest pass hashes on several cores. These tests compare it with
/// `sequentialHash`, which hashes one file after the other through the injected
/// hasher, as every pass did before.
final class VaultContentHashPassTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-hash-pass-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testBuildAndVerifyGiveTheSequentialResultForEveryFileSize() throws {
        let mebibyte = 1_048_576
        let sizes = [
            0, 1, 65_535, 65_536, 65_537, mebibyte - 1, mebibyte, mebibyte + 1,
            2 * mebibyte, 3 * mebibyte + 17, 0, 5, 700_000,
        ]
        for (index, size) in sizes.enumerated() {
            try write(size, seed: UInt64(index), to: "Audio/\(index % 3)/take \(index).wav")
        }
        // More than the reader may hold in memory at once, mostly a hole.
        let long = try write(100, seed: 99, to: "Audio/long.wav")
        XCTAssertEqual(truncate(long.path, off_t(100 * mebibyte)), 0)

        let id = UUID(), createdAt = Date(timeIntervalSince1970: 1_767_225_600)
        let sequential = VaultManifestBuilder(contentHasher: sequentialHash)
        let expected = try sequential.build(at: root, id: id, createdAt: createdAt)
        let manifest = try VaultManifestBuilder().build(at: root, id: id, createdAt: createdAt)

        XCTAssertEqual(manifest, expected)
        XCTAssertEqual(manifest.entries.filter { $0.type == .regularFile }.count, sizes.count + 1)
        try VaultManifestBuilder().verify(manifest, at: root, requireUnchangedWhileHashing: true)
        try sequential.verify(manifest, at: root)
    }

    /// Every combination of good, changed and unreadable files must end in the
    /// error the sequential pass ends in: the first one in path order. The
    /// first file is the largest, so its digest is still running while the
    /// later files are opened.
    func testVerifyThrowsTheFirstErrorInPathOrder() throws {
        enum Fault: CaseIterable { case none, changed, unreadable }
        let files = [("a.wav", 6_000_000), ("b.wav", 1_500_000), ("c.wav", 40), ("d.wav", 300_000)]
        for (index, file) in files.enumerated() { try write(file.1, seed: UInt64(index), to: file.0) }
        let good = try VaultManifestBuilder().build(at: root)
        defer { files.forEach { chmod(root.appendingPathComponent($0.0).path, 0o600) } }

        var combinations: [[Fault]] = [[]]
        for _ in files { combinations = combinations.flatMap { head in Fault.allCases.map { head + [$0] } } }
        var outcomes: Set<String> = []
        for faults in combinations {
            for (file, fault) in zip(files, faults) {
                XCTAssertEqual(chmod(root.appendingPathComponent(file.0).path, fault == .unreadable ? 0 : 0o600), 0)
            }
            let changed = Set(zip(files, faults).filter { $0.1 == .changed }.map(\.0.0))
            let manifest = VaultManifest(id: good.id, createdAt: good.createdAt, entries: good.entries.map { entry in
                guard changed.contains(entry.relativePath) else { return entry }
                return .init(
                    relativePath: entry.relativePath, type: entry.type, byteCount: entry.byteCount,
                    modifiedAt: entry.modifiedAt, sha256: String(repeating: "0", count: 64)
                )
            })
            let expected = outcome { try VaultManifestBuilder(contentHasher: sequentialHash).verify(manifest, at: root) }
            let actual = outcome { try VaultManifestBuilder().verify(manifest, at: root) }
            XCTAssertEqual(actual, expected, "\(faults)")
            outcomes.insert(expected)
        }
        XCTAssertEqual(outcomes.count, 2 + files.count, "verified, mismatch and one open error per file: \(outcomes)")
    }

    func testBuildThrowsTheFirstUnreadableFile() throws {
        for name in ["a.wav", "b.wav", "c.wav"] { try write(2_000_000, seed: 1, to: name) }
        for name in ["b.wav", "c.wav"] { XCTAssertEqual(chmod(root.appendingPathComponent(name).path, 0), 0) }
        defer { ["b.wav", "c.wav"].forEach { chmod(root.appendingPathComponent($0).path, 0o600) } }

        let expected = outcome { _ = try VaultManifestBuilder(contentHasher: sequentialHash).build(at: root) }
        XCTAssertEqual(outcome { _ = try VaultManifestBuilder().build(at: root) }, expected)
        XCTAssertNotEqual(expected, "no error")
    }

    /// More passes than Swift concurrency has threads, each on a file larger than the buffer limit:
    /// every reader waits for the hashing, which must still get threads.
    func testMorePassesAtOnceThanConcurrencyThreadsFinish() throws {
        let long = try write(100, seed: 7, to: "long.wav")
        XCTAssertEqual(truncate(long.path, off_t(200 * 1_048_576)), 0)
        let expected = try sequentialHash(long).sha256
        let passes = ProcessInfo.processInfo.activeProcessorCount + 4
        let finished = expectation(description: "every pass finishes")
        finished.expectedFulfillmentCount = passes
        for _ in 0..<passes {
            Task.detached { [root = root!] in
                let manifest = try? VaultManifestBuilder().build(at: root)
                XCTAssertEqual(manifest?.entries.first?.sha256, expected)
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 120)
    }

    // MARK: - Support

    private func outcome(_ body: () throws -> Void) -> String {
        do { try body(); return "no error" } catch {
            let error = error as NSError
            return "\(error.domain) \(error.code) \(error.userInfo[NSFilePathErrorKey] ?? "") \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func write(_ byteCount: Int, seed: UInt64, to relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var state = seed &+ 0x9E37_79B9_7F4A_7C15
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for index in bytes.indices {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            bytes[index] = UInt8(truncatingIfNeeded: state >> 56)
        }
        try Data(bytes).write(to: url)
        return url
    }
}

/// The hashing of a pass before it used several cores: one buffer, one file.
@Sendable private func sequentialHash(_ url: URL) throws -> (byteCount: Int64, sha256: String) {
    let descriptor = try VaultManifestBuilder.openForReading(url)
    defer { Darwin.close(descriptor) }
    var buffer = [UInt8](repeating: 0, count: 1_048_576)
    var hasher = SHA256()
    var byteCount: Int64 = 0
    while true {
        try Task.checkCancellation()
        let readCount = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
        if readCount < 0 {
            if errno == EINTR { continue }
            throw VaultManifestBuilder.posixError(errno, url: url)
        }
        guard readCount > 0 else { break }
        byteCount += Int64(readCount)
        buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(readCount))) }
    }
    return (byteCount, hasher.finalize().map { String(format: "%02x", $0) }.joined())
}
