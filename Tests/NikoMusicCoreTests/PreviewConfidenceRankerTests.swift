import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class PreviewConfidenceRankerTests: XCTestCase {
    private let ranker = PreviewConfidenceRanker()
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Equal-score tie-break

    /// With equal scores the file whose name matches the project title wins, not the format.
    func testEqualScoresPreferTheFileThatMatchesTheProjectTitle() {
        func candidate(_ name: String, _ ext: String) -> PreviewCandidate {
            PreviewCandidate(
                filePath: URL(fileURLWithPath: "/tmp/fixture/Mixdown/\(name)"),
                fileName: name,
                folderRole: .mixdown,
                modifiedAt: baseDate,
                detectedRole: .mainMix,
                fileExtension: ext,
                detectedVersionNumber: nil,
                durationSeconds: 180
            )
        }
        let context = PreviewRankingProjectContext(anchorCPRVersion: 0, titleTokens: ["neon", "hook"])
        let ranked = ranker.rank([candidate("Blue Sky.wav", "wav"), candidate("Neon Hook.mp3", "mp3")], projectContext: context)
        XCTAssertEqual(ranked.map(\.fileName), ["Neon Hook.mp3", "Blue Sky.wav"])
        XCTAssertEqual(ranked[0].confidenceScore, ranked[1].confidenceScore)
        XCTAssertEqual(ranker.decidingFactor(winner: ranked[0], runnerUp: ranked[1], projectContext: context), .titleMatch)
    }

    // MARK: - Fixture integration

    func testEqualScoreTiebreakLabFixturesDecideByTheirFactor() throws {
        let songs = try fixtureSongs()
        let cases: [(folder: String, winner: String, factor: PreviewRankingDecidingFactor)] = [
            ("Equal Score Version Tiebreak", "Tie Song v3 mix.wav", .version),
            ("Equal Score Extension Tiebreak", "Tie Song mix.flac", .extensionFormat),
            ("Equal Score Duration Tiebreak", "Tie Song mix long.wav", .duration),
        ]
        for (folder, winner, factor) in cases {
            let lab = try XCTUnwrap(songs.first { $0.originalFolderName == folder }, folder)
            let main = try XCTUnwrap(lab.previewCandidates.first, folder)
            let runnerUp = try XCTUnwrap(lab.previewCandidates.dropFirst().first, folder)

            XCTAssertEqual(main.fileName, winner, folder)
            XCTAssertEqual(main.confidenceScore, runnerUp.confidenceScore, folder)
            XCTAssertEqual(ranker.decidingFactor(winner: main, runnerUp: runnerUp), factor, folder)
        }
    }

    // Wave A acceptance: production maturity ranking, stem/drum demotion, title inference.

    func test90sRavePrefersMasterOverSessionBounce() throws {
        let song = try XCTUnwrap(try fixtureSongs().first { $0.originalFolderName == "90s Rave" })
        let main = try XCTUnwrap(song.previewCandidates.first)

        XCTAssertEqual(song.displayTitle, "Graffiti")
        XCTAssertEqual(main.fileName, "Graffiti master.wav")
        XCTAssertTrue(main.confidenceReasons.contains("maturity:master"))
    }

    private func fixtureSongs() throws -> [Song] {
        try CubaseFixtures.ensureGenerated()
        return try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot]).songs
    }


    // MARK: - Unit ranking scenarios

    func testCPRAnchorDemotesDemoV06BelowCubaseStyleV4MP3() {
        let context = PreviewRankingProjectContext(anchorCPRVersion: 4, titleTokens: ["90s", "icon"])
        let demo = candidate(
            name: "demo v0.6.mp3",
            role: .unknown,
            modifiedAt: baseDate.addingTimeInterval(100),
            version: nil,
            ext: "mp3",
            duration: 200
        )
        let cubaseMix = candidate(
            name: "GLÜHWURM - 90s HEART V4 (Glühwurm, Writer One, Writer Two).mp3",
            role: .unknown,
            modifiedAt: baseDate,
            version: 4,
            ext: "mp3",
            duration: 200
        )
        let ranked = ranker.rank([demo, cubaseMix], projectContext: context)
        XCTAssertEqual(
            ranked.first?.fileName,
            "GLÜHWURM - 90s HEART V4 (Glühwurm, Writer One, Writer Two).mp3"
        )
    }

    func testCPRAnchorDemotesDemoV06BelowTitleMatchedV4Mix() {
        let context = PreviewRankingProjectContext(anchorCPRVersion: 4, titleTokens: ["90s", "icon"])
        let demo = candidate(
            name: "demo v0.6.mp3",
            role: .unknown,
            modifiedAt: baseDate.addingTimeInterval(100),
            version: nil,
            ext: "mp3",
            duration: 200
        )
        let anchoredMix = candidate(
            name: "90s HEART v4 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 4,
            ext: "wav",
            duration: 200
        )
        let ranked = ranker.rank([demo, anchoredMix], projectContext: context)
        XCTAssertEqual(ranked.first?.fileName, "90s HEART v4 mix.wav")
        XCTAssertTrue(ranked.first?.confidenceReasons.contains("cpr-anchor:version-match") == true)
        XCTAssertTrue(demo.confidenceReasons.contains("cpr-anchor:demo-below-project") == false)
        let scoredDemo = ranked.first { $0.fileName == "demo v0.6.mp3" }
        XCTAssertTrue(scoredDemo?.confidenceReasons.contains("cpr-anchor:demo-below-project") == true)
    }

    func testConfidenceReasonsAreDeterministicAndOrdered() {
        let main = candidate(
            name: "Demo v2 mixdown.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 210
        )
        let ranked = ranker.rank([main])
        let reasons = ranked.first?.confidenceReasons ?? []
        XCTAssertEqual(
            reasons,
            [
                "maturity:mix",
                "role:full-mix",
                "folder:mixdown",
                "version:v2",
                "extension:wav",
                "duration:plausible",
                "recency",
            ]
        )
    }

    // MARK: - Helpers

    private func candidate(
        name: String,
        role: PreviewDetectedRole,
        modifiedAt: Date,
        version: Int?,
        ext: String,
        duration: Double?,
        folderRole: PreviewFolderRole = .mixdown
    ) -> PreviewCandidate {
        let folder = URL(fileURLWithPath: "/tmp/fixture/\(folderRole.rawValue)", isDirectory: true)
        let url = folder.appendingPathComponent(name)
        return PreviewCandidate(
            filePath: url,
            fileName: name,
            folderRole: folderRole,
            modifiedAt: modifiedAt,
            detectedRole: role,
            fileExtension: ext,
            detectedVersionNumber: version,
            durationSeconds: duration
        )
    }
}
