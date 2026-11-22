import Foundation

enum DownloaderCopy {
    static let toolLabel = "Downloader"
    static let urlPlaceholder = "Paste a link…"
    static let idleSubtitle = ""
    static let checkingURL = "Checking URL…"
    static let readyToDownload = ""
    static let downloading = "Downloading…"
    static let convertingAudio = "Converting audio…"
    static let mergingFormats = "Merging audio and video…"
    static let convertingVideo = "Converting video…"
    static let finishingFile = "Finishing file…"
    /// Status while yt-dlp runs a post-processor (`step` is its key).
    static func postProcessingStatus(step: String) -> String {
        switch step {
        case "ExtractAudio": return convertingAudio
        case "Merger": return mergingFormats
        case "VideoConvertor", "VideoRemuxer": return convertingVideo
        default: return finishingFile
        }
    }
    static let downloadComplete = "Downloaded"
    static let downloadFailed = "Download failed"
    static let downloadCanceled = "Download canceled"
    static let downloadCanceledDetail = "Download canceled. The Output Inbox was not updated."

    static let trustNotice = "Downloads are for material you are allowed to access and save."
    static let sourceLabel = "Source"
    static let destinationLabel = "Output folder"
    static let formatLabel = "Download as"
    static let mediaKindLabel = "Media"
    static let audioFormatLabel = "Audio format"
    static let videoQualityLabel = "Video quality"

    static let ytDlpMissing = "yt-dlp is not installed. Use Install Tools, or choose it in Settings → Helpers."
    static func outdatedYtDlp(current: String, minimumExpected: String) -> String {
        "yt-dlp \(current) is outdated (expected \(minimumExpected) or newer). Use Install Tools to update it."
    }
    static func ytDlpCannotStart(_ message: String) -> String {
        "yt-dlp could not start: \(message)"
    }

    /// One sentence per yt-dlp problem, for the card body and the status line.
    static func ytDlpProblem(_ status: HelperToolStatus) -> String {
        switch status {
        case .missing, .ready: ytDlpMissing
        case let .outdated(current, minimumExpected): outdatedYtDlp(current: current, minimumExpected: minimumExpected)
        case let .broken(message): ytDlpCannotStart(message)
        }
    }

    /// The card label per yt-dlp problem.
    static func ytDlpProblemLabel(_ status: HelperToolStatus) -> String {
        switch status {
        case .missing, .ready: "yt-dlp Not Found"
        case .outdated: "yt-dlp Outdated"
        case .broken: "yt-dlp Can't Start"
        }
    }
    static let unsupportedURL = "This URL is not supported or yt-dlp could not access it."
    static let settingsUnreadable = "Settings couldn’t be read, so the download didn’t start. Repair them in Settings, then try again."
    static let downloadFailedError = "Download failed"
    static let retryableError = "Download failed (will retry): "
    static let permanentError = "Download failed (permanent): "
    /// NMH-141 (TOOL-30): informational status when yt-dlp skips because the
    /// file is already in the Output Inbox. Sentence case, no alert.
    static let alreadyExistsInInbox = "This file already exists in the Output Inbox."
    static let partialCleanup = "Partial download cleaned up."
    static func outputInboxHandoffWarning(_ reason: String) -> String {
        "Downloaded, but Output Inbox could not save the handoff. \(reason)"
    }

    static let download = "Download"
    static let clear = "Clear"
    static let showInFinder = "Show in Finder"

    static let retryInSeconds = "Retrying in"
    static let attempt = "Attempt"
}
