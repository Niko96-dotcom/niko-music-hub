import Foundation
@testable import NikoMusicCore
import XCTest

/// The product search against `ReferenceMusicSearch` over generated catalogs: the same songs in the same order with the
/// same scores and match details, whatever fast path a catalog or a query takes.
final class MusicSearchReferenceTests: XCTestCase {
    func testGeneratedCatalogsAndQueriesMatchTheReference() {
        var generator = SearchCaseGenerator(seed: 20_261_221)
        var exactQueries = 0
        var fuzzyQueries = 0
        var emptyAnswers = 0
        for style in SearchCaseGenerator.Style.allCases {
            let songs = generator.songs(count: 150, style: style)
            // An index that grew from an older catalog holds reused and new rows.
            var index = MusicSearchIndex(songs: generator.edited(songs, style: style))
            index.sync(from: songs)
            let reference = ReferenceMusicSearch(songs: songs)
            for _ in 0..<50 {
                let query = generator.query(for: songs)
                let filter = generator.filter()
                let expected = reference.searchResults(query, where: filter)
                XCTAssertEqual(Self.lines(index.searchResults(query, where: filter)), Self.lines(expected), "\(style) \(query.debugDescription)")
                if expected.isEmpty { emptyAnswers += 1 } else if expected[0].details.contains(where: { $0.kind.tier == .fuzzy }) {
                    fuzzyQueries += 1
                } else {
                    exactQueries += 1
                }
            }
        }
        // Each kind of answer has to occur often enough to mean something.
        XCTAssertGreaterThan(exactQueries, 50)
        XCTAssertGreaterThan(fuzzyQueries, 25)
        XCTAssertGreaterThan(emptyAnswers, 15)
    }

    /// Every word of the generator as a title and as a query, whole and cut to its first character: letters that fold to
    /// ASCII, marks that stay attached to an ASCII letter, digits outside ASCII.
    func testEveryWordAgainstEveryWordMatchesTheReference() {
        let words = SearchCaseGenerator.ascii + SearchCaseGenerator.european + SearchCaseGenerator.worldwide
        let songs = words.enumerated().map { index, word in
            Song(folderPath: URL(fileURLWithPath: "/words/\(index)", isDirectory: true), originalFolderName: "", displayTitle: word)
        }
        let index = MusicSearchIndex(songs: songs)
        let reference = ReferenceMusicSearch(songs: songs)
        for query in Set(words + words.map { String($0.prefix(1)) }) {
            XCTAssertEqual(Self.lines(index.searchResults(query)), Self.lines(reference.searchResults(query)), query.debugDescription)
        }
    }

    /// The ASCII paths of `normalize` and `tokens`: every pair of ASCII characters between letters (CR LF is one
    /// separator for the reference), and every word of the generator.
    func testFoldingAndTokensMatchTheReference() {
        let ascii = (0..<128).map { Character(UnicodeScalar(UInt8($0))) }
        let pairs = ascii.flatMap { first in ascii.map { String(["M", first, $0, "x"]) } }
        let words = SearchCaseGenerator.ascii + SearchCaseGenerator.european + SearchCaseGenerator.worldwide
        for text in pairs + words + words.map({ "A-\($0)_z 9" }) {
            XCTAssertEqual(MusicSearchMatcher.normalize(text), ReferenceMusicSearch.normalize(text), text.debugDescription)
            XCTAssertEqual(MusicSearchMatcher.tokens(from: text), ReferenceMusicSearch.tokens(from: text), text.debugDescription)
        }
    }

    /// Broad queries order most of the catalog by title. Titles repeat, differ only in case, or are no plain ASCII text,
    /// and the ranks behind the order follow edits and give way when the locale is another one.
    func testBroadQueriesKeepTheLocalizedTitleOrder() {
        var generator = SearchCaseGenerator(seed: 7)
        for style in SearchCaseGenerator.Style.allCases {
            var songs = generator.songs(count: 400, style: style)
            var index = MusicSearchIndex(songs: songs)
            for round in 0..<3 {
                let reference = ReferenceMusicSearch(songs: songs)
                for query in ["a", "e", "1", "w", "v", "mix", "a e"] {
                    let expected = Self.lines(reference.searchResults(query))
                    XCTAssertEqual(Self.lines(index.searchResults(query)), expected, "\(style) \(query) round \(round)")
                    var elsewhere = index
                    elsewhere.titleRankLocale = Locale(identifier: "tlh_AQ")
                    XCTAssertEqual(Self.lines(elsewhere.searchResults(query)), expected, "\(style) \(query) round \(round), other locale")
                }
                // Round 1 renames songs, round 2 only removes and reorders them, so every rank is a held one.
                songs = round == 0 ? generator.edited(songs, style: style) : songs.reversed().filter { _ in generator.chance(70) }
                index.sync(from: songs)
            }
        }
    }

