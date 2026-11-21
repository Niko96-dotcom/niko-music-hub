import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class SkippedEntrySearchMatcherTests: XCTestCase {
    func testAccentedLabelKeepsExactAndFuzzyRanking() throws {
        let entry = SkippedScanEntry(
            kind: .nonFolderAtRoot,
            label: "Café Déjà-vu.wav",
            reason: SkippedScanEntry.standardNonFolderAtRootReason
        )

        let exact = try XCTUnwrap(SkippedEntrySearchMatcher.search("CAFE", in: [entry]).first)
        XCTAssertEqual(exact.details.map(\.kind), [.labelPrefix])
        XCTAssertEqual(exact.score, 90)

        let fuzzy = try XCTUnwrap(SkippedEntrySearchMatcher.search("cfdjv", in: [entry]).first)
        XCTAssertEqual(fuzzy.details.map(\.kind), [.fuzzyLabel])
        XCTAssertEqual(fuzzy.score, 12)
        XCTAssertTrue(SkippedEntrySearchMatcher.search("vjd fc", in: [entry]).isEmpty)
        XCTAssertTrue(SkippedEntrySearchMatcher.search("cafe missing", in: [entry]).isEmpty)
    }

    func testFuzzyMatchRejectsSpreadLettersAndExactReasonRanksAboveFuzzyLabel() throws {
        let spread = SkippedScanEntry(
            kind: .unreadableChild,
            label: "Drum Edits Mono",
            reason: "cannot read folder"
        )
        XCTAssertTrue(SkippedEntrySearchMatcher.search("demo", in: [spread]).isEmpty)

        let reasonHit = SkippedScanEntry(
            kind: .unreadableChild,
            label: "Drum Edits Mono",
            reason: "demo bounce unreadable"
        )
        let match = try XCTUnwrap(SkippedEntrySearchMatcher.search("demo", in: [reasonHit]).first)
        XCTAssertEqual(match.details.map(\.kind), [.reasonContains])
        XCTAssertEqual(match.score, 55)
    }

    func testFindsLooseFileByLabelToken() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])

        let matches = SkippedEntrySearchMatcher.search("LOOSE_FILE.txt", in: result.skippedEntries)
        XCTAssertEqual(matches.first?.entry.label, "LOOSE_FILE.txt")
        XCTAssertFalse(matches.contains(where: { $0.entry.label == "README.md" }))
        XCTAssertTrue(matches.first?.matchSummary.contains("skipped label") == true)
    }

    func testFindsLooseFileByNormalizedLabelQuery() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])

        let matches = SkippedEntrySearchMatcher.search("loose file", in: result.skippedEntries)
        XCTAssertEqual(matches.first?.entry.label, "LOOSE_FILE.txt")
    }

    func testFindsLooseFileByFuzzyLabelSubsequence() throws {
        try CubaseFixtures.ensureGenerated()
        let result = try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot])

        let matches = SkippedEntrySearchMatcher.search("lse fle", in: result.skippedEntries)
        XCTAssertEqual(matches.map(\.entry.label), ["LOOSE_FILE.txt"])
        XCTAssertTrue(matches.first?.matchSummary.contains("fuzzy skipped label") == true)
    }

    func testAllTokensMustMatchAcrossLabelAndReason() {
        let entry = SkippedScanEntry(
            kind: .nonFolderAtRoot,
            label: "LOOSE_FILE.txt",
            reason: "not a song folder at archive root"
        )
        XCTAssertTrue(SkippedEntrySearchMatcher.search("LOOSE_FILE missing", in: [entry]).isEmpty)
        XCTAssertFalse(SkippedEntrySearchMatcher.search("LOOSE_FILE root", in: [entry]).isEmpty)
    }

    func testGenericFileTokenDoesNotMatchUnrelatedSkippedReadme() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])

        let matches = SkippedEntrySearchMatcher.search("file", in: result.skippedEntries)
        XCTAssertEqual(matches.map(\.entry.label), ["LOOSE_FILE.txt"])
    }

    func testGenericFolderTokenDoesNotMatchAllRootSkippedEntries() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])

        XCTAssertTrue(SkippedEntrySearchMatcher.search("folder", in: result.skippedEntries).isEmpty)
    }
}
