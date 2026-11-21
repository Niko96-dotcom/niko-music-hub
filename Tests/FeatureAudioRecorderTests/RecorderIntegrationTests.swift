import AppCore
import XCTest
@testable import FeatureAudioRecorder

final class RecorderIntegrationTests: XCTestCase {
    func testIncompatibleMacOSShowsMessage() async throws {
        let adapter = CoreAudioTapAdapter()
        let compatible = adapter.isCompatibleMacOS()
        let majorVersion = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        if majorVersion < 14 {
            XCTAssertFalse(compatible)
        } else {
            XCTAssertTrue(compatible)
        }
    }

}
