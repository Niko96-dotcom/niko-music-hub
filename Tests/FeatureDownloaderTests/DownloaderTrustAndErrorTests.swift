import AppCore
@testable import FeatureDownloader
import XCTest

final class DownloaderTrustAndErrorTests: XCTestCase {
    /// The visible copy: trust notice, labels, buttons, the actionable errors, retry guidance and the
    /// secondary cancelled status.
    func testDownloaderCopyStrings() {
        let cases: [(name: String, actual: String, expected: String)] = [
            ("trust notice", DownloaderCopy.trustNotice, "Downloads are for material you are allowed to access and save."),
            ("source label", DownloaderCopy.sourceLabel, "Source"),
            ("destination label", DownloaderCopy.destinationLabel, "Output folder"),
            ("download button", DownloaderCopy.download, "Download"),
            ("clear button", DownloaderCopy.clear, "Clear"),
            ("tool label", DownloaderCopy.toolLabel, "Downloader"),
            (
                "yt-dlp missing", DownloaderCopy.ytDlpMissing,
                "yt-dlp is not installed. Use Install Tools, or choose it in Settings → Helpers."
            ),
            ("unsupported URL", DownloaderCopy.unsupportedURL, "This URL is not supported or yt-dlp could not access it."),
            ("retryable error", DownloaderCopy.retryableError, "Download failed (will retry): "),
            ("permanent error", DownloaderCopy.permanentError, "Download failed (permanent): "),
            ("canceled", DownloaderCopy.downloadCanceled, "Download canceled"),
            ("canceled detail", DownloaderCopy.downloadCanceledDetail, "Download canceled. The Output Inbox was not updated.")
        ]
        for testCase in cases {
            XCTAssertEqual(testCase.actual, testCase.expected, testCase.name)
        }
    }

    /// The card follows the yt-dlp status, never the message text: each problem
    /// has its own label and sentence and the same three recoveries.
    @MainActor
    func testYtDlpCardLabelFollowsTheStatus() {
        let cases: [(HelperToolStatus, String, String)] = [
            (.missing, "yt-dlp Not Found", "yt-dlp is not installed. Use Install Tools, or choose it in Settings → Helpers."),
            (
                .outdated(current: "2023.01.01", minimumExpected: "2024.01.01"),
                "yt-dlp Outdated",
                "yt-dlp 2023.01.01 is outdated (expected 2024.01.01 or newer). Use Install Tools to update it."
            ),
            (.broken(message: "Permission denied"), "yt-dlp Can't Start", "yt-dlp could not start: Permission denied"),
        ]
        for (status, label, body) in cases {
            let card = DownloaderView.helperCard(for: status)

            XCTAssertEqual(card.category, .helperTool, "\(status)")
            XCTAssertEqual(card.label, label)
            XCTAssertEqual(card.body, body)
            XCTAssertEqual(card.recoveryActions.map(\.label), ["Install Tools", "Choose Path", "Try Again"])
            XCTAssertEqual(card.recoveryActions.map(\.action), [.installHelperTools, .chooseToolPath, .tryAgain])
            XCTAssertFalse(card.recoveryActions.contains { $0.action == .openTerminal })
        }
    }

    /// Message text no longer picks the helper card: a download failure that
    /// mentions "outdated" is a download failure.
    @MainActor
    func testMessageTextNeverPicksTheHelperCard() {
        let card = DownloaderView.errorCard(for: "Download failed: ERROR: this format is outdated")

        XCTAssertNotEqual(card.category, .helperTool)
    }

    /// A blocked (HTTP 403) and a generic yt-dlp error each get their own card, never "URL not supported".
    @MainActor
    func testDownloadErrorCardsDoNotClaimTheURLIsUnsupported() {
        let cases: [(message: String, label: String)] = [
            ("Download failed: ERROR: unable to download video data: HTTP Error 403: Forbidden", "Download Temporarily Blocked"),
            ("Download failed: ERROR: remote server closed the connection", "Download Failed")
        ]
        for testCase in cases {
            let card = DownloaderView.errorCard(for: testCase.message)

            XCTAssertEqual(card.label, testCase.label, testCase.message)
            XCTAssertEqual(card.category, .conversionFile, testCase.message)
        }
    }
}
