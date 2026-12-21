import Foundation

enum YtDlpDownloadCommandBuilder {
    /// Only the percentage: `DownloaderProgressParsing` needs nothing else of yt-dlp's progress.
    static let progressTemplate = "NIKO_PROGRESS:%(progress._percent_str)s"
    /// At most four progress lines a second while data flows fast. A download that is slower than that still
    /// prints a line for each block it reads, so the stall monitors keep seeing it. Every yt-dlp from
    /// `YtDlpVersionPolicy.youtubeCompatibilityFloor` on has the option.
    static let progressIntervalSeconds = "0.25"
    /// `--print` makes yt-dlp quiet, so ffmpeg post-processing would otherwise
    /// be invisible. Emits `NIKO_POSTPROCESS:started:ExtractAudio` etc.
    static let postProcessTemplate =
        "postprocess:\(DownloadActivityPhase.postProcessPrefix)%(progress.status)s:%(progress.postprocessor)s"
    static let filePrintMarker = "after_move:NIKO_MUSIC_HUB_FILE:%(filepath)s"

    static func downloadArguments(for request: DownloadRequest, partialDirectory: URL) -> [String] {
        let formatArgs = YtDlpFormatArgumentBuilder.arguments(for: request.formatSelection)

        var args: [String] = [
            "--newline",
            "--force-ipv4",
            "--no-overwrites",
            "--socket-timeout", "30",
            "--retries", "1",
            "--fragment-retries", "1",
            "--extractor-retries", "1",
            "--progress",
            "-f", formatArgs.formatSelector,
        ]
        if request.playlistMode == .single {
            args.append("--no-playlist")
        } else if let maxEntries = request.playlistMode.maxEntries {
            // `--max-downloads` makes yt-dlp exit 101 when the cap is reached;
            // `--playlist-items` caps the entries and still exits 0.
            args.append(contentsOf: ["--playlist-items", "1:\(maxEntries)"])
        }
        args.append(contentsOf: formatArgs.extraArguments)
        if let ffmpegLocationURL = request.ffmpegLocationURL {
            args.append(contentsOf: ["--ffmpeg-location", ffmpegLocationURL.path])
        }
        args.append(contentsOf: [
            "--progress-delta", progressIntervalSeconds,
            "--progress-template", progressTemplate,
            "--progress-template", postProcessTemplate,
            "--print", filePrintMarker,
            // `--print` turns quiet mode on and hides the `[download] … has
            // already been downloaded` and Destination lines that carry
            // output provenance; keep them.
            "--no-quiet",
            "-P", "home:\(request.outputDirectory.path)",
            "-P", "temp:\(partialDirectory.path)",
            "-o", request.outputTemplate,
            request.sourceURL.absoluteString,
        ])
        return args
    }

    static func simulateArguments(
        formatSelection: DownloadFormatSelection,
        sourceURL: URL,
        ffmpegLocationURL: URL?,
        playlistMode: DownloadPlaylistMode = .single
    ) -> [String] {
        let formatArgs = YtDlpFormatArgumentBuilder.arguments(for: formatSelection)
        var args: [String] = [
            "--simulate",
            "--force-ipv4",
            "-f", formatArgs.formatSelector,
        ]
        let titleTemplate: String
        if playlistMode == .single {
            args.append("--no-playlist")
            titleTemplate = "%(title)s"
        } else {
            // The simulate run only names the job: list one flat entry instead
            // of extracting every entry under the short simulate timeout.
            args.append(contentsOf: ["--flat-playlist", "--playlist-items", "1"])
            titleTemplate = "%(playlist_title,title)s"
        }
        args.append(contentsOf: formatArgs.extraArguments)
        if let ffmpegLocationURL {
            args.append(contentsOf: ["--ffmpeg-location", ffmpegLocationURL.path])
        }
        args.append(contentsOf: ["--print", titleTemplate, sourceURL.absoluteString])
        return args
    }
}
