import FeatureBPMTapper
import XCTest

final class BPMReadoutAnnouncementTests: XCTestCase {
    func testReadoutAccessibilityValueIsNumericString() {
        let announcement = BPMReadoutAnnouncement(displayedBPMText: "128")

        XCTAssertEqual(announcement.label, "Current BPM")
        XCTAssertEqual(announcement.value, "128")
    }

    func testReadoutAccessibilityValueForPlaceholderIsNotRecorded() {
        let announcement = BPMReadoutAnnouncement(displayedBPMText: "--")

        XCTAssertEqual(announcement.label, "Current BPM")
        XCTAssertEqual(announcement.value, "Not recorded")
    }

}