    func testTitlesAreRankedOnlyWhereTheirOrderIsKnown() {
        for identifier in ["de_DE", "de_AT@collation=phonebook", "en_US", "en_DE"] {
            XCTAssertTrue(MusicSearchIndex.ordersASCIITitles(Locale(identifier: identifier)), identifier)
        }
        for identifier in ["cy_GB", "sq_AL", "uz_UZ", "da_DK", "tlh_AQ"] {
            XCTAssertFalse(MusicSearchIndex.ordersASCIITitles(Locale(identifier: identifier)), identifier)
        }
    }

    /// One line per result: a readable difference instead of a dump of whole songs.
    static func lines(_ results: [MusicSearchResult]) -> [String] {
        results.map { result in
            "\(result.song.id) \(result.score) " + result.details.map { "\($0.queryToken):\($0.kind.rawValue):\($0.score)" }.joined(separator: ",")
        }
    }
}

/// Random catalogs, queries and filters from a fixed seed.
struct SearchCaseGenerator {
    enum Style: CaseIterable {
        /// English file names: every field takes the ASCII paths.
        case ascii
        /// Umlauts and accents that fold to ASCII, composed and decomposed, next to letters that do not (ß, ø, ı).
        case european
        /// Scripts, emoji and number forms that stay outside ASCII after folding.
        case worldwide
        /// Everything at once, so ASCII and other songs share a catalog.
        case mixed
    }

    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    static let ascii = [
        "Neon", "Hook", "Amber", "Moth", "Velvet", "Harbor", "Lena", "Mirror", "Signal", "Golden", "Tide", "Paper", "song", "SONG",
        "final", "Final", "FINAL2", "v3", "v12", "01", "7", "2024", "128bpm", "A", "e", "x", "Demo", "demo", "Remix", "Beat", "rock'n'roll",
    ]
    static let european = [
        "Glühwurm", "GLÜHWURM", "Mädchen", "Straße", "STRASSE", "Über", "schön", "Öl", "Café", "Cafe\u{301}", "Señorita", "naïve", "Bjørn",
        "Łódź", "İstanbul", "Isparta", "ılık", "crème", "Ångström", "œuvre", "Ænima", "ﬁnal", "K\u{212A}elvin", "Zoë", "Müller", "Muller",
    ]
    static let worldwide = [
        "한글", "데모", "한", "夜の歌", "音楽", "Песня", "песня", "ночь", "Τραγούδι", "ς", "مرحبا", "हिन्दी", "ไทย", "🔥", "👩🏽‍🎤", "1️⃣", "🎵Neon", "①", "１２３",
        "²", "𝒜", "e\u{20DD}cho", "a\u{200D}b", "नमस्ते", "한글demo", "Neon夜",
    ]
    private static let separators = [" ", " ", " ", "-", "_", " - ", ".", " (", ")", "  ", "\u{A0}", "&", ""]
    private static let suffixes = ["mix.wav", "master.wav", "v2.wav", "bounce.mp3", "Mixdown.wav", "stems.wav", "ref.aif"]

    // MARK: - Songs

    mutating func songs(count: Int, style: Style) -> [Song] {
        (0..<count).map { index in
            let title = phrase(style, words: 1...3)
            let name = chance(60) ? title : phrase(style, words: 1...3)
            let folder = URL(fileURLWithPath: "/generated/\(index)", isDirectory: true)
            let versions = (0..<below(3)).map { _ -> ProjectVersion in
                let file = "\(chance(70) ? title : phrase(style, words: 1...2)) v\(below(9))" + (chance(50) ? ".cpr" : ".als")
                return ProjectVersion(filePath: folder.appendingPathComponent(file), fileName: file, modifiedAt: .distantPast)
            }
            let previews = (0..<below(4)).map { _ -> PreviewCandidate in
                let file = "\(chance(70) ? title : phrase(style, words: 1...3)) \(pick(Self.suffixes))"
                return PreviewCandidate(filePath: folder.appendingPathComponent(file), fileName: file, folderRole: .mixdown,
                                        modifiedAt: .distantPast, detectedRole: .mainMix)
            }
            return Song(
                folderPath: folder, originalFolderName: name, displayTitle: title,
                projectVersions: versions, previewCandidates: previews,
                scanWarnings: chance(15) ? ["No project files (.cpr or .als) found"] : [],
                sidecarNotes: chance(15) ? phrase(style, words: 2...6) : nil,
                virtualTitle: chance(10) ? phrase(style, words: 0...3) : nil,
                aliases: (0..<(chance(25) ? 1 + below(2) : 0)).map { _ in phrase(style, words: 0...2) },
                appNote: chance(15) ? phrase(style, words: 1...6) : nil,
                collaboratorNames: chance(20) ? [phrase(style, words: 1...2)] : [],
                workflowStatus: chance(40) ? pick(ProjectWorkflowStatus.allCases) : nil
            )
        }
    }

