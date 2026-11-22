import XCTest
@testable import NikoMusicCore

/// What a preview file name says: its version number, its rank version and its production maturity.
final class PreviewFilenameParserTests: XCTestCase {
    func testParsesVersionNumbers() {
        let cases: [(name: String, expected: Int?, rule: String)] = [
            ("Song v10 mix.wav", 10, "multi-digit version from the trailing token"),
            ("Song v2 mix.wav", 2, "multi-digit version from the trailing token"),
            ("Track v2 v5 bounce.wav", 5, "the rightmost version token wins over earlier digits"),
            ("track_v12-final.wav", 12, "underscore-separated stem"),
            ("Lab-Song-v3-mix.wav", 3, "dash-separated stem"),
            ("Song mix.wav", nil, "no version token"),
            ("Song final bounce.wav", nil, "no version token"),
            ("Song v0.wav", nil, "a non-positive version number is rejected"),
        ]
        for (name, expected, rule) in cases {
            XCTAssertEqual(PreviewFilenameParser.parseVersionNumber(from: name), expected, "\(name): \(rule)")
        }
    }

    func testEffectiveRankVersionTreatsV0PointXAsPreV1() {
        XCTAssertEqual(PreviewFilenameParser.effectiveRankVersion(from: "demo v0.6.mp3"), 0)
        XCTAssertEqual(PreviewFilenameParser.effectiveRankVersion(from: "90s HEART v4 mix.wav"), 4)
    }

    func testFixedPatternsPreserveBoundariesPhrasesAndHighestTier() {
        let cases: [(String, PreviewProductionMaturity)] = [
            ("Song.wav", .none), ("Song_masterpiece.wav", .none),
            ("Song remix.wav", .none), ("Song sessions.wav", .none),
            ("Song SKETCHYY.wav", .sketch), ("Song WIP.wav", .sketch),
            ("Song session-bounce.wav", .sessionBounce), ("Song seshy_bounce.wav", .sessionBounce),
            ("Song sessinbounce.wav", .sessionBounce), ("Song demmo.wav", .demo),
            ("Song production.wav", .prod), ("Song rough mix.wav", .mix),
            ("Song MIXDOWN.wav", .mix), ("Song mastered.wav", .master),
            ("Song demmo MSTR.wav", .master), ("é-master-最终.wav", .master),
            ("Song sketch demo prod mix master.wav", .master)
        ]
        // Repeated use exercises the shared expressions and all precedence branches.
        for _ in 0..<3 {
            for (name, expected) in cases {
                XCTAssertEqual(PreviewProductionMaturity.detect(from: name), expected, name)
            }
        }
    }
}
