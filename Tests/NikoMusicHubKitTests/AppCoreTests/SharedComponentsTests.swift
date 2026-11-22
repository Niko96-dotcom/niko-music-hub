@testable import NikoMusicHubKit
import SwiftUI
import XCTest

/// The value rules behind the shared shell components: step slider, job row, relative times, friendly paths,
/// sidebar selection and the System Settings links.
final class SharedComponentsTests: XCTestCase {
    // MARK: - HubStepSlider

    func testEmptyStepsYieldNoValueInsteadOfTrapping() {
        XCTAssertNil(HubStepSlider<Int>.step(at: 0, in: []))
        XCTAssertNil(HubStepSlider<Int>.step(at: 1, in: []))
    }

    func testPositionIsClampedToSteps() {
        XCTAssertEqual(HubStepSlider<Int>.step(at: 1, in: [5]), 5)
        XCTAssertEqual(HubStepSlider<Int>.step(at: -3, in: [5, 10, 0]), 5)
        XCTAssertEqual(HubStepSlider<Int>.step(at: 1.4, in: [5, 10, 0]), 10)
        XCTAssertEqual(HubStepSlider<Int>.step(at: 9, in: [5, 10, 0]), 0)
    }

    // MARK: - HubJobProgressRow

    /// Minutes and seconds since the start; a start in the future reads as no time at all.
    func testElapsedCaptionCountsMinutesAndSecondsAndClampsAFutureStart() {
        let cases: [(start: TimeInterval, now: TimeInterval, caption: String)] = [
            (0, 0, "Elapsed 0:00"),
            (0, 12, "Elapsed 0:12"),
            (0, 65.9, "Elapsed 1:05"),
            (0, 3_600, "Elapsed 60:00"),
            (10, 0, "Elapsed 0:00"),
        ]
        for testCase in cases {
            XCTAssertEqual(
                HubJobProgressRow.elapsedCaption(
                    since: Date(timeIntervalSince1970: testCase.start),
                    now: Date(timeIntervalSince1970: testCase.now)
                ),
                testCase.caption,
                "start \(testCase.start), now \(testCase.now)"
            )
        }
    }

    // MARK: - HubRelativeTime

    func testJustCreatedItemsReadAsNowNotInZeroSeconds() {
        let reference = Date()
        for offset in [0.0, 0.2, -0.4] {
            let text = HubRelativeTime.string(for: reference.addingTimeInterval(offset), relativeTo: reference)
            XCTAssertFalse(text.contains("0"), "offset \(offset) rendered as \(text)")
        }
    }

    func testOlderItemsStillReadAsElapsedTime() {
        let reference = Date()
        let text = HubRelativeTime.string(for: reference.addingTimeInterval(-15 * 60), relativeTo: reference)
        XCTAssertTrue(text.contains("15"))
        XCTAssertTrue(text.hasSuffix(" ago"), "relative dates follow the English UI even on a German Mac: \(text)")
    }

    // MARK: - HumanFriendlyPath

    func testMusicFolderUsesFriendlyLabelAndArchiveRootSubtitle() {
        let home = "/Users/tester"
        XCTAssertEqual(
            HumanFriendlyPath.display(URL(fileURLWithPath: "\(home)/Music/Niko Music Hub/Inbox", isDirectory: true), homeDirectory: home),
            "Music/Niko Music Hub/Inbox"
        )
        XCTAssertEqual(
            HumanFriendlyPath.archiveRootSubtitle(URL(fileURLWithPath: "\(home)/Music/00_Cubase Project", isDirectory: true), homeDirectory: home),
            "In Music"
        )
    }

    // MARK: - ToolSidebarSelection

    func testSelectedToolSpeaksSelectedNotShortLabel() {
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: true), "Selected")
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: false), "")
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: true), .isSelected)
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: false), [])
    }

    /// Arrow keys cycle the tools in sidebar order; Helper Tools and Settings are not tools.
    func testArrowKeysCycleTheToolsInSidebarOrder() {
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: .archiveBrowser), .bpmTapper)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .right, selected: .wavConverter), .audioRecorder)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: .stemSeparation), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .up, selected: .archiveBrowser), .stemSeparation)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .left, selected: .bpmTapper), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .down, selected: nil), .archiveBrowser)
        XCTAssertEqual(ToolSidebarSelection.move(direction: .up, selected: nil), .stemSeparation)
    }

    // MARK: - SystemPrivacySettings

    /// Every candidate opens System Settings; the first one targets the audio capture pane.
    func testSystemAudioRecordingCandidatesOpenSystemSettingsAtTheAudioCapturePane() throws {
        let candidates = SystemPrivacySettings.systemAudioRecordingCandidateURLs
        XCTAssertFalse(candidates.isEmpty)
        for url in candidates {
            XCTAssertEqual(url.scheme, "x-apple.systempreferences")
        }
        XCTAssertTrue(try XCTUnwrap(candidates.first).absoluteString.contains("Privacy_AudioCapture"))
    }
}
