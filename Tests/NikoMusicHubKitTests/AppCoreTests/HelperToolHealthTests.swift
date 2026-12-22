import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import XCTest

/// One owner of helper status: probes on first ask, after a saved path
/// changes and after an install, and never at launch.
@MainActor
final class HelperToolHealthTests: XCTestCase {
    /// The Helpers strip lists the three helpers in order and flags each one that is not ready.
    func testHealthStripFlagsEveryMissingHelperAndNoReadyOne() {
        let cases: [(name: String, status: HelperToolsHealthStripModel, needsSetup: Bool)] = [
            ("all missing", HelperToolsHealthStripModel.make(ytDlp: .missing, ffmpeg: .missing, demucsMLX: .missing), true),
            ("all ready", HelperToolsHealthStripModel.make(
                ytDlp: .available(version: "2024.01.01"),
                ffmpeg: .available(version: "7.0"),
                demucsMLX: .available(version: "demucs-mlx")
            ), false),
        ]
        for testCase in cases {
            XCTAssertEqual(testCase.status.items.map(\.label), ["yt-dlp", "FFmpeg", "demucs-mlx"], testCase.name)
            XCTAssertTrue(testCase.status.items.allSatisfy { $0.needsSetup == testCase.needsSetup }, testCase.name)
            XCTAssertEqual(testCase.status.anyNeedsSetup, testCase.needsSetup, testCase.name)
        }
    }
}
