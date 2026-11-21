import CryptoKit
import Foundation
import XCTest

package enum CubaseFixtures {
    /// `FIXTURE_EPOCH` in script/fixtures/generate_cubase_archive_fixtures.sh: every fixture
    /// mtime is this or a few hundred seconds after it, never "now".
    package static let fixtureEpoch: TimeInterval = 1_700_000_000
    private static let latestFixtureOffset: TimeInterval = 750

    package static var archiveRoot: URL {
        packageRoot.appendingPathComponent("Fixtures/CubaseArchive", isDirectory: true)
    }

    package static var summaryTruncationRoot: URL {
        packageRoot.appendingPathComponent("Fixtures/CubaseArchiveSummaryTruncation", isDirectory: true)
    }

    private static var packageRoot: URL {
        let testsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        return testsDir.deletingLastPathComponent().deletingLastPathComponent()
    }

    package static func ensureGenerated() throws {
        let neonHook = archiveRoot.appendingPathComponent("Neon Hook/Neon Hook.cpr")
        let rankingLab = archiveRoot.appendingPathComponent("Preview Ranking Lab/Mixdown/Lab Song v3 mix.wav")
        let truncationSong = summaryTruncationRoot.appendingPathComponent("Summary Warning 08/notes.txt")
        let raveMaster = archiveRoot.appendingPathComponent("90s Rave/Mixdown/Graffiti master.wav")
        if FileManager.default.fileExists(atPath: neonHook.path),
           FileManager.default.fileExists(atPath: rankingLab.path),
           FileManager.default.fileExists(atPath: raveMaster.path),
           FileManager.default.fileExists(atPath: truncationSong.path) {
            // Git checkouts write the tracked fixtures with checkout-time mtimes, which breaks
            // the equal-mtime tiebreak pairs. Restamping is non-destructive.
            if !hasFixtureMtimes() {
                try runGenerator(arguments: ["--restamp"])
            }
            return
        }
        try runGenerator(arguments: [])
    }

    private static func hasFixtureMtimes() -> Bool {
        let range = fixtureEpoch...(fixtureEpoch + latestFixtureOffset)
        for root in [archiveRoot, summaryTruncationRoot] {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { return false }
            for case let url as URL in enumerator {
                guard let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate,
                    range.contains(modified.timeIntervalSince1970) else { return false }
            }
        }
        return true
    }

    private static func runGenerator(arguments: [String]) throws {
        let script = packageRoot
            .appendingPathComponent("script/fixtures/generate_cubase_archive_fixtures.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path] + arguments
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "fixture generation failed")
    }
}

/// What an archive tree looks like to the read-only checks: every entry, hidden ones included, with its kind;
/// a file also with its size, mtime and SHA-256 of its contents, a symlink with its destination.
/// Two equal snapshots mean a flow wrote, renamed, touched, added and deleted nothing.
package enum ArchiveTreeSnapshot {
    package static func take(at root: URL) throws -> [String] {
        let rootPrefix = root.standardizedFileURL.path + "/"
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: []) else {
            return []
        }
        var lines: [String] = []
        while let url = enumerator.nextObject() as? URL {
            let path = String(url.path.dropFirst(rootPrefix.count))
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true {
                lines.append("l|\(path)|\(try FileManager.default.destinationOfSymbolicLink(atPath: url.path))")
            } else if values.isDirectory == true {
                lines.append("d|\(path)")
            } else {
                let digest = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
                let mtime = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                lines.append("f|\(path)|\(values.fileSize ?? 0)|\(mtime)|\(digest)")
            }
        }
        return lines.sorted()
    }

    /// A disposable copy of the generated fixture archive; the checked-in fixtures are never the test's archive.
    package static func copyOfFixtureArchive() throws -> (base: URL, root: URL) {
        try CubaseFixtures.ensureGenerated()
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("nmh-flow-\(UUID().uuidString)", isDirectory: true)
        let root = base.appendingPathComponent("CubaseArchive", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: CubaseFixtures.archiveRoot, to: root)
        return (base, root)
    }
}
