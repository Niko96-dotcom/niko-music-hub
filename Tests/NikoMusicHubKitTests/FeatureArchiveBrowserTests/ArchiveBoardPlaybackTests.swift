import Combine
import NikoMusicCore
@testable import NikoMusicHubKit
import XCTest

final class ArchiveBoardPlaybackTests: XCTestCase {
    @MainActor
    func testForceStopKeepsLazyBoundRowUntouched() {
        let model = ArchivePreviewPlayer()
        let url = URL(fileURLWithPath: "/tmp/track/lazy-bound.wav")
        model.bind(url: url)

        var publications = 0
        let observation = model.objectWillChange.sink { _ in publications += 1 }

        model.forceStop()

        XCTAssertEqual(model.activeURL, url)
        XCTAssertEqual(model.currentTime, 0)
        XCTAssertEqual(model.duration, 0)
        XCTAssertNil(model.hookTime)
        XCTAssertEqual(publications, 0)
        observation.cancel()
    }
}
