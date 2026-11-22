import XCTest
@testable import NikoMusicCore

/// Home-folder redaction: `DiagnosticsPathRedactor` and the `Song` display helpers that use it.
final class DiagnosticsPathRedactorTests: XCTestCase {
    private let home = "/Users/tester"

    func testRedactReplacesOnlyTheHomePrefix() {
        let cases: [(name: String, input: String, expected: String)] = [
            ("a path under home", "\(home)/Music/Cubase/Neon Hook/Neon Hook.cpr", "~/Music/Cubase/Neon Hook/Neon Hook.cpr"),
            ("a path outside home", "/Volumes/Archive/Neon Hook.cpr", "/Volumes/Archive/Neon Hook.cpr"),
            // "/Users/testerson" shares the prefix of "/Users/tester" but is another account.
            ("a sibling home folder", "/Users/testerson/Music/Other.cpr", "/Users/testerson/Music/Other.cpr"),
            ("home itself", home, "~"),
        ]
        for (name, input, expected) in cases {
            XCTAssertEqual(DiagnosticsPathRedactor.redact(input, homeDirectory: home), expected, name)
        }
    }

    func testRedactPathsInTextReplacesEveryEmbeddedHomePath() {
        let cases: [(name: String, input: String, expected: String)] = [
            ("an embedded home path",
             "No CPR at \(home)/Music/Cubase/Broken/Broken.cpr — check folder",
             "No CPR at ~/Music/Cubase/Broken/Broken.cpr — check folder"),
            ("a sibling home folder stays",
             "Copied /Users/testerson/Music/Other.cpr next to \(home)/Music/Mine.cpr",
             "Copied /Users/testerson/Music/Other.cpr next to ~/Music/Mine.cpr"),
            ("every occurrence", "moved \(home)/a to \(home)/b", "moved ~/a to ~/b"),
            ("home before a full stop", "Home is \(home).", "Home is ~."),
            ("home in parentheses", "(\(home))", "(~)"),
            ("a path that climbs out of home", "\(home)/x/../../other", "~/x/../../other"),
            ("a longer folder name that starts with home", "Backup at \(home).backup/a", "Backup at \(home).backup/a"),
            ("a path outside home", "External archive at /Volumes/Studio/Song.cpr", "External archive at /Volumes/Studio/Song.cpr"),
            ("a dry-run log line", "[dry-run] open CPR: \(home)/Music/Neon Hook/Neon Hook.cpr", "[dry-run] open CPR: ~/Music/Neon Hook/Neon Hook.cpr"),
        ]
        for (name, input, expected) in cases {
            XCTAssertEqual(DiagnosticsPathRedactor.redactPathsInText(input, homeDirectory: home), expected, name)
        }
        XCTAssertEqual(DiagnosticsPathRedactor.redactPathsInText("/etc/x", homeDirectory: "/"), "/etc/x", "root as home")
    }

    // MARK: - Song display

    func testDisplayScanWarningsRedactsEmbeddedHomePaths() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "\(home)/Music/Broken"),
            originalFolderName: "Broken",
            displayTitle: "Broken",
            scanWarnings: ["Missing mixdown under \(home)/Music/Broken"]
        )

        XCTAssertEqual(
            song.displayScanWarnings(homeDirectory: home),
            ["Missing mixdown under ~/Music/Broken"]
        )
    }

    func testDisplayDryRunPathRedactsHomePrefix() {
        let path = "\(home)/Music/Cubase/Neon Hook/Neon Hook.cpr"

        XCTAssertEqual(
            Song.displayDryRunPath(path, homeDirectory: home),
            "~/Music/Cubase/Neon Hook/Neon Hook.cpr"
        )
        XCTAssertFalse(Song.displayDryRunPath(path, homeDirectory: home).contains(home))
    }

    func testDisplaySidecarNotesReturnsNilWhenAbsent() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Neon"),
            originalFolderName: "Neon",
            displayTitle: "Neon Hook"
        )
        XCTAssertNil(song.displaySidecarNotes())
    }

    func testDisplaySidecarNotesRedactsEmbeddedHomePaths() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "\(home)/Music/Broken"),
            originalFolderName: "Broken",
            displayTitle: "Broken",
            sidecarNotes: "Session notes under \(home)/Music/Broken"
        )

        XCTAssertEqual(
            song.displaySidecarNotes(homeDirectory: home),
            "Session notes under ~/Music/Broken"
        )
    }
}
