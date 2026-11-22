import XCTest
@testable import NikoMusicCore

final class SongTitleResolverTests: XCTestCase {
    private let resolver = SongTitleResolver()

    func testInfersTitleFromPreviewFileName() {
        let cases: [(fileName: String, expected: String, rule: String)] = [
            ("Graffiti SESSIN BOUNCE.wav", "Graffiti", "a session bounce tag is stripped"),
            ("Lab Song v3 mix.wav", "Lab Song", "version and mix tokens are stripped"),
        ]
        for (fileName, expected, rule) in cases {
            XCTAssertEqual(resolver.inferredTitle(fromPreviewFileName: fileName), expected, "\(fileName): \(rule)")
        }
    }

    func testTitleFromCPRStripsArtistAndVersion() {
        XCTAssertEqual(
            resolver.titleFromCPRFileName("GLÜHWURM - 90s HEART V4 (Glühwurm, Writer).cpr"),
            "90s Heart"
        )
    }

    func testStemOnlyTitlesAreNeverUsedAsSongName() {
        XCTAssertTrue(resolver.isLikelyStemExportTitle("Shaker"))
        XCTAssertTrue(resolver.isLikelyStemExportTitle("Vers"))
        XCTAssertTrue(resolver.isLikelyStemExportTitle("double"))
        XCTAssertFalse(resolver.isLikelyStemExportTitle("Neon Hook"))
        XCTAssertFalse(resolver.isLikelyStemExportTitle("Turn Up The Bass"))
        XCTAssertFalse(resolver.isLikelyStemExportTitle("TURN UP THE BASS"))
    }

    private struct DisplayTitleCase {
        let rule: String
        let folder: String
        var preview: PreviewCandidate?
        var cprs: [ProjectVersion] = []
        let expected: String
    }

    private func preview(
        _ fileName: String, path: String? = nil, folderRole: PreviewFolderRole, role: PreviewDetectedRole, score: Double
    ) -> PreviewCandidate {
        PreviewCandidate(
            filePath: URL(fileURLWithPath: path ?? "/tmp/x/\(fileName)"),
            fileName: fileName,
            folderRole: folderRole,
            modifiedAt: .distantPast,
            detectedRole: role,
            confidenceScore: score
        )
    }

    private func cpr(_ fileName: String, version: Int? = nil) -> ProjectVersion {
        ProjectVersion(
            filePath: URL(fileURLWithPath: "/tmp/x/\(fileName)"),
            fileName: fileName,
            modifiedAt: .distantPast,
            detectedVersionNumber: version
        )
    }

    func testDisplayTitle() {
        let cases = [
            DisplayTitleCase(rule: "falls back to the folder without a preview", folder: "90s Rave", expected: "90s Rave"),
            DisplayTitleCase(
                rule: "a full delivery wins over the working folder", folder: "90s Rave",
                preview: preview("Graffiti master.wav", folderRole: .mixdown, role: .master, score: 80), expected: "Graffiti"
            ),
            // A session folder ("Thursday Stockholm") can hold a song that got its
            // name later: a bounce exported into a folder of its own name names it.
            DisplayTitleCase(
                rule: "a bounce in its own export folder wins over a session folder", folder: "THURSDAY STOCKHOLM",
                preview: preview(
                    "paper lanterns session bounce 120bpm aminor.wav",
                    path: "/tmp/Thursday Stockholm/paper lanterns session bounce 120bpm aminor/paper lanterns session bounce 120bpm aminor.wav",
                    folderRole: .other, role: .mainMix, score: 54
                ),
                expected: "Paper Lanterns"
            ),
            // Only the export folder named after its bounce counts; a bounce in any
            // other subfolder leaves the song folder's name.
            DisplayTitleCase(
                rule: "a bounce in an unrelated subfolder keeps the folder", folder: "Thursday Stockholm",
                preview: preview(
                    "paper lanterns session bounce.wav",
                    path: "/tmp/Thursday Stockholm/old bounces/paper lanterns session bounce.wav",
                    folderRole: .other, role: .mainMix, score: 54
                ),
                expected: "Thursday Stockholm"
            ),
            DisplayTitleCase(
                rule: "a delivery wins over folder and project working names", folder: "Garden Of Eden New Title",
                preview: preview("GARDEN OF EDEN SESHY BOUNCE.wav", folderRole: .mixdown, role: .mainMix, score: 80),
                cprs: [cpr("Winter Last Day Sm Camp.cpr")], expected: "GARDEN OF EDEN"
            ),
            DisplayTitleCase(
                rule: "the CPR wins over a weak folder and a demo preview", folder: ".6",
                preview: preview("demo v0.6.mp3", folderRole: .mixdown, role: .preview, score: 40),
                cprs: [cpr("GLÜHWURM - 90s HEART V4 (feat).cpr", version: 4), cpr("GLÜHWURM.cpr")], expected: "90s Heart"
            ),
            DisplayTitleCase(
                rule: "falls back to the folder when the preview is a UUID", folder: "Topline Day Three",
                preview: preview("15923c89-209a-814d-e409-d7e3d294.wav", folderRole: .root, role: .unknown, score: 10),
                expected: "Topline Day Three"
            ),
            DisplayTitleCase(
                rule: "a real song title with a stem word is kept", folder: "TURN UP THE BASS",
                preview: preview("TURN UP THE BASS master.wav", folderRole: .mixdown, role: .master, score: 80),
                cprs: [cpr("TURN UP THE BASS.cpr")], expected: "TURN UP THE BASS"
            ),
            DisplayTitleCase(
                rule: "the song title is kept when a stem preview competes", folder: "TURN UP THE BASS",
                preview: preview("bass.wav", folderRole: .stems, role: .stems, score: 80),
                cprs: [cpr("TURN UP THE BASS.cpr")], expected: "Turn Up The Bass"
            ),
            DisplayTitleCase(
                rule: "a meaningful folder wins when a stem preview competes", folder: "Session Exports",
                preview: preview("shaker.wav", folderRole: .stems, role: .stems, score: 80),
                cprs: [cpr("Garden Of Eden.cpr")], expected: "Session Exports"
            ),
            DisplayTitleCase(
                rule: "a stem preview is rejected and the folder is used without a CPR", folder: "Midnight Drive",
                preview: preview("Vers.wav", folderRole: .stems, role: .unknown, score: 80), expected: "Midnight Drive"
            ),
            DisplayTitleCase(
                rule: "a meaningful folder wins over a non-bounce stem and the CPR", folder: "Wrong Folder Label",
                preview: preview("double.wav", folderRole: .root, role: .unknown, score: 80),
                cprs: [cpr("Neon Hook.cpr")], expected: "Wrong Folder Label"
            ),
        ]
        for item in cases {
            XCTAssertEqual(
                resolver.displayTitle(fromFolderName: item.folder, mainPreview: item.preview, projectVersions: item.cprs),
                item.expected,
                item.rule
            )
        }
    }
}
