import Foundation
import XCTest
@testable import NikoMusicCore

/// `MusicSearchMatcher`: normalization, subsequence and edit-distance fuzzy matching, and token conjunction.
final class MusicSearchMatcherTests: XCTestCase {
    // MARK: - Fuzzy matching

    func testBoundedEditDistance() {
        let cases: [(lhs: String, rhs: String, max: Int, expected: Int, rule: String)] = [
            ("neon", "noen", 2, 1, "a typo"),
            ("", "", 1, 0, "both operands empty"),
            ("", "a", 1, 1, "an empty left operand"),
            ("ab", "", 2, 2, "an empty right operand"),
        ]
        for (lhs, rhs, max, expected, rule) in cases {
            XCTAssertEqual(MusicSearchMatcher.boundedEditDistance(lhs, rhs, max: max), expected, "\(lhs)/\(rhs): \(rule)")
        }
    }

    func testBoundedWindowRetainsTightMatchRejectsSpread() {
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "abc"))
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "aXbXc"))
        // Bound is 2*3=6; aXXXbXXXc spans 9 and must be rejected.
        XCTAssertFalse(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "aXXXbXXXc"))
    }

    // MARK: - Conjunction

    func testConjunctionPreservesEveryDetailAndRequiresEveryToken() {
        let folder = URL(fileURLWithPath: "/fixture-only/Original Session")
        let song = Song(
            folderPath: folder, originalFolderName: "Original Session", displayTitle: "Old Title",
            projectVersions: [ProjectVersion(filePath: folder.appendingPathComponent("Arrangement v3.cpr"),
                fileName: "Arrangement v3.cpr", modifiedAt: .distantPast)],
            previewCandidates: [PreviewCandidate(filePath: folder.appendingPathComponent("Bounce mix.wav"),
                fileName: "Bounce mix.wav", folderRole: .mixdown, modifiedAt: .distantPast, detectedRole: .mainMix)],
            scanWarnings: ["Missing reference"], sidecarNotes: "Alternate chorus",
            virtualTitle: "  Glühwurm Neon  ", aliases: ["Summer Demo"], appNote: "Approval pending",
            collaboratorNames: ["María Klein"], workflowStatus: .waitingFeedback
        )
        // Include hits in every field, fuzzy hits, duplicate tokens, and misses in either position.
        let tokens = ["gluhwurm", "neon", "glhwrm", "summer", "smmer", "maria", "mrkl",
                      "waiting", "original", "orgnl", "arrangement", "arrngmnt", "bounce",
                      "bncmx", "missing", "mssng", "approval", "apprvl", "chorus", "chrs", "zzzz"]
        let singles = tokens.map { MusicSearchMatcher.matchDetails(song: song, queryTokens: [$0]) }
        for first in tokens.indices {
            for second in tokens.indices {
                let expected = singles[first].isEmpty || singles[second].isEmpty
                    ? [] : singles[first] + singles[second]
                XCTAssertEqual(MusicSearchMatcher.matchDetails(song: song,
                    queryTokens: [tokens[first], tokens[second]]), expected)
            }
        }
        XCTAssertEqual(MusicSearchMatcher.matchDetails(song: song, queryTokens: []), [])
        XCTAssertEqual(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["neon", "zzzz", "maria"]), [])
        XCTAssertEqual(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["neon", "maria", "zzzz"]), [])
        XCTAssertEqual(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["", "neon"]), [])
    }
}
