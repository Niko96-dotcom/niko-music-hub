import Foundation
import XCTest
@testable import NikoMusicCore

/// `MusicSearchMatcher`: normalization, subsequence and edit-distance fuzzy matching, and token conjunction.
final class MusicSearchMatcherTests: XCTestCase {
    // MARK: - Normalization

    func testNormalizationMatchesUnicodeReference() {
        // Deliberately stable: en_US_POSIX folding plus plain .lowercased()
        // keeps ASCII I/i parity under a Turkish host, while preserving
        // embedded controls (plain lowercasing does not truncate at NUL).
        let stableLocale = Locale(identifier: "en_US_POSIX")
        func reference(_ value: String) -> String {
            value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: stableLocale)
                .lowercased().filter { $0.isLetter || $0.isNumber }
        }
        // Hardcoded behavior guards independent of the reference helper:
        // ASCII I/i parity, control stripping without truncation, diacritics.
        XCTAssertEqual(MusicSearchMatcher.normalize("I"), "i")
        XCTAssertEqual(MusicSearchMatcher.normalize("i"), "i")
        XCTAssertEqual(MusicSearchMatcher.normalize("NEON MIX"), "neonmix")
        XCTAssertEqual(MusicSearchMatcher.normalize("\r\n\t\0 A1"), "a1")
        XCTAssertEqual(MusicSearchMatcher.normalize("A\0Z9\r\n"), "az9")
        XCTAssertEqual(MusicSearchMatcher.normalize("Glühwurm"), "gluhwurm")
        XCTAssertEqual(MusicSearchMatcher.normalize("Café"), "cafe")
        let corpus = ["", "NEON Hook_v3-MIX.wav", "Glühwurm", "İ I ı i", "Straße", "Σ σ ς",
                      "한글 데모 １２３", "中文音乐", "مرحبا ١٢٣", "cafe\u{301}", "a\u{200D}b",
                      "𝒜①²", "👩🏽‍🎤", "\r\n\t\0 A1", "A\u{FE0F}", "1️⃣", "\u{0301}A"]
        for text in corpus {
            XCTAssertEqual(MusicSearchMatcher.normalize(text), reference(text), text)
        }
        // Every ASCII value, including controls and CRLF grapheme boundaries.
        let ascii = String(String.UnicodeScalarView((0..<128).compactMap(UnicodeScalar.init)))
        XCTAssertEqual(MusicSearchMatcher.normalize(ascii), reference(ascii))
        for value in 0..<128 {
            let text = "A\(UnicodeScalar(value)!)Z9\r\n"
            XCTAssertEqual(MusicSearchMatcher.normalize(text), reference(text))
        }
        // Deterministic mixed Unicode samples exercise the unchanged fallback as well
        // as characters that become ASCII only after locale/diacritic folding.
        for base in stride(from: 0, to: 0x110000, by: 997) {
            let scalars = (base..<min(base + 12, 0x110000)).compactMap(UnicodeScalar.init)
            let text = "Mix_" + String(String.UnicodeScalarView(scalars)) + "_V3"
            XCTAssertEqual(MusicSearchMatcher.normalize(text), reference(text))
        }
    }
    func testTurkishLettersUseStableMappingNotTurkishHostMapping() {
        // ASCII I stays "i" even though an explicit Turkish folding exposes
        // the dotless-"ı" host risk; the "İ I ı i" corpus entry therefore
        // intentionally differs from a Turkish-host mapping.
        XCTAssertEqual(MusicSearchMatcher.normalize("I"), "i")
        let turkishFolded = "I".folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "tr_TR")
        )
        XCTAssertTrue(turkishFolded.contains("ı"), "expected tr_TR to expose dotless-I risk, got: \(turkishFolded)")
        let stable = MusicSearchMatcher.normalize("İ I ı i")
        let turkishMapped = "İ I ı i".folding(
            options: [.diacriticInsensitive, .caseInsensitive],
            locale: Locale(identifier: "tr_TR")
        ).lowercased().filter { $0.isLetter || $0.isNumber }
        XCTAssertNotEqual(stable, turkishMapped, "stable POSIX mapping must differ from tr_TR for Turkish I corpus")
    }
    func testSubsequenceMatchesCharacterReferenceIncludingGraphemeBoundaries() {
        func reference(_ needle: String, _ haystack: String) -> Bool {
            var remaining = haystack[...]
            for character in needle {
                guard let match = remaining.firstIndex(of: character) else { return false }
                remaining = remaining[remaining.index(after: match)...]
            }
            return true
        }
        let values = ["", "ab", "abc", "axbyc", "a\r\nb", "a\0b", "\r\n", "\rX\n",
                      "a\u{0301}b", "ábc", "a\u{200D}b", "🙂ab", "Glühwurm", "glhwrm",
                      "123", "1️⃣", "한글", "한", "Mix WAV", "mxwv", "a-b-c"]
        for needle in values {
            for haystack in values {
                XCTAssertEqual(MusicSearchMatcher.isSubsequence(needle, in: haystack),
                               reference(needle, haystack), "\(needle) in \(haystack)")
            }
        }
    }

    // MARK: - Fuzzy matching

    func testTokenCannotSpanUnrelatedMetadataFields() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/search-fixture"),
            originalFolderName: "Ver",
            displayTitle: "Be",
            aliases: ["Ly"]
        )
        XCTAssertTrue(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["beverly"]).isEmpty)
        XCTAssertFalse(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["be", "ly"]).isEmpty)
    }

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

    func testTypoMatchesSongTitle() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Neon Hook", isDirectory: true),
            originalFolderName: "Neon Hook",
            displayTitle: "Neon Hook"
        )
        let details = MusicSearchMatcher.matchDetails(song: song, queryTokens: ["noen"])
        XCTAssertEqual(details.first?.kind, .fuzzyTitle)
        XCTAssertFalse(MusicSearchMatcher.matchDetails(song: song, queryTokens: ["hooj"]).isEmpty)
    }

    func testTypoAcrossWordBoundaryMatchesLongTitle() {
        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/Track 01", isDirectory: true),
            originalFolderName: "Track 01",
            displayTitle: "My Song Remix"
        )
        let details = MusicSearchMatcher.matchDetails(song: song, queryTokens: ["mysnog"])
        XCTAssertEqual(details.first?.kind, .fuzzyTitle)
    }

    func testBoundedWindowRetainsTightMatchRejectsSpread() {
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "abc"))
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "aXbXc"))
        // Bound is 2*3=6; aXXXbXXXc spans 9 and must be rejected.
        XCTAssertFalse(MusicSearchMatcher.isSubsequenceWithinBound("abc", in: "aXXXbXXXc"))
        // Every bounded hit is a true subsequence.
        XCTAssertTrue(MusicSearchMatcher.isSubsequence("abc", in: "aXXXbXXXc"))
        XCTAssertTrue(MusicSearchMatcher.isSubsequence("abc", in: "aXbXc"))
    }

    func testLaterStartSucceedsAfterEarlyOverBoundFailure() {
        // Needle "az" has bound 4. The first 'a' sees no 'z' in its window,
        // but the second 'a' is immediately followed by 'z'.
        let haystack = "a" + String(repeating: "x", count: 10) + "az"
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("az", in: haystack))
        // Early over-bound distance alone must not match.
        XCTAssertFalse(MusicSearchMatcher.isSubsequenceWithinBound("az", in: "a" + String(repeating: "x", count: 10) + "z"))
    }

    func testLongRepeatedStringsWithTrailingZ() {
        let haystack = String(repeating: "a", count: 5000) + String(repeating: "b", count: 5000) + "z"
        // No 'a'..'b'..'z' fits in bound 6, so false — and the bounded scan stays linear.
        XCTAssertFalse(MusicSearchMatcher.isSubsequenceWithinBound("abz", in: haystack))
        // A tight trailing match still succeeds.
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("abz", in: haystack + "abz"))
    }

    func testBoundedUnicodePath() {
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("éa", in: "éa"))
        XCTAssertFalse(MusicSearchMatcher.isSubsequenceWithinBound("éa", in: "é" + String(repeating: "x", count: 10) + "a"))
        let haystack = "é" + String(repeating: "x", count: 10) + "éa"
        XCTAssertTrue(MusicSearchMatcher.isSubsequenceWithinBound("éa", in: haystack))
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
