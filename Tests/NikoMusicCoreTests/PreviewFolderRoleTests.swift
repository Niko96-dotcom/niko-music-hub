import XCTest
@testable import NikoMusicCore

/// `folderRole` skips Foundation's path standardization, which looks at the disk, when a path already has the
/// standardized form. The answer must stay the one the standardization gives.
final class PreviewFolderRoleTests: XCTestCase {
    /// The rule before the fast path: both paths always standardized.
    private func reference(for fileURL: URL, songFolder: URL) -> PreviewFolderRole {
        let parentPath = fileURL.deletingLastPathComponent().standardizedFileURL.path
        let basePath = songFolder.standardizedFileURL.path
        let relative: String
        if parentPath == basePath {
            relative = ""
        } else if parentPath.hasPrefix(basePath + "/") {
            relative = String(parentPath.dropFirst(basePath.count))
        } else {
            relative = parentPath
        }
        let relativeComponents = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = relativeComponents.split(separator: "/").map(String.init)
        let lowerComponents = components.map { $0.lowercased() }
        if lowerComponents.contains("stems") { return .stems }
        if lowerComponents.contains(where: { ["samples", "edits", "references", "reference", "refs"].contains($0) }) {
            return .samples
        }
        if lowerComponents.contains(where: { ["mixdown", "export", "exports"].contains($0) }) { return .mixdown }
        return components.isEmpty ? .root : .other
    }

    /// Song folders and files in every spelling that decides between the two paths: aliases below `/private`
    /// that exist and that do not, hidden and dotted names, dot components, doubled slashes, both Unicode
    /// forms, links, and files outside the song.
    func testMatchesTheStandardizedPathsForRandomSpellings() throws {
        let fm = FileManager.default
        let unique = "NMH-FolderRole-\(UUID().uuidString)"
        for alias in ["/tmp", "/var/tmp"] {
            try fm.createDirectory(atPath: "\(alias)/\(unique)/Song/Mixdown", withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: "/tmp/\(unique)/Linked", withDestinationPath: "/tmp/\(unique)/Song")
        addTeardownBlock {
            for alias in ["/tmp", "/var/tmp"] { try? fm.removeItem(atPath: "\(alias)/\(unique)") }
        }

        let roots = [
            "/tmp/\(unique)", "/private/tmp/\(unique)", "/var/tmp/\(unique)", "/private/var/tmp/\(unique)",
            "/Private/tmp/\(unique)", "/tmp/\(unique)/Missing", "/private/tmp/\(unique)/Missing", "/privateer/Music",
            "/Volumes/Music", "/Users/niko/.hidden/Music", "/var/automount/Music", "/private/var/automount/Music", "",
        ]
        let songs = ["Song", "Linked", "Stems", "Gone", "Caf\u{E9}", "Cafe\u{301}", "...", "..Song", "Song.", "~", "a%20b", "mixdown"]
        let pieces = [
            "Mixdown", "STEMS", "Audio", "Samples", "refs", "exports", "..", ".", "", "...", ".hidden", "..x", "Song",
            "Cafe\u{301}", "Caf\u{E9}", "\u{301}x", "private", "take one", "ü#?%",
        ]
        var generator = SeededRandom(seed: 41)
        var fast = 0
        var roles: Set<PreviewFolderRole> = []
        for _ in 0..<12_000 {
            let songPath = roots.randomElement(using: &generator)! + "/" + songs.randomElement(using: &generator)!
            let base = Int.random(in: 0..<12, using: &generator) == 0
                ? roots.randomElement(using: &generator)! + "/" + songs.randomElement(using: &generator)! : songPath
            let depth = Int.random(in: 0...3, using: &generator)
            let folders = (0..<depth).map { _ in pieces.randomElement(using: &generator)! }
            let filePath = ([base] + folders + ["take 1.wav"]).joined(separator: "/")
            let song = Bool.random(using: &generator)
                ? URL(fileURLWithPath: songPath, isDirectory: true) : URL(fileURLWithPath: songPath + "/./", isDirectory: true)
            // The scan passes enumerated URLs, the launch refresh the compact ones a song stores.
            let file = Bool.random(using: &generator)
                ? URL(fileURLWithPath: filePath) : ArchiveFileURL(wrappedValue: URL(fileURLWithPath: filePath)).wrappedValue
            let role = PreviewCandidateDetector.folderRole(for: file, songFolder: song)
            XCTAssertEqual(role, reference(for: file, songFolder: song), "\(filePath) in \(songPath)")
            for url in [file, song, file.deletingLastPathComponent()] {
                XCTAssertEqual(PreviewCandidateDetector.standardizedPath(of: url), url.standardizedFileURL.path, url.absoluteString)
            }
            if file.path == file.standardizedFileURL.path { fast += 1 }
            roles.insert(role)
        }
        XCTAssertGreaterThan(fast, 1_000)
        XCTAssertLessThan(fast, 11_000)
        XCTAssertEqual(roles, [.mixdown, .stems, .samples, .root, .other])
    }
}

/// SplitMix64: the same series of random choices on every run, so a failure can be repeated.
struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
