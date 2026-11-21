import AppCore
import XCTest

final class HubMainWindowTitleTests: XCTestCase {
    func testMainWindowTitleUsesToolTitleOrAppFallback() {
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: .archiveBrowser), "Archive Browser")
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: .downloader), "Downloader")
        XCTAssertEqual(HubMainWindowTitle.resolved(selectedToolID: nil), "Niko Music Hub")
        // Clears the repositioned lights (zoom ends ~85) + 14pt gap.
        XCTAssertEqual(HubShellLayout.titleBarLeadingInset, 99)
        XCTAssertEqual(HubShellLayout.trafficAxisX, 31)
    }
}
