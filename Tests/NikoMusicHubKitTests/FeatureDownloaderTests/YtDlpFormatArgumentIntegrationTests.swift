import AppCore
@testable import FeatureDownloader
import HubTestSupport
import XCTest

final class YtDlpFormatArgumentIntegrationTests: XCTestCase {
    func testDownloadPassesAudioFormatFlagsToYtDlp() async throws {
        let runner = ScriptedProcessRunner(output: "")
        let downloader = YtDlpDownloader(runner: runner)
        let request = DownloadRequest(
            ytDlpURL: URL(fileURLWithPath: "/usr/local/bin/yt-dlp"),
            sourceURL: URL(string: "https://example.com")!,
            outputDirectory: FileManager.default.temporaryDirectory,
            formatSelection: DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .mp3)
        )

        _ = try await downloader.download(request) { _ in }

        let arguments = try XCTUnwrap(runner.requests.last?.arguments)
        XCTAssertTrue(arguments.contains("--extract-audio"))
        XCTAssertTrue(arguments.contains("--audio-format"))
        XCTAssertTrue(arguments.contains("mp3"))
        XCTAssertTrue(arguments.contains("bestaudio/best"))
        XCTAssertTrue(arguments.contains("--force-ipv4"))
    }

    func testDownloadPassesExplicitFFmpegLocationAndHelperPathForAudioPostProcessing() async throws {
        let runner = ScriptedProcessRunner(output: "")
        let downloader = YtDlpDownloader(runner: runner)
        let helperDirectory = URL(fileURLWithPath: "/opt/homebrew/bin", isDirectory: true)
        let request = DownloadRequest(
            ytDlpURL: helperDirectory.appendingPathComponent("yt-dlp"),
            sourceURL: URL(string: "https://example.com/audio")!,
            outputDirectory: FileManager.default.temporaryDirectory,
            formatSelection: DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .wav),
            ffmpegLocationURL: helperDirectory,
            helperSearchDirectories: [helperDirectory]
        )

        _ = try await downloader.download(request) { _ in }

        let arguments = try XCTUnwrap(runner.requests.last?.arguments)
        let locationIndex = try XCTUnwrap(arguments.firstIndex(of: "--ffmpeg-location"))
        XCTAssertEqual(arguments[locationIndex + 1], helperDirectory.path)
        XCTAssertTrue(arguments.contains("--extract-audio"))
        XCTAssertTrue(arguments.contains("wav"))

        let environment = try XCTUnwrap(runner.requests.last?.environment)
        let path = try XCTUnwrap(environment["PATH"])
        XCTAssertTrue(path.split(separator: ":").contains(Substring(helperDirectory.path)))
    }
}
