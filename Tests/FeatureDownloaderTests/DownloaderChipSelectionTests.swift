@testable import FeatureDownloader
import XCTest

final class DownloaderChipSelectionTests: XCTestCase {
    func testMediaKindLabelsMatchVisibleCopy() {
        XCTAssertEqual(DownloadMediaKind.audioOnly.label, "Audio only")
        XCTAssertEqual(DownloadMediaKind.videoWithAudio.label, "Video + audio")
    }

}
