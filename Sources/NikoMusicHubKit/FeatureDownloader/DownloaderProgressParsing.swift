import Foundation

enum DownloaderProgressParsing {
    static let nikoProgressPrefix = "NIKO_PROGRESS:"
    // Compiled once: every line of a download is parsed.
    private static let percentStringPattern = try? NSRegularExpression(pattern: "'_percent_str': '([^']*)'")
    private static let percentPattern = try? NSRegularExpression(pattern: "(\\d+\\.?\\d*)%")

    /// Parses progress as a percentage in the 0...100 range.
    static func parseProgressPercentage(from line: String) -> Double? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(nikoProgressPrefix) {
            let valuePart = trimmed.dropFirst(nikoProgressPrefix.count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if valuePart.hasPrefix("{") {
                // `%(progress)s` prints the whole dict; `filename` and
                // `tmpfilename` come before `_percent_str` and can hold "N%".
                guard let percentText = lastPercentString(in: valuePart) else { return nil }
                return percentageValue(from: percentText)
            }
            return percentageValue(from: String(valuePart))
        }

        guard trimmed.contains("[download]") else { return nil }
        return percentageValue(from: trimmed)
    }

    /// Parses progress normalized to 0...1 for job progress updates.
    static func parseNormalizedProgress(from line: String) -> Double? {
        guard let percentage = parseProgressPercentage(from: line) else { return nil }
        return min(max(percentage / 100.0, 0), 1)
    }

    private static func lastPercentString(in dict: String) -> String? {
        guard let match = percentStringPattern?.matches(in: dict, range: NSRange(dict.startIndex..., in: dict)).last,
              let range = Range(match.range(at: 1), in: dict) else {
            return nil
        }
        return String(dict[range])
    }

    private static func percentageValue(from text: String) -> Double? {
        guard let match = percentPattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text),
              let value = Double(text[range]) else {
            return nil
        }
        return min(max(value, 0), 100)
    }
}
