@testable import NikoMusicHubKit
import XCTest

final class DownloadProgressParsingTests: XCTestCase {
    /// The NIKO_PROGRESS marker (plain and dict form) and yt-dlp's own `[download]` line give a percentage;
    /// a percent sign in a file name, an unknown percentage and every other line give none.
    func testParsesProgressPercentageFromEachLineKind() {
        let cases: [(line: String, expected: Double?)] = [
            ("NIKO_PROGRESS: 45.2%", 45.2),
            ("NIKO_PROGRESS:100%", 100.0),
            ("NIKO_PROGRESS: 10.0%", 10.0),
            (
                "NIKO_PROGRESS:{'status': 'downloading', 'downloaded_bytes': 1024, "
                    + "'tmpfilename': '/tmp/Top 40% Hits.webm.part', 'filename': '/tmp/Top 40% Hits.webm', "
                    + "'_percent_str': ' 12.5%'}",
                12.5
            ),
            ("NIKO_PROGRESS:{'status': 'downloading', 'filename': '/tmp/100% Pure.webm', '_percent_str': 'N/A%'}", nil),
            ("[download] 45.2% of 12.5M at 1.2MiB/s ETA 00:10", 45.2),
            ("[download] 10% of 100M at 1.0MiB/s ETA 00:09", 10.0),
            ("[download] 100.0% of 1.5G in 00:30", 100.0),
            ("[download] 50% of 2.3M", 50.0),
            ("[download] 33.3% of 10.0M", 33.3),
            ("[info] Downloading playlist: example_playlist", nil),
            ("ERROR: unable to download", nil),
            ("[ExtractAudio] Extracting audio stream", nil),
            ("WARNING: unable to obtain video dimensions", nil),
            ("[download] Destination: /path/to/file.mp3", nil),
            ("ERROR: content too short", nil)
        ]
        for testCase in cases {
            XCTAssertEqual(DownloaderProgressParsing.parseProgressPercentage(from: testCase.line), testCase.expected, testCase.line)
        }
    }

    func testParseNormalizedProgressFromNIKOProgressMarker() {
        XCTAssertEqual(DownloaderProgressParsing.parseNormalizedProgress(from: "NIKO_PROGRESS: 45.2%") ?? -1, 0.452, accuracy: 0.0001)
    }
}
