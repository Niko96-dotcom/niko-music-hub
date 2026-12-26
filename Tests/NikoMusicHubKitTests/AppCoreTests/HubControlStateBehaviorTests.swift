import NikoMusicHubKit
import XCTest

@MainActor
final class HubControlStateBehaviorTests: XCTestCase {

    // MARK: A11Y-07: Reduce Motion zeroes duration

    /// A11Y-07: Motion.duration returns 0 when Reduce Motion is on, and the token's duration when it is off.
    func testReduceMotionZeroesEveryDuration() {
        let cases: [(token: HubDesignSystem.Motion.DurationTier, name: String, normal: Double)] = [
            (.short, "short", 0.15),
            (.medium, "medium", 0.25),
            (.long, "long", 0.40),
        ]
        for testCase in cases {
            XCTAssertEqual(
                HubDesignSystem.Motion.duration(testCase.token, reduceMotion: true), 0,
                "Motion.duration(.\(testCase.name), reduceMotion: true) must be 0 (A11Y-07)"
            )
            XCTAssertEqual(
                HubDesignSystem.Motion.duration(testCase.token, reduceMotion: false), testCase.normal,
                "Motion.duration(.\(testCase.name), reduceMotion: false) must be \(testCase.normal) (A11Y-07)"
            )
        }
    }

}
