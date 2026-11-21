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

    func testParsesVersionNumberFromFilename() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Neon Hook v3.cpr"), 3)
    }

    func testIgnoresBareYearAndTimestampTokens() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 2024.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 1998.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 175705.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song mix.cpr"))
    }

    func testRetainsSmallBareVersions() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Radio-04.cpr"), 4)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song_12.cpr"), 12)
    }

    func testPrefersExplicitVersionOverDateSuffix() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v3 2024.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v3 2024-09-04.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v3 [2026-09-04 175705].cpr"), 3)
    }

    func testRetainsLargeExplicitVersion() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v175705.cpr"), 175705)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v99.cpr"), 99)
    }

    func testDateOnlySuffixIsNotVersion() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 2026-09-04.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 2026-09-04 175705.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song [2026-09-04 175705].cpr"))
    }

    func testSmallBareVersionBeforeDateSuffix() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3 2026-09-04.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3 175705.cpr"), 3)
    }

    func testExplicitVersionWithDateInAnyCase() {
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v3 2026-09-04.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song V3 2026-09-04.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song V3.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song v3 175705.cpr"), 3)
    }

    func testCompactDateAndTimestampSuffixesAreNotVersions() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 20260904.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 2026-09-04 175705.cpr"))
    }

    func testNonTrailingDateIsNotVersion() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 2026-09-04 mix.cpr"))
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3 2026-09-04 mix.cpr"), 3)
    }

    func testPrefixDateIsNotVersion() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "2026-09-04 Song.cpr"))
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "2026-09-04 Song 3.cpr"), 3)
    }

    func testBracketDateWithTrailingWordIsNotVersion() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song [2026-09-04] mix.cpr"))
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3 [2026-09-04] mix.cpr"), 3)
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song [2026-09-04 175705] mix.cpr"))
    }

    func testDayFirstDatesAndBPMAreNotVersions() {
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Beat 140 BPM.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Beat_92bpm.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 04-09-2026.cpr"))
        XCTAssertNil(ProjectVersionDetector.parseVersionNumber(from: "Song 04_09_26.cpr"))
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Beat 140 BPM 3.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song 3 04-09-2026.cpr"), 3)
        XCTAssertEqual(ProjectVersionDetector.parseVersionNumber(from: "Song-02.cpr"), 2)
    }
}