    /// The catalog as it was before some edits: songs missing, others with another title, note or order.
    mutating func edited(_ songs: [Song], style: Style) -> [Song] {
        var edited = songs.filter { _ in chance(80) }
        for index in edited.indices where chance(20) {
            if chance(50) { edited[index].virtualTitle = phrase(style, words: 1...2) } else { edited[index].appNote = phrase(style, words: 1...3) }
        }
        if chance(50) { edited.reverse() }
        return edited
    }

    private mutating func phrase(_ style: Style, words: ClosedRange<Int>) -> String {
        var text = ""
        for index in 0..<(words.lowerBound + below(words.count)) {
            if index > 0 { text += pick(Self.separators) }
            text += word(style)
        }
        return text
    }

    private mutating func word(_ style: Style) -> String {
        switch style {
        case .ascii: pick(Self.ascii)
        case .european: chance(50) ? pick(Self.european) : pick(Self.ascii)
        case .worldwide: chance(60) ? pick(Self.worldwide) : pick(Self.ascii)
        case .mixed: chance(70) ? pick(Self.ascii) : chance(50) ? pick(Self.european) : pick(Self.worldwide)
        }
    }

    // MARK: - Queries

    /// What people type: words of the catalog (whole, cut, misspelled, in another case), single characters, several
    /// words, text that is nowhere, and queries without a token.
    mutating func query(for songs: [Song]) -> String {
        switch below(20) {
        case 0: return pick(["", "   ", "\n", "-", "( )", "🔥", "..."])
        case 1: return pick(["zzzz", "qqxw", "Łżź", "없음", "zzzz neon", "neon zzzz"])
        case 2, 3: return String(token(from: songs).prefix(1))
        default: return (0..<(1 + below(4) / 2 + below(4) / 3)).map { _ in mangled(token(from: songs)) }.joined(separator: pick([" ", " ", "-", "  "]))
        }
    }

    private mutating func token(from songs: [Song]) -> String {
        let song = pick(songs)
        let texts = [song.effectiveDisplayTitle, song.originalFolderName, song.appNote ?? "", song.sidecarNotes ?? ""]
            + song.aliases + song.collaboratorNames + song.previewCandidates.map(\.fileName) + song.projectVersions.map(\.fileName)
            + song.scanWarnings + (song.workflowStatus.map { [$0.searchableText] } ?? [])
        let words = pick(texts).split(whereSeparator: \.isWhitespace).map(String.init)
        return words.isEmpty ? "neon" : pick(words)
    }

    private mutating func mangled(_ word: String) -> String {
        var characters = Array(word)
        guard characters.count > 1 else { return word }
        let position = below(characters.count - 1)
        switch below(12) {
        case 0: characters.swapAt(position, position + 1)
        case 1: characters.remove(at: position)
        case 2: characters.insert(pick(Array("aeiouxn1ü한")), at: position)
        case 3: characters[position] = pick(Array("aeiouxn1é"))
        case 4: characters = Array(characters[position...])
        case 5, 6: characters = Array(characters[...position])
        case 7: return word.uppercased()
        case 8: return word.lowercased()
        case 9: characters = characters.filter { !"aeiou".contains($0) }
        default: break
        }
        return String(characters)
    }

    mutating func filter() -> @Sendable (Song) -> Bool {
        switch below(6) {
        case 0: { $0.workflowStatus != nil }
        case 1: { !$0.previewCandidates.isEmpty }
        case 2: { $0.folderPath.lastPathComponent.hasSuffix("7") }
        default: { _ in true }
        }
    }

    // MARK: - Randomness (SplitMix64)

    mutating func below(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(bound))
    }

    mutating func chance(_ percent: Int) -> Bool { below(100) < percent }

    mutating func pick<Value>(_ values: [Value]) -> Value { values[below(values.count)] }
}
