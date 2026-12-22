import Darwin
import XCTest
@testable import NikoMusicCore

final class PathSafetyTests: XCTestCase {
    func testStringContainmentMatchesTheRootOrBelowButNotASiblingPrefix() {
        XCTAssertEqual(PathSafety.relativePath(of: "/root/a/b", below: "/root"), "a/b")
        XCTAssertNil(PathSafety.relativePath(of: "/root", below: "/root"))
        XCTAssertNil(PathSafety.relativePath(of: "/root-other/a", below: "/root"))
        XCTAssertTrue(PathSafety.isPath("/root", atOrBelow: "/root"))
        XCTAssertTrue(PathSafety.isPath("/root/a", atOrBelow: "/root"))
        XCTAssertFalse(PathSafety.isPath("/root-other", atOrBelow: "/root"))
        // The string rule keeps the callers' old refusal of "/" as a root.
        XCTAssertNil(PathSafety.relativePath(of: "/a", below: "/"))
        XCTAssertFalse(PathSafety.isPath("/a", atOrBelow: "/"))
    }

    func testRejectsPathOutsideAllowedRoots() throws {
        let safety = PathSafety()
        let parent = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("niko-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        let outside = parent.appendingPathComponent("niko-outside.txt")
        try "x".write(to: outside, atomically: true, encoding: .utf8)

        XCTAssertThrowsError(try safety.resolve(outside, allowedRoots: [root])) { error in
            XCTAssertEqual(error as? PathSafetyError, .pathOutsideAllowedRoots(outside.standardizedFileURL))
        }
    }

    func testAcceptsPathInsideRoot() throws {
        let safety = PathSafety()
        let parent = try makeFixtureDirectory()
        defer { try? FileManager.default.removeItem(at: parent) }
        let root = parent.appendingPathComponent("niko-inner-root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)

        let inside = root.appendingPathComponent("song/file.wav")
        try FileManager.default.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: inside, atomically: true, encoding: .utf8)

        let resolved = try safety.resolve(inside, allowedRoots: [root])
        XCTAssertTrue(resolved.path.hasPrefix(root.standardizedFileURL.path))
    }

    func testFixtureAllocationsAreIndependentAndPreserveSiblingCanaries() throws {
        let fm = FileManager.default
        let parent = try makeFixtureDirectory()
        defer { try? fm.removeItem(at: parent) }

        let canaryFile = parent.appendingPathComponent("niko-outside.txt")
        try "original outside".write(to: canaryFile, atomically: true, encoding: .utf8)
        let canaryRoots = ["niko-root", "niko-inner-root"].map {
            parent.appendingPathComponent($0, isDirectory: true)
        }
        for root in canaryRoots {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            try "original root".write(to: root.appendingPathComponent("retained.txt"), atomically: true, encoding: .utf8)
        }

        do {
            let first = try makeFixtureDirectory(in: parent)
            defer { try? fm.removeItem(at: first) }
            let second = try makeFixtureDirectory(in: parent)
            defer { try? fm.removeItem(at: second) }
            XCTAssertNotEqual(first, second)
            XCTAssertEqual(first.deletingLastPathComponent().path, parent.path)
            XCTAssertEqual(second.deletingLastPathComponent().path, parent.path)

            let firstFile = first.appendingPathComponent("niko-outside.txt")
            let secondFile = second.appendingPathComponent("niko-outside.txt")
            try "first".write(to: firstFile, atomically: true, encoding: .utf8)
            try "second".write(to: secondFile, atomically: true, encoding: .utf8)
            XCTAssertEqual(try String(contentsOf: firstFile, encoding: .utf8), "first")
            XCTAssertEqual(try String(contentsOf: secondFile, encoding: .utf8), "second")
        }

        XCTAssertEqual(try String(contentsOf: canaryFile, encoding: .utf8), "original outside")
        for root in canaryRoots {
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), ["retained.txt"])
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("retained.txt"), encoding: .utf8), "original root")
        }
        XCTAssertEqual(
            Set(try fm.contentsOfDirectory(atPath: parent.path)),
            ["niko-root", "niko-inner-root", "niko-outside.txt"]
        )
    }

    func testResolveAcceptsPathInsideSymlinkedArchiveRoot() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("path-safety-resolve-root-link-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let link = base.appendingPathComponent("archive-link", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        try fm.createSymbolicLink(at: link, withDestinationURL: archive)

        let inside = archive.appendingPathComponent("song/file.wav")
        try fm.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "x".write(to: inside, atomically: true, encoding: .utf8)

        let safety = PathSafety(fileManager: fm)
        let resolved = try safety.resolve(inside, allowedRoots: [link])
        XCTAssertEqual(
            resolved.standardizedFileURL.resolvingSymlinksInPath().path,
            inside.standardizedFileURL.resolvingSymlinksInPath().path
        )
    }

    func testResolveRejectsPathEscapingAllowedRoots() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("path-safety-resolve-escape-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let link = base.appendingPathComponent("archive-link", isDirectory: true)
        let outside = base.appendingPathComponent("outside.txt")
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        try fm.createSymbolicLink(at: link, withDestinationURL: archive)
        try "outside".write(to: outside, atomically: true, encoding: .utf8)

        let safety = PathSafety(fileManager: fm)
        XCTAssertThrowsError(try safety.resolve(outside, allowedRoots: [link])) { error in
            XCTAssertEqual(
                error as? PathSafetyError,
                .pathOutsideAllowedRoots(outside.standardizedFileURL.resolvingSymlinksInPath())
            )
        }
    }

    func testResolvedContainedDetectsSymlinkIntoRoot() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("path-safety-symlink-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        let link = outside.appendingPathComponent("into-archive", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        try fm.createSymbolicLink(at: link, withDestinationURL: archive)

        let safety = PathSafety(fileManager: fm)
        XCTAssertTrue(safety.isResolvedContained(link, in: [archive]))
        XCTAssertFalse(safety.isResolvedContained(outside, in: [archive]))
    }

    func testResolvedContainedHandlesMissingChildUnderTmpSymlink() throws {
        let fm = FileManager.default
        let visibleRoot = URL(
            fileURLWithPath: "/tmp/path-safety-missing-child-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: visibleRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: visibleRoot) }

        let missingChild = visibleRoot.appendingPathComponent("not-created-yet.wav")
        XCTAssertFalse(fm.fileExists(atPath: missingChild.path))

        let safety = PathSafety(fileManager: fm)
        XCTAssertTrue(safety.isResolvedContained(missingChild, in: [visibleRoot]))
    }

    func testResolvedContainedHandlesMissingChildThroughDirectorySymlink() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(
            "path-safety-missing-child-link-\(UUID().uuidString)",
            isDirectory: true
        )
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        let link = outside.appendingPathComponent("into-archive", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createSymbolicLink(at: link, withDestinationURL: archive)

        let missingChild = link.appendingPathComponent("not-created-yet.wav")
        let safety = PathSafety(fileManager: fm)
        XCTAssertTrue(safety.isResolvedContained(missingChild, in: [archive]))
    }

    func testResolvedContainedFollowsDanglingSymlinkIntoRoot() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(
            "path-safety-dangling-link-\(UUID().uuidString)",
            isDirectory: true
        )
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: archive, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let absoluteLink = outside.appendingPathComponent("out.json")
        try fm.createSymbolicLink(
            atPath: absoluteLink.path,
            withDestinationPath: archive.appendingPathComponent("new.json").path
        )
        let relativeLink = outside.appendingPathComponent("relative-out.json")
        try fm.createSymbolicLink(atPath: relativeLink.path, withDestinationPath: "../archive/other.json")
        XCTAssertFalse(fm.fileExists(atPath: absoluteLink.path))
        XCTAssertFalse(fm.fileExists(atPath: relativeLink.path))

        let safety = PathSafety(fileManager: fm)
        XCTAssertTrue(safety.isResolvedContained(absoluteLink, in: [archive]))
        XCTAssertTrue(safety.isResolvedContained(relativeLink, in: [archive]))
        XCTAssertFalse(safety.isResolvedContained(outside.appendingPathComponent("plain.json"), in: [archive]))
    }

    func testFilesystemRootContainsEveryPath() throws {
        let fm = FileManager.default
        let parent = try makeFixtureDirectory()
        defer { try? fm.removeItem(at: parent) }
        let inside = parent.appendingPathComponent("not-created-yet.wav")
        let fsRoot = URL(fileURLWithPath: "/", isDirectory: true)

        let safety = PathSafety(fileManager: fm)
        XCTAssertTrue(safety.isContained(inside, in: [fsRoot]))
        XCTAssertTrue(safety.isResolvedContained(inside, in: [fsRoot]))
        XCTAssertTrue(safety.resolvedPathsOverlapIgnoringCase(inside, fsRoot))
        XCTAssertTrue(safety.resolvedPathsOverlapIgnoringCase(fsRoot, inside))
    }

    /// The check resolves its root once. The version that resolved it again
    /// for the second comparison is kept here: both must give the same answer
    /// for every kind of root and candidate.
    func testNestedSymlinkCheckAgreesWithTheVersionThatResolvedTheRootAgain() throws {
        let fm = FileManager.default
        let parent = try makeFixtureDirectory()
        defer {
            chmod(parent.appendingPathComponent("real/closed").path, 0o700)
            try? fm.removeItem(at: parent)
        }
        for folder in ["real/a/b/c", "real/closed/a", "real/Ume\u{301}", "outside/a/b"] {
            try fm.createDirectory(at: parent.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for file in ["real/file", "real/a/file", "outside/file"] {
            try Data("x".utf8).write(to: parent.appendingPathComponent(file))
        }
        for (link, target) in [
            ("link", "real"), ("real/out", "../outside"), ("real/a/in", "b"), ("real/a/up", ".."),
            ("real/a/b/gone", "nowhere/at/all"), ("gone", "missing/root"), ("loop", "loop"), ("real/loop", "loop"),
            ("outside/back", parent.appendingPathComponent("real").path),
        ] {
            try fm.createSymbolicLink(atPath: parent.appendingPathComponent(link).path, withDestinationPath: target)
        }
        XCTAssertEqual(chmod(parent.appendingPathComponent("real/closed").path, 0), 0)

        let base = parent.path
        XCTAssertTrue(base.hasPrefix("/private/tmp/"))
        let aliasBase = String(base.dropFirst("/private".count))
        var roots = ["", "/real", "/real/", "/link", "/real/a", "/real/a/in", "/real/out", "/gone", "/missing", "/link/missing",
                     "/loop", "/real/file", "/real/closed", "/REAL", "/real/a/../a", "/outside/back"].flatMap { [base + $0, aliasBase + $0] }
        roots += ["/", "/private/tmp", "/tmp"]
        let names = ["a", "b", "c", "file", "in", "out", "up", "gone", "loop", "closed", "missing", "Um\u{E9}", "A", "..", "."]

        let safety = PathSafety(fileManager: fm)
        var random = SystemRandomNumberGenerator()
        var answers: [Bool: Int] = [:]
        func check(_ candidate: URL, in root: URL) {
            let expected = isContainedResolvingTheRootAgain(candidate, in: root, safety: safety)
            XCTAssertEqual(
                safety.isResolvedContainedWithoutNestedSymlinks(candidate, in: root), expected,
                "\(candidate.path) in \(root.path)"
            )
            answers[expected, default: 0] += 1
        }
        for rootPath in roots {
            let root = URL(fileURLWithPath: rootPath)
            let starts = [root, root.standardizedFileURL.resolvingSymlinksInPath(), parent]
            for start in starts {
                check(start, in: root)
                for _ in 0..<60 {
                    var candidate = start
                    for _ in 0..<Int.random(in: 1...4, using: &random) {
                        candidate.appendPathComponent(names.randomElement(using: &random)!)
                    }
                    check(candidate, in: root)
                }
            }
        }
        XCTAssertGreaterThan(answers[true, default: 0], 500)
        XCTAssertGreaterThan(answers[false, default: 0], 500)

        // A firmlink leads out of a root and is not a symlink. Only resolving
        // the candidate shows it, so that comparison has to stay.
        let dataVolume = URL(fileURLWithPath: "/System/Volumes/Data", isDirectory: true)
        let users = dataVolume.appendingPathComponent("Users", isDirectory: true)
        if fm.fileExists(atPath: users.path) {
            check(users, in: dataVolume)
            XCTAssertFalse(safety.isResolvedContainedWithoutNestedSymlinks(users, in: dataVolume))
        }
    }

    /// `isResolvedContainedWithoutNestedSymlinks` as it was up to 48b73fc6.
    private func isContainedResolvingTheRootAgain(_ path: URL, in root: URL, safety: PathSafety) -> Bool {
        let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = path.standardizedFileURL
        guard safety.isContained(candidate, in: [canonicalRoot]),
              safety.isResolvedContained(candidate, in: [canonicalRoot]) else { return false }

        let rootComponents = canonicalRoot.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count >= rootComponents.count,
              Array(candidateComponents.prefix(rootComponents.count)) == rootComponents else {
            return false
        }

        var current = canonicalRoot
        for component in candidateComponents.dropFirst(rootComponents.count) {
            current.appendPathComponent(component)
            var information = stat()
            let result = current.path.withCString { Darwin.lstat($0, &information) }
            if result == 0 {
                if (information.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
                    return false
                }
                continue
            }
            if errno == ENOENT { break }
            return false
        }
        return true
    }

    private func makeFixtureDirectory(
        in parent: URL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
    ) throws -> URL {
        var template = Array(parent.appendingPathComponent("nmh-path-safety-XXXXXX").path.utf8CString)
        return try template.withUnsafeMutableBufferPointer { buffer in
            guard let path = mkdtemp(buffer.baseAddress) else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
    }
}
