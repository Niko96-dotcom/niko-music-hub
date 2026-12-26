import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// A scan parses each file name once and passes the facts through role detection and ranking. Roles, scores,
/// reasons and order must stay what the old code gives (`ReferencePreviewRanking`).
final class PreviewFilenameFactsTests: XCTestCase {
    private static let words = [
        "Amber", "Night", "Drive", "The", "Master", "Plan", "Old", "Friends", "404", "99", "Bass", "Vocal", "Vocaloid",
        "Drums", "Café", "Cafe\u{301}", "MÜNCHEN", "夜", "obsess", "bounced", "rough", "mixx", "through", "ma\u{17F}ter", "\u{212A}it",
        "official", "music", "video", "lyric", "bpm", "120", "0123456789abcdef0123456789abcdef", "a", "É", "mix\u{301}",
    ]
    private static let labels = [
        "mix", "MIX", "Mixdown", "mixed", "master", "mastered", "mastering", "mstr", "prod", "production", "produce", "demo",
        "demmo", "session bounce", "sesh bounce", "seshy bounce", "sess bounce", "sessin bounce", "sessionbounce", "sbounce",
        "bounce", "bounced", "session", "sesh", "sketch", "sketchyy", "rough mix", "rough", "wip", "idea", "preview", "final",
        "instr", "instrumental", "acapella", "a cappella", "vocals", "vox only", "drums only", "drum", "perc", "kit only", "stems",
        "stem", "ref", "reference", "test", "temp", "old", "backup", "cover", "NO LIM", "no_clip", "no master", "unlimited",
        "premaster", "pre-master", "unmastered", "for mastering", "for ableton", "for cubase", "v1", "V2", "v0.6", "v3.1",
        "version 4", "v12", "official video", "Lyrics Video", "_24", "01-02", "[2026-09-04 175705]",
    ]
    private static let tags = [
        "Bass", "FX", "Vocals", "Cover", "Keys", "Synth", "writer x writer", "Day one 4", "drums, bass", "Strings", "ft. Mia", "",
    ]
    private static let separators = [" ", " ", " ", "_", "-", " - ", " – ", "—", "  ", ".", ", ", " (", ") ", "\r\n", "\u{A0}", "/", "\u{301}"]
    private static let endings = [".wav", ".wav", ".wav", ".mp3", ".aif", ".flac", ".WAV", ".mix", ".demo.m4a", "", ".", ".wav.wav", ". mix"]

    private func name(_ generator: inout SeededGenerator) -> String {
        if Int.random(in: 0..<40, using: &generator) == 0 {
            let scalars = (0..<Int.random(in: 0...30, using: &generator)).map { _ in
                Character(Unicode.Scalar(UInt8.random(in: 0...127, using: &generator)))
            }
            return String(scalars)
        }
        var name = ""
        if Bool.random(using: &generator) {
            name = Self.words.randomElement(using: &generator)! + [" - ", " – ", " -", "-"].randomElement(using: &generator)!
        }
        for index in 0..<Int.random(in: 1...6, using: &generator) {
            if index > 0 { name += Self.separators.randomElement(using: &generator)! }
            switch Int.random(in: 0..<10, using: &generator) {
            case 0..<4: name += Self.words.randomElement(using: &generator)!
            case 4..<9: name += Self.labels.randomElement(using: &generator)!
            default: name += "(" + Self.tags.randomElement(using: &generator)! + ")"
            }
        }
        if Int.random(in: 0..<8, using: &generator) == 0 { name = name.uppercased() }
        return name + Self.endings.randomElement(using: &generator)!
    }

    func testRolesAndMaturityMatchTheOldCodeForGeneratedNames() {
        var generator = SeededGenerator(seed: 9)
        var maturities: Set<PreviewProductionMaturity> = []
        var roles: Set<PreviewDetectedRole> = []
        for _ in 0..<5_000 {
            let name = name(&generator)
            let maturity = PreviewProductionMaturity.detect(from: name)
            let role = PreviewCandidateDetector.detectedRole(from: name)
            XCTAssertEqual(maturity, ReferencePreviewRanking.maturity(from: name), name.debugDescription)
            XCTAssertEqual(role, ReferencePreviewRanking.detectedRole(from: name), name.debugDescription)
            maturities.insert(maturity)
            roles.insert(role)
        }
        XCTAssertEqual(maturities, Set(PreviewProductionMaturity.allCases))
        XCTAssertEqual(roles, [.mainMix, .master, .instrumental, .acapella, .stems, .unknown])
    }

    func testRankingMatchesTheOldRankerForGeneratedSongs() {
        var generator = SeededGenerator(seed: 10)
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let durations: [Double?] = [nil, 0.5, 29.9, 30, 132, 132, 600, 601]
        let titles = [["amber", "night"], ["drive"], ["404", "plan"], []]
        var identities = 0
        for round in 0..<600 {
            // Names repeat in other folders and with other endings, so the last tie-breaks decide too.
            let names = (0..<Int.random(in: 1...6, using: &generator)).map { _ in name(&generator) }
            let candidates = (0..<Int.random(in: 1...9, using: &generator)).map { index -> PreviewCandidate in
                let fileName = names.randomElement(using: &generator)!
                if PreviewSongIdentity.parse(fileName) != nil { identities += 1 }
                return PreviewCandidate(
                    filePath: URL(fileURLWithPath: "/Volumes/Music/Song \(round)/\(index)").appendingPathComponent(fileName),
                    fileName: fileName,
                    folderRole: [.root, .mixdown, .mixdown, .other, .samples, .stems].randomElement(using: &generator)!,
                    modifiedAt: day.addingTimeInterval(Double(Int.random(in: 0...3, using: &generator)) * 0.25),
                    detectedRole: PreviewCandidateDetector.detectedRole(from: fileName),
                    fileExtension: ["wav", "wav", "mp3", "flac", "xyz"].randomElement(using: &generator)!,
                    detectedVersionNumber: PreviewFilenameParser.parseVersionNumber(from: fileName),
                    durationSeconds: durations.randomElement(using: &generator)!
                )
            }
            let context: PreviewRankingProjectContext? = Int.random(in: 0..<4, using: &generator) == 0 ? nil : .init(
                anchorCPRVersion: [nil, 0, 1, 2, 5].randomElement(using: &generator)!,
                titleTokens: titles.randomElement(using: &generator)!
            )
            let ranked = PreviewConfidenceRanker().rank(candidates, projectContext: context)
            XCTAssertEqual(ranked, ReferencePreviewRanking.rank(candidates, projectContext: context), "round \(round)")
        }
        XCTAssertGreaterThan(identities, 250)
    }
}
