import NikoMusicCore
import XCTest
@testable import FeatureArchiveBrowser

/// What a song card and its item menu show: the play affordance, the spoken summary and the command order and copy.
final class SongCardPresentationTests: XCTestCase {
    /// No mixdown shows no preview; a mixdown plays, unless a capture pauses it.
    func testPlayAffordanceFollowsPreviewAndCapture() {
        let cases: [(hasPreview: Bool, captureActive: Bool, kind: SongCardPlayAffordance.Kind)] = [
            (false, false, .noPreview),
            (true, false, .play(enabled: true)),
            (true, true, .pausedForCapture)
        ]
        for testCase in cases {
            XCTAssertEqual(
                SongCardPlayAffordance.kind(hasPreview: testCase.hasPreview, captureActive: testCase.captureActive),
                testCase.kind,
                "preview \(testCase.hasPreview), capture \(testCase.captureActive)"
            )
        }
    }

    /// The summary names the status and the warning; without a warning it has no warning clause.
    func testAccessibilitySummaryIncludesStatusAndWarningOnlyWhenPresent() {
        let warned = Song(
            folderPath: URL(fileURLWithPath: "/fixture/song"),
            originalFolderName: "Neon Hook",
            displayTitle: "Neon Hook",
            scanWarnings: ["Missing mixdown"],
            workflowStatus: .prod
        )
        let clean = Song(
            folderPath: URL(fileURLWithPath: "/fixture/song"),
            originalFolderName: "Neon Hook",
            displayTitle: "Neon Hook"
        )

        XCTAssertEqual(SongCardAccessibility.summary(song: warned), "Neon Hook, Prod, Warning: Missing mixdown")
        XCTAssertEqual(SongCardAccessibility.summary(song: clean), "Neon Hook, No Status")
        XCTAssertFalse(SongCardAccessibility.summary(song: clean).contains("Warning:"))
    }

    func testWarningValuePrefix() {
        let warned = Song(
            folderPath: URL(fileURLWithPath: "/fixture/song"),
            originalFolderName: "Neon Hook",
            displayTitle: "Neon Hook",
            scanWarnings: ["Missing mixdown"]
        )
        XCTAssertEqual(
            SongCardAccessibility.warningValue(song: warned),
            "Warning: Missing mixdown"
        )

        let clean = Song(
            folderPath: URL(fileURLWithPath: "/fixture/song"),
            originalFolderName: "Neon Hook",
            displayTitle: "Neon Hook"
        )
        XCTAssertEqual(SongCardAccessibility.warningValue(song: clean), "")
    }

    func testMenuOrder() {
        XCTAssertEqual(
            SongItemCommand.menuOrder,
            [.openProject, .playPreview, .revealInFinder, .workflowStatus]
        )
        XCTAssertEqual(
            SongItemCommand.allCases,
            [.openProject, .playPreview, .pausePreview, .revealInFinder, .workflowStatus]
        )
        XCTAssertFalse(
            SongItemCommand.menuOrder.contains(.pausePreview),
            "Pause occupies the Play Preview slot rather than a separate menu row"
        )
    }

    func testPlayTitleDependsOnSession() {
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: false), "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: true), "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.openProject, "Open Project")
        XCTAssertEqual(SongItemCommandCopy.playPreview, "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.pausePreview, "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.revealInFinder, "Reveal in Finder")
    }
}
