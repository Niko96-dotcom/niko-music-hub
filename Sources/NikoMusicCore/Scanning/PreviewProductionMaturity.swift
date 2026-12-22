import Foundation

/// Production stage implied by preview filename tokens (lowest → highest).
public enum PreviewProductionMaturity: Int, Sendable, Comparable, CaseIterable {
    case none = 0
    case sketch = 10
    case sessionBounce = 20
    case demo = 30
    case prod = 40
    case mix = 50
    case master = 60

    public static func < (lhs: PreviewProductionMaturity, rhs: PreviewProductionMaturity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var reasonToken: String {
        switch self {
        case .none: return "none"
        case .sketch: return "sketch"
        case .sessionBounce: return "session-bounce"
        case .demo: return "demo"
        case .prod: return "prod"
        case .mix: return "mix"
        case .master: return "master"
        }
    }

    /// Highest production tier matched in `fileName` (fuzzy / slang tolerant).
    public static func detect(from fileName: String) -> PreviewProductionMaturity {
        if let maturity = detectFromASCIIWords(of: fileName) { return maturity }
        let normalized = normalize(fileName)
        let range = NSRange(normalized.startIndex..<normalized.endIndex, in: normalized)
        for (tier, patterns) in compiledTierPatterns {
            guard patterns.contains(where: { pattern in
                if let expression = pattern.expression {
                    return expression.firstMatch(in: normalized, range: range) != nil
                }
                return normalized.contains(pattern.literal)
            }) else { continue }
            return tier
        }
        return .none
    }

    /// The answer of the patterns below for an ASCII name, from its words: there, a pattern of one word matches
    /// exactly when a run of letters and digits equals it. Nil when a phrase could still raise the tier (a run
    /// starts like a phrase's last word), and for any other name.
    private static func detectFromASCIIWords(of fileName: String) -> PreviewProductionMaturity? {
        var highest = PreviewProductionMaturity.none
        var mayHoldPhrase = false
        var run = ""
        func endRun() {
            guard !run.isEmpty else { return }
            if let tier = tiersByWord[run], tier > highest { highest = tier }
            if !mayHoldPhrase { mayHoldPhrase = phraseEndings.contains(where: run.hasPrefix) }
            run.removeAll(keepingCapacity: true)
        }
        for byte in fileName.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                run.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: "A")...UInt8(ascii: "Z"):
                run.unicodeScalars.append(Unicode.Scalar(byte | 0x20))
            case 0x80...: return nil
            default: endRun()
            }
        }
        endRun()
        return mayHoldPhrase && highest < highestPhraseTier ? nil : highest
    }

    private static let tiersByWord: [String: PreviewProductionMaturity] = Dictionary(
        tierPatterns.flatMap { tier, patterns in patterns.filter { !$0.contains(" ") }.map { ($0, tier) } },
        uniquingKeysWith: max
    )
    private static let phrases = tierPatterns.flatMap { tier, patterns in
        patterns.filter { $0.contains(" ") }.map { (tier: tier, text: $0) }
    }
    private static let phraseEndings = Set(phrases.compactMap { $0.text.split(separator: " ").last.map(String.init) })
    private static let highestPhraseTier = phrases.map(\.tier).max() ?? .none

    private static func normalize(_ fileName: String) -> String {
        fileName
            .lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
    }

    // Immutable expressions are safe to share across concurrent archive scans.
    // Highest tiers come first, so a match can return immediately. Phrase
    // matching and the literal fallback retain the original semantics.
    private static let compiledTierPatterns: [
        (PreviewProductionMaturity, [(literal: String, expression: NSRegularExpression?)])
    ] = tierPatterns.sorted { $0.0 > $1.0 }.map { tier, patterns in
        (tier, patterns.map { pattern in
            let escaped = NSRegularExpression.escapedPattern(for: pattern)
            let expression = pattern.contains(" ") ? nil
                : try? NSRegularExpression(pattern: "\\b\(escaped)\\b", options: [])
            return (pattern, expression)
        })
    }

    private static let tierPatterns: [(PreviewProductionMaturity, [String])] = [
        (.master, ["mastering", "mastered", "master", "mstr"]),
        (.mix, ["mixdown", "mixed", "mix"]),
        (.prod, ["production", "produce", "prod"]),
        (.demo, ["demmo", "demo"]),
        (.sessionBounce, [
            "session bounce", "sessionbounce",
            "sesh bounce", "seshbounce",
            "seshy bounce", "seshybounce",
            "sess bounce", "sessbounce",
            "sessin bounce", "sessinbounce",
            "sbounce", "bounce", "sessin", "session", "seshy", "sesh",
        ]),
        (.sketch, ["sketchyy", "sketchy", "sketch", "rough mix", "rough", "wip", "idea"]),
    ]
}
