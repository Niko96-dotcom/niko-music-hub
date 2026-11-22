import XCTest
@testable import NikoMusicCore

final class CPRVersionDetectorTests: XCTestCase {
    func testLatestCPRUsesModificationDateNotFilenameVersion() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let old = dir.appendingPathComponent("Song v99.cpr")
        let recent = dir.appendingPathComponent("Song.cpr")
        try Data().write(to: old)
        try Data().write(to: recent)

        let oldDate = Date(timeIntervalSince1970: 1_000)
        let recentDate = Date(timeIntervalSince1970: 2_000)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: recent.path)

        let detector = ProjectVersionDetector()
        let versions = try detector.detectVersions(in: dir)
        let latest = try XCTUnwrap(detector.latestCPR(from: versions))
        XCTAssertEqual(latest.fileName, "Song.cpr")
    }

    func testParsesVersionNumbersFromProjectFileNames() {
        // Each group is one rule; the rule names the case in the failure message.
        let groups: [(rule: String, cases: [(String, Int?)])] = [
            ("an explicit version", [("Neon Hook v3.cpr", 3)]),
            ("a bare year or timestamp is not a version", [
                ("Song 2024.cpr", nil), ("Song 1998.cpr", nil), ("Song 175705.cpr", nil), ("Song mix.cpr", nil),
            ]),
            ("a small bare version is kept", [("Song 3.cpr", 3), ("Radio-04.cpr", 4), ("Song_12.cpr", 12)]),
            ("an explicit version wins over a date suffix", [
                ("Song v3 2024.cpr", 3), ("Song v3 2024-09-04.cpr", 3), ("Song v3 [2026-09-04 175705].cpr", 3),
            ]),
            ("a large explicit version is kept", [("Song v175705.cpr", 175705), ("Song v99.cpr", 99)]),
            ("a date-only suffix is not a version", [
                ("Song 2026-09-04.cpr", nil), ("Song 2026-09-04 175705.cpr", nil), ("Song [2026-09-04 175705].cpr", nil),
            ]),
            ("a small bare version before a date suffix", [("Song 3 2026-09-04.cpr", 3), ("Song 3 175705.cpr", 3)]),
            ("an explicit version with a date, in any case", [
                ("Song v3 2026-09-04.cpr", 3), ("Song V3 2026-09-04.cpr", 3), ("Song V3.cpr", 3), ("Song v3 175705.cpr", 3),
            ]),
            ("compact date and timestamp suffixes are not versions", [
                ("Song 20260904.cpr", nil), ("Song 2026-09-04 175705.cpr", nil),
            ]),
            ("a non-trailing date is not a version", [("Song 2026-09-04 mix.cpr", nil), ("Song 3 2026-09-04 mix.cpr", 3)]),
            ("a prefix date is not a version", [("2026-09-04 Song.cpr", nil), ("2026-09-04 Song 3.cpr", 3)]),
            ("a bracket date with a trailing word is not a version", [
                ("Song [2026-09-04] mix.cpr", nil), ("Song 3 [2026-09-04] mix.cpr", 3), ("Song [2026-09-04 175705] mix.cpr", nil),
            ]),
            ("day-first dates and BPM are not versions", [
                ("Beat 140 BPM.cpr", nil), ("Beat_92bpm.cpr", nil), ("Song 04-09-2026.cpr", nil), ("Song 04_09_26.cpr", nil),
                ("Beat 140 BPM 3.cpr", 3), ("Song 3 04-09-2026.cpr", 3), ("Song-02.cpr", 2),
            ]),
        ]
        for (rule, cases) in groups {
            for (name, expected) in cases {
                XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: name), expected, "\(name): \(rule)")
            }
        }
    }
}
