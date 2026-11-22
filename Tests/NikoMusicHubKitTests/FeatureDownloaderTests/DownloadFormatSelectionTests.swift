@testable import FeatureDownloader
import XCTest

final class DownloadFormatSelectionTests: XCTestCase {
    /// Each audio container's selector and flags: WAV and MP3 extract audio, Best does not transcode.
    func testAudioContainersPickTheirExtractFlags() {
        let cases: [(container: DownloadAudioContainer, extra: [String])] = [
            (.wav, ["--extract-audio", "--audio-format", "wav"]),
            (.mp3, ["--extract-audio", "--audio-format", "mp3"]),
            (.best, [])
        ]
        for testCase in cases {
            let args = YtDlpFormatArgumentBuilder.arguments(
                for: DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: testCase.container)
            )
            XCTAssertEqual(args.formatSelector, "bestaudio/best", "\(testCase.container)")
            XCTAssertEqual(args.extraArguments, testCase.extra, "\(testCase.container)")
        }
    }

    func testVideo360MatchesPreviousDefault() {
        let args = YtDlpFormatArgumentBuilder.arguments(
            for: DownloadFormatSelection(mediaKind: .videoWithAudio, videoQuality: .mp4_360)
        )
        XCTAssertEqual(
            args.formatSelector,
            "best[height<=360][ext=mp4]/best[height<=360]/worst"
        )
    }

    func testVideo720Selector() {
        let args = YtDlpFormatArgumentBuilder.arguments(
            for: DownloadFormatSelection(mediaKind: .videoWithAudio, videoQuality: .mp4_720)
        )
        XCTAssertEqual(
            args.formatSelector,
            "bv*[height<=720][ext=mp4]+ba[ext=m4a]/b[height<=720][ext=mp4]/bv*[height<=720]+ba/b[height<=720]"
        )
        XCTAssertEqual(args.extraArguments, ["--merge-output-format", "mp4"])
        // No alternative may pick a format above 720p.
        for alternative in args.formatSelector.split(separator: "/") {
            XCTAssertTrue(alternative.contains("[height<=720]"), "unbounded alternative: \(alternative)")
        }
    }

    func testSummaryLabelReflectsSelection() {
        let selection = DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .m4a)
        XCTAssertEqual(selection.summaryLabel, "Audio — M4A")
    }

    func testMediaKindLabelsMatchVisibleCopy() {
        XCTAssertEqual(DownloadMediaKind.audioOnly.label, "Audio only")
        XCTAssertEqual(DownloadMediaKind.videoWithAudio.label, "Video + audio")
    }
}
