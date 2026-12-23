import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class MusicSearchIndexTests: XCTestCase {
    // MARK: - Fixture archive

    func testFixtureArchiveQueries() throws {
        try CubaseFixtures.ensureGenerated()
        let songs = try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot]).songs
        var rebuilt = MusicSearchIndex()
        rebuilt.rebuild(from: songs)
        XCTAssertEqual(rebuilt.search("Neon Hook").count, 1, "title, after rebuild")
        XCTAssertFalse(rebuilt.search("Neon Hook v3").isEmpty, "mixdown file name, after rebuild")

        let index = MusicSearchIndex(songs: songs)
        for (query, rule) in [("hook neon", "words in any order"), ("neon-hook", "punctuation-insensitive")] {
            XCTAssertEqual(index.search(query).count, 1, "\(query): \(rule)")
        }
        let firstTitles: [(query: String, title: String, rule: String)] = [
            ("ranking preview", "Lab Song", "words in any order"),
            ("project", "Broken Folder Example", "a scan warning token"),
            ("only", "Broken Folder Example", "a sidecar notes token"),
        ]
        for (query, title, rule) in firstTitles {
            XCTAssertEqual(index.search(query).first?.displayTitle, title, "\(query): \(rule)")
        }
        let fuzzy: [(query: String, title: String, field: String, notFuzzyText: Bool)] = [
            ("prjct fnd", "Broken Folder Example", "fuzzy scan warning", true),
            ("nts nly", "Broken Folder Example", "fuzzy song note", false),
            ("brkn fld", "Broken Folder Example", "fuzzy folder", true),
            ("neohkv2", "Neon Hook", "fuzzy project file", true),
            ("ranking lab v3 mx", "Lab Song", "fuzzy preview file", true),
        ]
        for (query, title, field, notFuzzyText) in fuzzy {
            let matches = index.searchResults(query)
            XCTAssertGreaterThanOrEqual(matches.count, 1, query)
            XCTAssertEqual(matches.first?.song.displayTitle, title, query)
            XCTAssertTrue(matches.first?.matchSummary.contains(field) == true, "\(query): summary names \(field)")
            if notFuzzyText {
                XCTAssertFalse(matches.first?.matchSummary.contains("fuzzy text") == true, "\(query): no fuzzy text")
            }
        }
    }

    // MARK: - Match summaries

    func testMatchSummaryNamesTheMatchedField() {
        func song(_ folder: String, title: String? = nil, sidecarNotes: String? = nil, warnings: [String] = [],
                  versions: [ProjectVersion] = [], previews: [PreviewCandidate] = []) -> Song {
            Song(folderPath: URL(fileURLWithPath: "/tmp/\(folder)"), originalFolderName: folder, displayTitle: title ?? folder,
                 projectVersions: versions, previewCandidates: previews, scanWarnings: warnings, sidecarNotes: sidecarNotes)
        }
        let previewOnly = PreviewCandidate(
            filePath: URL(fileURLWithPath: "/tmp/Other/Mixdown/alpha prime mix.wav"), fileName: "alpha prime mix.wav",
            folderRole: .mixdown, modifiedAt: .distantPast, detectedRole: .mainMix
        )
        let cpr = ProjectVersion(
            filePath: URL(fileURLWithPath: "/tmp/Unrelated/Secret Project Alpha.cpr"), fileName: "Secret Project Alpha.cpr",
            modifiedAt: .distantPast
        )
        let labPreview = PreviewCandidate(
            filePath: URL(fileURLWithPath: "/tmp/Unrelated/Mixdown/Lab Song v3 mix.wav"), fileName: "Lab Song v3 mix.wav",
            folderRole: .mixdown, modifiedAt: .distantPast, detectedRole: .mainMix
        )
        let warning = "No project files (.cpr or .als) found"
        let cases: [(name: String, song: Song, query: String, title: String?, contains: [String], lacks: [String])] = [
            ("title", song("Neon Hook"), "neon", "Neon Hook", ["title"], []),
            ("file name only", song("Other", previews: [previewOnly]), "alpha", nil, ["preview"], []),
            ("sidecar notes", song("Broken", sidecarNotes: "notes only"), "only", nil, ["song note"], []),
            ("fuzzy folder name", song("Broken Folder Example", title: "Renamed Later"), "brkn fld", "Renamed Later",
             ["fuzzy folder"], ["fuzzy text"]),
            ("fuzzy sidecar notes", song("Broken", sidecarNotes: "notes only"), "nts nly", "Broken", ["fuzzy song note"], ["fuzzy text"]),
            ("scan warning", song("Broken", warnings: [warning]), "project", nil, ["scan warning"], []),
            ("fuzzy scan warning", song("Broken", warnings: [warning]), "prjct fnd", nil, ["fuzzy scan warning"], ["fuzzy text"]),
            ("fuzzy CPR file name", song("Unrelated", versions: [cpr]), "scrt prj", nil, ["fuzzy project file"], ["fuzzy text"]),
            ("fuzzy preview file name", song("Preview Ranking Lab", previews: [labPreview]), "ranking lab v3 mx", nil,
             ["fuzzy preview file"], ["fuzzy text"]),
            ("multi-token summary lists each token", song("Neon Hook"), "neon hk", nil, ["neon", "hk"], []),
        ]
        for (name, song, query, title, contains, lacks) in cases {
            guard let result = MusicSearchIndex(songs: [song]).searchResults(query).first else {
                XCTFail("\(name): no result for \(query)")
                continue
            }
            if let title { XCTAssertEqual(result.song.displayTitle, title, name) }
            for text in contains { XCTAssertTrue(result.matchSummary.contains(text), "\(name): summary contains \(text)") }
            for text in lacks { XCTAssertFalse(result.matchSummary.contains(text), "\(name): summary lacks \(text)") }
        }
    }

    // MARK: - Ranking and normalization

    func testRepeatedSearchResultsPreserveOrderScoreAndExplanation() {
        // Parity guard for the benchmark digest: repeated queries must return
        // identical order, scores and explanations (ranking/fuzzy/diacritics).
        let songs = [
            Song(folderPath: URL(fileURLWithPath: "/tmp/Neon Hook"),
                 originalFolderName: "Neon Hook", displayTitle: "Neon Hook",
                 aliases: ["Demo"], collaboratorNames: ["Maria Klein"]),
            Song(folderPath: URL(fileURLWithPath: "/tmp/GLÜHWURM"),
                 originalFolderName: "GLÜHWURM", displayTitle: "GLÜHWURM"),
        ]
        let index = MusicSearchIndex(songs: songs)
        for query in ["neon", "neon hook", "gluhwurm", "maria", "zzzz absent"] {
            let first = index.searchResults(query)
            let second = index.searchResults(query)
            XCTAssertEqual(first.map(\.song.id), second.map(\.song.id), query)
            XCTAssertEqual(first.map(\.score), second.map(\.score), query)
            XCTAssertEqual(first.map(\.matchSummary), second.map(\.matchSummary), query)
        }
    }
}
