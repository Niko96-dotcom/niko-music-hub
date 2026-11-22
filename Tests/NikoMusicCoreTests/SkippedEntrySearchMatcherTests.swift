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

    func testAllTokensMustMatchAcrossLabelAndReason() {
        let entry = SkippedScanEntry(
            kind: .nonFolderAtRoot,
            label: "LOOSE_FILE.txt",
            reason: "not a song folder at archive root"
        )
        XCTAssertTrue(SkippedEntrySearchMatcher.search("LOOSE_FILE missing", in: [entry]).isEmpty)
        XCTAssertFalse(SkippedEntrySearchMatcher.search("LOOSE_FILE root", in: [entry]).isEmpty)
    }

    func testFixtureArchiveSkippedEntryQueries() throws {
        try CubaseFixtures.ensureGenerated()
        let skipped = try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot]).skippedEntries

        let byLabel = SkippedEntrySearchMatcher.search("LOOSE_FILE.txt", in: skipped)
        XCTAssertEqual(byLabel.first?.entry.label, "LOOSE_FILE.txt", "label token")
        XCTAssertFalse(byLabel.contains(where: { $0.entry.label == "README.md" }), "label token")
        XCTAssertTrue(byLabel.first?.matchSummary.contains("skipped label") == true, "label token")

        XCTAssertEqual(SkippedEntrySearchMatcher.search("loose file", in: skipped).first?.entry.label, "LOOSE_FILE.txt",
                       "normalized label query")

        let fuzzy = SkippedEntrySearchMatcher.search("lse fle", in: skipped)
        XCTAssertEqual(fuzzy.map(\.entry.label), ["LOOSE_FILE.txt"], "fuzzy label subsequence")
        XCTAssertTrue(fuzzy.first?.matchSummary.contains("fuzzy skipped label") == true, "fuzzy label subsequence")

        XCTAssertEqual(SkippedEntrySearchMatcher.search("file", in: skipped).map(\.entry.label), ["LOOSE_FILE.txt"],
                       "a generic file token does not match the unrelated skipped README")
        XCTAssertTrue(SkippedEntrySearchMatcher.search("folder", in: skipped).isEmpty,
                      "a generic folder token does not match every root skipped entry")
    }
}
