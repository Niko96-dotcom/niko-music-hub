@testable import NikoMusicHubKit
import Foundation
import XCTest

/// The parser compiles its patterns once and skips them on a line without `[`. It must read every line exactly as
/// the plain form does, which compiles each pattern for each line and skips nothing (`Reference`).
final class YtDlpOutputParsingReferenceTests: XCTestCase {
    func testEveryLineReadsLikeThePlainForm() {
        let path = "/Users/me/Music/Out/Artist - Song (100% Live) [abcdefghijk].webm"
        let bodies = [
            "[download] Destination: \(path)",
            "[ExtractAudio] Destination: \(path)",
            "[Merger] Merging formats into \"\(path)\"",
            "[MoveFiles] Moving file \"/tmp/a [x].webm\" to \"\(path)\"",
            "[download] \(path) has already been downloaded",
            "[download] Destination: x has already been downloaded",
            "[download] Destination:",
            "[download] Destination:   ",
            "[Merger] Merging formats into \"\"",
            "[ExtractAudio] Not converting audio \(path); file is already in target format wav",
            "[download]  45.2% of  12.50MiB at  1.20MiB/s ETA 00:10",
            "[download] 100% of 1.5G in 00:30",
            "[download] Downloading item 3 of 25",
            "[youtube] abcdefghijk: Downloading webpage",
            "NIKO_PROGRESS: 45.2%",
            "NIKO_PROGRESS:  N/A%",
            "NIKO_PROGRESS:100.0%",
            "NIKO_PROGRESS:{'filename': '/tmp/100% [download] Destination: x', '_percent_str': ' 12.5%'}",
            "NIKO_PROGRESS:{'_percent_str': '  1.0%', 'nested': {'_percent_str': ' 99.9%'}}",
            "NIKO_PROGRESS:{'status': 'finished'}",
            "NIKO_POSTPROCESS:started:ExtractAudio",
            "NIKO_MUSIC_HUB_FILE:\(path)",
            "NIKO_MUSIC_HUB_FILE:/out/[download] a has already been downloaded",
            "NIKO_MUSIC_HUB_FILE:",
            "ERROR: [youtube] abc: Video unavailable",
            "WARNING: 50% of the formats are missing",
            "Überraschung 🎧 [download] Destination: /out/Größe 🎧.wav",
            "250% and 3.%",
            "",
        ]
        // A marker counts anywhere in a line, so each body is read with text before and after it too.
        let lines = bodies.flatMap { body in [body, "\r\(body)", "WARNING: x \(body)", "\(body) [download]", "\t\(body) 7%  "] }
        for line in lines {
            XCTAssertEqual(YtDlpDownloader.outputPathCandidates(from: line), Reference.outputPathCandidates(from: line), line)
            XCTAssertEqual(YtDlpDownloader.isAlreadyDownloadedMarkerLine(line), Reference.isAlreadyDownloadedMarkerLine(line), line)
            XCTAssertEqual(YtDlpDownloader.isFreshDestinationLine(line), Reference.isFreshDestinationLine(line), line)
            XCTAssertEqual(DownloaderProgressParsing.parseProgressPercentage(from: line), Reference.percentage(from: line), line)
        }
    }
}

private enum Reference {
    static let freshPatterns = [
        #"\[download\]\s+Destination:\s+(.+)$"#,
        #"\[ExtractAudio\]\s+Destination:\s+(.+)$"#,
        #"\[Merger\]\s+Merging formats into\s+\"(.+)\""#,
        #"\[MoveFiles\]\s+Moving file\s+\".+\"\s+to\s+\"(.+)\""#,
    ]
    static let skipPattern = #"\[download\]\s+(.+)\s+has already been downloaded"#

    static func firstGroup(_ pattern: String, in line: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }

    static func outputPathCandidates(from line: String) -> [String] {
        let path: String? = if line.hasPrefix("NIKO_MUSIC_HUB_FILE:") {
            String(line.dropFirst("NIKO_MUSIC_HUB_FILE:".count))
        } else {
            (freshPatterns + [skipPattern]).lazy.compactMap { firstGroup($0, in: line) }.first
        }
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? [] : [trimmed]
    }

    static func isAlreadyDownloadedMarkerLine(_ line: String) -> Bool {
        firstGroup(skipPattern, in: line) != nil
    }

    static func isFreshDestinationLine(_ line: String) -> Bool {
        !isAlreadyDownloadedMarkerLine(line) && !line.hasPrefix("NIKO_MUSIC_HUB_FILE:")
            && freshPatterns.contains { firstGroup($0, in: line) != nil }
    }

    static func percentage(from line: String) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = trimmed
        if trimmed.hasPrefix("NIKO_PROGRESS:") {
            text = trimmed.dropFirst("NIKO_PROGRESS:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("{") {
                guard let regex = try? NSRegularExpression(pattern: "'_percent_str': '([^']*)'"),
                      let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
                      let range = Range(match.range(at: 1), in: text) else { return nil }
                text = String(text[range])
            }
        } else if !trimmed.contains("[download]") {
            return nil
        }
        return firstGroup("(\\d+\\.?\\d*)%", in: text).flatMap(Double.init).map { min(max($0, 0), 100) }
    }
}
