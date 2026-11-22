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

    func testNeonHookPrefersFullMixOverInstrumental() throws {
        let neon = try XCTUnwrap(try fixtureSongs().first { $0.displayTitle == "Neon Hook" })
        let main = try XCTUnwrap(neon.previewCandidates.first)
        XCTAssertFalse(main.fileName.lowercased().contains("instr"))
        XCTAssertTrue(main.fileName.contains("v3") || main.fileName.lowercased().contains("mix"))
        XCTAssertTrue(main.confidenceReasons.contains(where: { $0.hasPrefix("version:") }))
    }

    func testSecondSongPrefersMixdownOverInstr() throws {
        let second = try XCTUnwrap(try fixtureSongs().first { $0.displayTitle == "Second Song" })
        let main = try XCTUnwrap(second.previewCandidates.first)
        XCTAssertTrue(main.fileName.lowercased().contains("mixdown"))
    }

    func testPreviewRankingLabFixtureScenarios() throws {
        let lab = try XCTUnwrap(try fixtureSongs().first { $0.originalFolderName == "Preview Ranking Lab" })
        let main = try XCTUnwrap(lab.previewCandidates.first)

        XCTAssertEqual(main.fileName, "Lab Song v3 mix.wav")
        XCTAssertTrue(main.confidenceReasons.contains("extension:wav"))
        XCTAssertTrue(main.confidenceReasons.contains(where: { $0 == "version:v3" }))
        XCTAssertFalse(main.confidenceReasons.contains(where: { $0.contains("duration:too-short") }))
    }

    func testVersionAndExtensionDoNotAffectConfidenceScore() {
        let v2 = candidate(
            name: "Song v2 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 200
        )
        let v3 = candidate(
            name: "Song v3 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 3,
            ext: "wav",
            duration: 200
        )
        let mp3 = candidate(
            name: "Song mix.mp3",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "mp3",
            duration: 200
        )
        let wav = candidate(
            name: "Song mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )

        let rankedVersions = ranker.rank([v2, v3])
        XCTAssertEqual(rankedVersions[0].confidenceScore, rankedVersions[1].confidenceScore)

        let rankedExtensions = ranker.rank([mp3, wav])
        XCTAssertEqual(rankedExtensions[0].confidenceScore, rankedExtensions[1].confidenceScore)
    }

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

    func testAnneMonstersPrefersFullMixOverDrums() throws {
        let song = try XCTUnwrap(try fixtureSongs().first { $0.originalFolderName == "Amber Moth" })
        let main = try XCTUnwrap(song.previewCandidates.first)

        XCTAssertEqual(song.displayTitle, "Amber Moth")
        XCTAssertEqual(main.fileName, "Amber Moth master mix.wav")
        XCTAssertFalse(main.fileName.lowercased().contains("drum"))
    }

    func testPreviewRankingLabUsesDeliveryTitle() throws {
        let song = try XCTUnwrap(try fixtureSongs().first { $0.originalFolderName == "Preview Ranking Lab" })
        XCTAssertEqual(song.displayTitle, "Lab Song")
    }

    private func fixtureSongs() throws -> [Song] {
        try CubaseFixtures.ensureGenerated()
        return try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot]).songs
    }

    // MARK: - Project context from CPR versions

    func testBuildsAnchorAndTitleTokensFromCPRs() {
        let versions = [
            ProjectVersion(
                filePath: URL(fileURLWithPath: "/tmp/GLÜHWURM - 90s HEART V4.cpr"),
                fileName: "GLÜHWURM - 90s HEART V4 (Glühwurm, Writer).cpr",
                modifiedAt: .distantPast,
                detectedVersionNumber: 4
            ),
        ]
        let context = PreviewRankingProjectContext.from(projectVersions: versions)
        XCTAssertEqual(context.anchorCPRVersion, 4)
        XCTAssertTrue(context.titleTokens.contains("90s"))
        XCTAssertTrue(context.titleTokens.contains("heart"))
    }

    func testAnchorFollowsTheDetectedCPRVersion() {
        let cases: [(name: String, expected: Int?, rule: String)] = [
            ("Song v3 2024.cpr", 3, "an explicit v3 is kept over the date suffix"),
            ("Song 2024.cpr", nil, "a plain year gives no anchor"),
            ("Song 3.cpr", 3, "a small bare number is the anchor"),
        ]
        for (name, expected, rule) in cases {
            let detected = ProjectVersionDetector.parseVersionNumber(from: name)
            XCTAssertEqual(detected, expected, "\(name): \(rule)")
            let versions = [
                ProjectVersion(
                    filePath: URL(fileURLWithPath: "/tmp/\(name)"),
                    fileName: name,
                    modifiedAt: .distantPast,
                    detectedVersionNumber: detected
                ),
            ]
            XCTAssertEqual(PreviewRankingProjectContext.from(projectVersions: versions).anchorCPRVersion, expected, "\(name): \(rule)")
        }
    }

    // MARK: - Unit ranking scenarios

    func testPrefersHigherParsedVersionOverNewerWorseRole() {
        let olderFull = candidate(
            name: "Track v2 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 200
        )
        let newerInstr = candidate(
            name: "Track v5 instr.wav",
            role: .instrumental,
            modifiedAt: baseDate.addingTimeInterval(3600),
            version: 5,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([newerInstr, olderFull])
        XCTAssertEqual(ranked.first?.fileName, "Track v2 mix.wav")
        XCTAssertTrue(ranked.first?.confidenceReasons.contains("role:full-mix") == true)
    }

    func testVersionTiebreakWhenRoleAndFolderMatch() {
        let v2 = candidate(
            name: "Song v2.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 180
        )
        let v3 = candidate(
            name: "Song v3.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 3,
            ext: "wav",
            duration: 180
        )

        let ranked = ranker.rank([v2, v3])
        XCTAssertEqual(ranked.first?.fileName, "Song v3.wav")
        XCTAssertTrue(ranked.first?.confidenceReasons.contains("version:v3") == true)
    }

    func testMultiDigitVersionBeatsLowerVersionWhenRoleAndFolderMatch() {
        let v2 = candidate(
            name: "Song v2 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 200
        )
        let v10 = candidate(
            name: "Song v10 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 10,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([v2, v10])
        XCTAssertEqual(ranked.first?.fileName, "Song v10 mix.wav")
        XCTAssertEqual(ranked.first?.detectedVersionNumber, 10)
    }

    func testPrefersWavOverMp3WhenScoresOtherwiseClose() {
        let wav = candidate(
            name: "Song mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 180
        )
        let mp3 = candidate(
            name: "Song mix.mp3",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "mp3",
            duration: 180
        )

        let ranked = ranker.rank([mp3, wav])
        XCTAssertEqual(ranked.first?.fileName, "Song mix.wav")
        XCTAssertTrue(ranked.first?.confidenceReasons.contains("extension:wav") == true)
    }

    func testPenalizesVeryShortDuration() {
        let short = candidate(
            name: "Song mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 3,
            ext: "wav",
            duration: 5
        )
        let long = candidate(
            name: "Song mix alt.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 2,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([short, long])
        XCTAssertEqual(ranked.first?.fileName, "Song mix alt.wav")
        let scoredShort = ranked.first { $0.fileName == "Song mix.wav" }
        let scoredLong = ranked.first { $0.fileName == "Song mix alt.wav" }
        XCTAssertTrue(scoredShort?.confidenceReasons.contains("duration:too-short") == true)
        XCTAssertTrue(scoredLong?.confidenceReasons.contains("duration:plausible") == true)
    }

    func testInstrumentalLosesToFullMixDespiteHigherVersion() {
        let instr = candidate(
            name: "Song v9 instr.wav",
            role: .instrumental,
            modifiedAt: baseDate.addingTimeInterval(10),
            version: 9,
            ext: "wav",
            duration: 200
        )
        let full = candidate(
            name: "Song v1 mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: 1,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([instr, full])
        XCTAssertEqual(ranked.first?.fileName, "Song v1 mix.wav")
    }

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

    func testCPRAnchorStillPicksBestAvailableWhenOnlyEarlyDemoExists() {
        let context = PreviewRankingProjectContext(anchorCPRVersion: 4, titleTokens: ["90s", "icon"])
        let demo = candidate(
            name: "demo v0.6.mp3",
            role: .unknown,
            modifiedAt: baseDate,
            version: nil,
            ext: "mp3",
            duration: 200
        )
        let ranked = ranker.rank([demo], projectContext: context)
        XCTAssertEqual(ranked.first?.fileName, "demo v0.6.mp3")
    }

    func testNamedDemoBeatsSessionBounceWhenBothAreAvailable() {
        let sessionBounce = candidate(
            name: "y so serious session bounce.mp3",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "mp3",
            duration: 200
        )
        let demo = candidate(
            name: "y so serious demo.mp3",
            role: .mainMix,
            modifiedAt: baseDate.addingTimeInterval(60),
            version: nil,
            ext: "mp3",
            duration: 200
        )

        let ranked = ranker.rank([sessionBounce, demo])
        XCTAssertEqual(ranked.first?.fileName, "y so serious demo.mp3")
    }

    func testFullDemoBeatsLongerCoverVocalArtifact() {
        let demoName = "drinking kinda situation demo v1 (day one 4).wav"
        let vocalsName = "drinking kinda situation demo v1 (day one 4) (Cover) (Vocals).wav"
        let fullDemo = candidate(
            name: demoName,
            role: PreviewCandidateDetector.detectedRole(from: demoName),
            modifiedAt: baseDate,
            version: 4,
            ext: "wav",
            duration: 39
        )
        let vocalArtifact = candidate(
            name: vocalsName,
            role: PreviewCandidateDetector.detectedRole(from: vocalsName),
            modifiedAt: baseDate.addingTimeInterval(60),
            version: 4,
            ext: "wav",
            duration: 87
        )

        let ranked = ranker.rank([vocalArtifact, fullDemo])
        let vocals = ranked.first { $0.fileName == vocalsName }

        XCTAssertEqual(ranked.first?.fileName, demoName)
        XCTAssertEqual(vocals?.detectedRole, .acapella)
        XCTAssertTrue(vocals?.confidenceReasons.contains("role:stem-like") == true)
        XCTAssertTrue(vocals?.confidenceReasons.contains("filename:negative-cover") == true)
        XCTAssertTrue(vocals?.confidenceReasons.contains("filename:negative-vocals") == true)
        XCTAssertEqual(
            ranker.decidingFactor(winner: ranked[0], runnerUp: ranked[1]),
            .songSuitability,
            "The longer vocal artifact must not win on the duration tiebreak."
        )
    }

    func testFullDemoAndMixBeatCoverVocalArtifactsDespiteVersionRecencyAndDuration() {
        let fullCandidates = [
            "Song demo.wav",
            "Song mix.wav",
        ]
        let folders: [PreviewFolderRole] = [.root, .other]

        for fullName in fullCandidates {
            for fullFolder in folders {
                for artifactFolder in folders {
                    let full = candidate(
                        name: fullName,
                        role: PreviewCandidateDetector.detectedRole(from: fullName),
                        modifiedAt: baseDate,
                        version: 1,
                        ext: "wav",
                        duration: 31,
                        folderRole: fullFolder
                    )
                    let artifactName = fullName.replacingOccurrences(of: ".wav", with: " (Cover) (Vocals).wav")
                    let artifact = candidate(
                        name: artifactName,
                        role: PreviewCandidateDetector.detectedRole(from: artifactName),
                        modifiedAt: baseDate.addingTimeInterval(86_400),
                        version: 99,
                        ext: "wav",
                        duration: 599,
                        folderRole: artifactFolder
                    )

                    let ranked = ranker.rank([artifact, full])

                    XCTAssertEqual(ranked.first?.fileName, fullName, "\(fullFolder) versus \(artifactFolder): \(fullName)")
                    XCTAssertEqual(
                        ranker.decidingFactor(winner: ranked[0], runnerUp: ranked[1]),
                        .songSuitability,
                        "The artifact must not reach version, duration, or recency tie-breaks."
                    )
                }
            }
        }
    }

    func testFullDemoBeatsTaggedCoverComponentExports() {
        let demoName = "drinking kinda situation demo v1 (day one 4).wav"
        let fullDemo = candidate(
            name: demoName,
            role: PreviewCandidateDetector.detectedRole(from: demoName),
            modifiedAt: baseDate,
            version: 1,
            ext: "wav",
            duration: nil,
            folderRole: .other
        )
        let context = PreviewRankingProjectContext(
            anchorCPRVersion: 4,
            titleTokens: ["drinking", "situation"]
        )

        for label in ["Bass", "FX", "Synth", "Guitar", "Piano"] {
            let componentName = demoName.replacingOccurrences(
                of: ".wav",
                with: " (Cover) (\(label)).wav"
            )
            let component = candidate(
                name: componentName,
                role: PreviewCandidateDetector.detectedRole(from: componentName),
                modifiedAt: baseDate.addingTimeInterval(86_400),
                version: 1,
                ext: "wav",
                duration: 599,
                folderRole: .other
            )

            let ranked = ranker.rank([component, fullDemo], projectContext: context)
            let scoredComponent = ranked.first { $0.fileName == componentName }

            XCTAssertEqual(ranked.first?.fileName, demoName, label)
            XCTAssertEqual(scoredComponent?.detectedRole, .stems, label)
            XCTAssertTrue(scoredComponent?.confidenceReasons.contains("role:stem-like") == true, label)
            XCTAssertTrue(
                scoredComponent?.confidenceReasons.contains("filename:negative-\(label.lowercased())") == true,
                label
            )
            XCTAssertTrue(scoredComponent?.confidenceReasons.contains("filename:negative-cover") == true, label)
            XCTAssertEqual(
                ranker.decidingFactor(winner: ranked[0], runnerUp: ranked[1]),
                .songSuitability,
                "\(label) must not reach a recency or duration tiebreak."
            )
        }
    }

    func testFullSongCoverIsNotPenalizedWithoutAPartialExportLabel() {
        let fullCover = candidate(
            name: "Song demo (Cover).wav",
            role: PreviewCandidateDetector.detectedRole(from: "Song demo (Cover).wav"),
            modifiedAt: baseDate,
            version: 1,
            ext: "wav",
            duration: 180
        )

        let ranked = ranker.rank([fullCover])

        XCTAssertEqual(ranked.first?.detectedRole, .mainMix)
        XCTAssertFalse(ranked.first?.confidenceReasons.contains("filename:negative-cover") == true)
    }

    func testNamedDemoBeatsVersionishPlaceholderWithCPRAnchor() {
        let context = PreviewRankingProjectContext(anchorCPRVersion: 3, titleTokens: ["topline", "day"])
        let placeholder = candidate(
            name: "VERS 1_03.wav",
            role: .unknown,
            modifiedAt: baseDate,
            version: 3,
            ext: "wav",
            duration: 200
        )
        let demo = candidate(
            name: "Hey Summer demo.wav",
            role: .mainMix,
            modifiedAt: baseDate.addingTimeInterval(60),
            version: nil,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([placeholder, demo], projectContext: context)
        XCTAssertEqual(ranked.first?.fileName, "Hey Summer demo.wav")
        XCTAssertFalse(
            ranked.first?.confidenceReasons.contains("cpr-anchor:demo-below-project") == true
        )
    }

    func testProductionMaturityLadderOrdersPreviewStages() {
        let sketch = candidate(
            name: "Song sketch.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )
        let sessionBounce = candidate(
            name: "Song seshy bounce.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )
        let demo = candidate(
            name: "Song demmo.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )
        let prod = candidate(
            name: "Song prod.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )
        let mix = candidate(
            name: "Song mix.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )
        let master = candidate(
            name: "Song master.wav",
            role: .mainMix,
            modifiedAt: baseDate,
            version: nil,
            ext: "wav",
            duration: 200
        )

        let ranked = ranker.rank([sketch, sessionBounce, demo, prod, mix, master])

        XCTAssertEqual(
            ranked.map(\.fileName),
            [
                "Song master.wav",
                "Song mix.wav",
                "Song prod.wav",
                "Song demmo.wav",
                "Song seshy bounce.wav",
                "Song sketch.wav",
            ]
        )
        XCTAssertEqual(PreviewProductionMaturity.detect(from: "Song seshy.wav"), .sessionBounce)
        XCTAssertEqual(PreviewProductionMaturity.detect(from: "Song sesh bounce.wav"), .sessionBounce)
        XCTAssertEqual(PreviewProductionMaturity.detect(from: "Song session bounce.wav"), .sessionBounce)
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
