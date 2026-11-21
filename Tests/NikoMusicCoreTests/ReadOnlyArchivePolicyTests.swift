import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class ReadOnlyArchivePolicyTests: XCTestCase {
    func testWriteProbeDeniedUnderFixtureRoot() throws {
        try CubaseFixtures.ensureGenerated()
        let policy = ReadOnlyArchivePolicy()
        XCTAssertTrue(policy.writeProbeDenied(under: CubaseFixtures.archiveRoot))
    }

    func testAllowsWriteOutsideArchiveRoot() {
        let policy = ReadOnlyArchivePolicy()
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("archive", isDirectory: true)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-write.txt")
        XCTAssertTrue(policy.allowsWrite(at: outside, archiveRoot: archive))
    }

    func testEnforceNoWriteThrowsForPathsInsideRoot() {
        let policy = ReadOnlyArchivePolicy()
        let archive = URL(fileURLWithPath: "/tmp/archive", isDirectory: true)
        let inside = archive.appendingPathComponent("probe.txt")
        XCTAssertThrowsError(try policy.enforceNoWrite(at: inside, archiveRoot: archive)) { error in
            XCTAssertEqual(error as? ReadOnlyArchivePolicyError, .writeDenied(inside))
        }
    }

    func testEnforceNoWriteDeniesSymlinkIntoArchiveRoot() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("readonly-symlink-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        let link = outside.appendingPathComponent("drafts", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: link, withDestinationURL: archive)

        let policy = ReadOnlyArchivePolicy(fileManager: fm)
        XCTAssertFalse(policy.allowsWrite(at: link, archiveRoot: archive))
        XCTAssertThrowsError(try policy.enforceNoWrite(at: link, archiveRoots: [archive])) { error in
            XCTAssertEqual(error as? ReadOnlyArchivePolicyError, .writeDenied(link))
        }
    }

    /// A path spelled inside the root is refused even when its leaf (or a folder on
    /// the way) is a symlink to outside, dangling or not: the write goes through the
    /// entry inside the root. The resolved target alone would look outside.
    func testEnforceNoWriteDeniesARootPathWhoseSymlinkLeadsOutside() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("readonly-outward-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let existingTarget = outside.appendingPathComponent("existing.txt")
        try Data("x".utf8).write(to: existingTarget)
        let linkToExisting = archive.appendingPathComponent("existing-link.txt")
        try fm.createSymbolicLink(at: linkToExisting, withDestinationURL: existingTarget)
        let danglingLink = archive.appendingPathComponent("dangling-link.txt")
        try fm.createSymbolicLink(at: danglingLink, withDestinationURL: outside.appendingPathComponent("missing.txt"))
        let folderLink = archive.appendingPathComponent("linked-folder", isDirectory: true)
        try fm.createSymbolicLink(at: folderLink, withDestinationURL: outside)

        let policy = ReadOnlyArchivePolicy(fileManager: fm)
        for candidate in [linkToExisting, danglingLink, folderLink.appendingPathComponent("new.txt")] {
            XCTAssertFalse(policy.allowsWrite(at: candidate, archiveRoot: archive), candidate.path)
            XCTAssertThrowsError(try policy.enforceNoWrite(at: candidate, archiveRoots: [archive]), candidate.path) { error in
                XCTAssertEqual(error as? ReadOnlyArchivePolicyError, .writeDenied(candidate))
            }
        }
        // The resolved targets themselves stay writable: they are outside the root.
        XCTAssertTrue(policy.allowsWrite(at: existingTarget, archiveRoot: archive))
        XCTAssertTrue(policy.allowsWrite(at: outside.appendingPathComponent("missing.txt"), archiveRoot: archive))
    }

    /// The lexical check also holds against the resolved root: a path spelled under
    /// `/private/tmp/…` is refused for a root given as `/tmp/…`, link leaf or not.
    func testEnforceNoWriteDeniesTheResolvedSpellingOfARootPath() throws {
        let fm = FileManager.default
        let name = "readonly-spelling-\(UUID().uuidString)"
        let archive = URL(fileURLWithPath: "/tmp/\(name)/archive", isDirectory: true)
        let outside = URL(fileURLWithPath: "/tmp/\(name)/outside", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: URL(fileURLWithPath: "/tmp/\(name)", isDirectory: true)) }
        try fm.createSymbolicLink(
            at: archive.appendingPathComponent("dangling.txt"),
            withDestinationURL: outside.appendingPathComponent("missing.txt")
        )
        let resolvedSpelling = URL(fileURLWithPath: "/private/tmp/\(name)/archive/dangling.txt")

        XCTAssertFalse(ReadOnlyArchivePolicy(fileManager: fm).allowsWrite(at: resolvedSpelling, archiveRoot: archive))
    }

    func testWriteProbeDeniedUnderArchiveReachedThroughTmpSymlink() throws {
        let fm = FileManager.default
        let archive = URL(
            fileURLWithPath: "/tmp/readonly-write-probe-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: archive) }

        let policy = ReadOnlyArchivePolicy(fileManager: fm)
        XCTAssertTrue(policy.writeProbeDenied(under: archive))
        XCTAssertFalse(
            fm.fileExists(atPath: archive.appendingPathComponent(".niko-music-hub-write-probe").path)
        )
    }
}
