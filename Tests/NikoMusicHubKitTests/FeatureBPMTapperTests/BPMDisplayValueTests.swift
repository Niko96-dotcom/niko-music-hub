import FeatureBPMTapper
import XCTest

/// The values the tapper shows: each adjustment's BPM and name, and the readout's spoken label and value.
final class BPMDisplayValueTests: XCTestCase {
    func testAdjustmentsApplyToBPMAndNameThemselvesAsInTheUISpec() {
        let cases: [(adjustment: BPMAdjustment, bpm: Double, name: String)] = [
            (.original, 128.0, "Original"),
            (.halfTime, 64.0, "Half-Time"),
            (.doubleTime, 256.0, "Double-Time")
        ]
        for testCase in cases {
            XCTAssertEqual(testCase.adjustment.apply(to: 128.0), testCase.bpm, testCase.name)
            XCTAssertEqual(testCase.adjustment.displayName, testCase.name)
        }
    }

    /// A number reads as itself; the placeholder reads as "Not recorded".
    func testReadoutAccessibilityValue() {
        let cases: [(shown: String, value: String)] = [("128", "128"), ("--", "Not recorded")]
        for testCase in cases {
            let announcement = BPMReadoutAnnouncement(displayedBPMText: testCase.shown)

            XCTAssertEqual(announcement.label, "Current BPM", testCase.shown)
            XCTAssertEqual(announcement.value, testCase.value, testCase.shown)
        }
    }
}
