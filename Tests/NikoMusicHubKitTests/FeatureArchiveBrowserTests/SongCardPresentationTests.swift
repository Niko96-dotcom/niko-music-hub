import NikoMusicCore
import XCTest
@testable import NikoMusicHubKit

/// What a song card and its item menu show: the play affordance, the spoken summary and the command order and copy.
final class SongCardPresentationTests: XCTestCase {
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

    func testPlayTitleDependsOnSession() {
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: false), "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.previewTitle(isPlaying: true), "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.openProject, "Open Project")
        XCTAssertEqual(SongItemCommandCopy.playPreview, "Play Preview")
        XCTAssertEqual(SongItemCommandCopy.pausePreview, "Pause Preview")
        XCTAssertEqual(SongItemCommandCopy.revealInFinder, "Reveal in Finder")
    }
}
