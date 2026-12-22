import Foundation
@testable import NikoMusicCore

/// The preview role detection, scoring and order as they were before each file name was parsed once, copied
/// unchanged. `PreviewFilenameFactsTests` compares the present code with it. It pins that refactoring, not the
/// rules: when a rule changes on purpose (`PreviewAutoSelectionNormalizer.currentVersion`), delete both.
enum ReferencePreviewRanking {
    private static let negativeTokens = [
        "instr", "instrumental", "acapella", "vox only", "drums only",
        "drum", "drums", "perc", "percussion", "drumkit", "kit only",
        "stem", "stems", "vocal", "vocals", "vox", "cappella", "capella",
        "ref", "reference", "test", "temp", "old", "backup",
    ]

    private static let negativeLabels = negativeTokens.map {
        (label: $0, tokens: PreviewFilenameSemantics.tokens(in: $0))
    }

    private static let extensionPreference: [String: Double] = [
        "wav": 8,
        "flac": 6,
        "aiff": 5,
        "aif": 5,
        "m4a": 3,
        "mp3": 1,
    ]

    private static let minimumPlausibleDuration: Double = 30
    private static let maximumPlausibleDuration: Double = 600

    static func rank(
        _ candidates: [PreviewCandidate],
        projectContext: PreviewRankingProjectContext? = nil
    ) -> [PreviewCandidate] {
        var scoredCandidates = candidates.map { scored($0, projectContext: projectContext) }
        var familyDates: [String: Date] = [:]
        for item in scoredCandidates {
            guard let family = item.deliveryFamily else { continue }
            familyDates[family] = max(familyDates[family] ?? .distantPast, item.candidate.modifiedAt)
        }
        for index in scoredCandidates.indices {
            scoredCandidates[index].candidate.namedDeliveryModifiedAt = scoredCandidates[index].deliveryFamily.flatMap { familyDates[$0] }
        }
        return scoredCandidates
            .sorted { compareCandidates($0, $1, projectContext: projectContext) }
            .map(\.candidate)
    }

    private static func isDeliveryLocation(_ candidate: PreviewCandidate) -> Bool {
        candidate.folderRole == .root || candidate.folderRole == .mixdown
    }

    /// Facts used by scoring and tie-breaks live only for this ranking operation.
    private struct RankedCandidate {
        var candidate: PreviewCandidate
        let isSongPreview: Bool
        let maturity: PreviewProductionMaturity
        let version: Int?
        let titleMatches: Int
        let deliveryFamily: String?
    }

    private static func compareCandidates(
        _ left: RankedCandidate,
        _ right: RankedCandidate,
        projectContext: PreviewRankingProjectContext?
    ) -> Bool {
        let lhs = left.candidate
        let rhs = right.candidate
        if left.isSongPreview != right.isSongPreview {
            return left.isSongPreview
        }
        if left.isSongPreview, Self.isDeliveryLocation(lhs) != Self.isDeliveryLocation(rhs) {
            return Self.isDeliveryLocation(lhs)
        }
        if lhs.confidenceScore != rhs.confidenceScore {
            return lhs.confidenceScore > rhs.confidenceScore
        }
        let lm = left.maturity
        let rm = right.maturity
        if lm != rm { return lm > rm }
        let leftFamilyDate = lhs.namedDeliveryModifiedAt ?? .distantPast
        let rightFamilyDate = rhs.namedDeliveryModifiedAt ?? .distantPast
        if leftFamilyDate != rightFamilyDate { return leftFamilyDate > rightFamilyDate }
        let lv = left.version ?? 0
        let rv = right.version ?? 0
        if lv != rv { return lv > rv }
        if let anchor = projectContext?.anchorCPRVersion {
            let ld = left.titleMatches
            let rd = right.titleMatches
            if ld != rd { return ld > rd }
            let lGap = abs(lv - anchor)
            let rGap = abs(rv - anchor)
            if lGap != rGap { return lGap < rGap }
        }
        if lhs.modifiedAt != rhs.modifiedAt { return lhs.modifiedAt > rhs.modifiedAt }
        let le = Self.extensionPreference[lhs.fileExtension] ?? 0
        let re = Self.extensionPreference[rhs.fileExtension] ?? 0
        if le != re { return le > re }
        let ld = lhs.durationSeconds ?? 0
        let rd = rhs.durationSeconds ?? 0
        if ld != rd { return ld > rd }
        let nameOrder = lhs.fileName.localizedCaseInsensitiveCompare(rhs.fileName)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return lhs.id < rhs.id
    }

    private static func titleTokenMatchCount(
        _ fileName: String,
        context: PreviewRankingProjectContext?
    ) -> Int {
        guard let context else { return 0 }
        let tokens = PreviewFilenameSemantics.tokens(in: fileName)
        return min(3, context.titleTokens.filter { tokens.contains($0) }.count)
    }

    private static func scored(
        _ candidate: PreviewCandidate,
        projectContext: PreviewRankingProjectContext?
    ) -> RankedCandidate {
        var score = 0.0
        var reasons: [String] = []

        let maturity = maturity(from: candidate.fileName)
        let parsedVersion = PreviewFilenameParser.effectiveRankVersion(
            from: candidate.fileName, explicit: PreviewFilenameParser.parseVersionNumber(from: candidate.fileName)
        )
        let previewVersion = parsedVersion ?? candidate.detectedVersionNumber
        let tokenHits = titleTokenMatchCount(candidate.fileName, context: projectContext)
        let identity = candidate.folderRole != .samples && candidate.folderRole != .stems
            ? PreviewSongIdentity.parse(candidate.fileName) : nil
        if identity != nil, !isPartialExport(in: candidate.fileName) {
            score += 55
            reasons.append("filename:artist-title")
        }
        if isTechnicalExport(candidate.fileName) {
            score -= 65
            reasons.append("filename:negative-technical-export")
        }
        if identity != nil, maturity != .sketch {
            // Delivery labels are not a universal chronology: a newer named demo
            // can supersede a prod/mix, and a delivery may have no label at all.
            score += Double(PreviewProductionMaturity.demo.rawValue)
            reasons.append("filename:named-delivery")
        } else if maturity != .none {
            score += Double(maturity.rawValue)
        }
        if maturity != .none {
            reasons.append("maturity:\(maturity.reasonToken)")
        }

        switch candidate.detectedRole {
        case .mainMix, .master, .preview:
            score += 40
            reasons.append("role:full-mix")
        case .unknown:
            score += 10
            reasons.append("role:unknown")
        case .instrumental:
            score += 15
            reasons.append("role:instrumental")
        case .acapella, .stems:
            score += 5
            reasons.append("role:stem-like")
        }

        switch candidate.folderRole {
        case .mixdown:
            score += 25
            reasons.append("folder:mixdown")
        case .root:
            score += identity == nil ? 10 : 25
            reasons.append("folder:root")
        case .stems:
            score -= 15
            reasons.append("folder:stems")
        case .samples:
            score -= 120
            reasons.append("folder:source-samples")
        case .other:
            score += 3
            reasons.append("folder:other")
        }

        let lower = candidate.fileName.lowercased()
        let filenameTokens = roleTokens(in: candidate.fileName)
        if maturity == .none {
            if lower.contains("mixdown") || lower.contains("mix") || lower.contains("master") || lower.contains("bounce") {
                score += 15
                reasons.append("filename:positive")
            }
        }
        for negative in Self.negativeLabels
            where !negative.tokens.isEmpty && negative.tokens.isSubset(of: filenameTokens) {
            score -= 35
            reasons.append("filename:negative-\(negative.label)")
        }
        for token in taggedPartialExportTokens(in: candidate.fileName).sorted() {
            score -= 35
            reasons.append("filename:negative-\(token)")
        }
        if filenameTokens.contains("cover"), isPartialExport(in: candidate.fileName) {
            score -= 35
            reasons.append("filename:negative-cover")
        }

        if let version = candidate.detectedVersionNumber {
            reasons.append("version:v\(version)")
        }

        if Self.extensionPreference[candidate.fileExtension] != nil {
            reasons.append("extension:\(candidate.fileExtension)")
        }

        if candidate.durationSeconds == nil {
            score += 5 // Unknown duration is neutral relative to a plausible song.
        }
        if let duration = candidate.durationSeconds {
            if duration < Self.minimumPlausibleDuration {
                score -= 120
                reasons.append("duration:too-short")
            } else if duration <= Self.maximumPlausibleDuration {
                score += 5
                reasons.append("duration:plausible")
            } else {
                reasons.append("duration:long")
            }
        }

        if let projectContext, let anchor = projectContext.anchorCPRVersion, anchor >= 1 {
            let isExplicitPreV1Preview = parsedVersion == 0
            if identity == nil, maturity <= .demo, isExplicitPreV1Preview {
                score -= 40
                reasons.append("cpr-anchor:demo-below-project")
            } else if identity == nil, maturity <= .sessionBounce {
                score -= 14
                reasons.append("cpr-anchor:early-bounce-below-project")
            }
            if identity == nil, let previewVersion {
                if previewVersion == anchor {
                    score += 32
                    reasons.append("cpr-anchor:version-match")
                } else if previewVersion < anchor {
                    score -= Double(anchor - previewVersion) * 12
                    reasons.append("cpr-anchor:version-behind-v\(anchor)")
                }
            } else if identity == nil, parsedVersion == 0 {
                score -= 30
                reasons.append("cpr-anchor:pre-v1-behind-project")
            }
            if tokenHits > 0 {
                score += Double(tokenHits) * 14
                reasons.append("cpr-anchor:title-match-\(tokenHits)")
            }
        }

        reasons.append("recency")

        var updated = candidate
        updated.confidenceScore = score
        updated.confidenceReasons = ConfidenceReasonPool.shared.canonical(reasons)
        let isDelivery = identity != nil && !isPartialExport(in: candidate.fileName)
            && !isTechnicalExport(candidate.fileName)
            && candidate.folderRole != .stems && candidate.folderRole != .samples && (candidate.durationSeconds ?? 30) >= 30
        return RankedCandidate(
            candidate: updated, isSongPreview: isSongPreview(updated),
            maturity: identity != nil && maturity != .sketch ? .demo : maturity,
            version: previewVersion, titleMatches: tokenHits,
            deliveryFamily: isDelivery ? identity?.displayTitle.lowercased() : nil
        )
    }

    // MARK: - File names

    static func detectedRole(from fileName: String) -> PreviewDetectedRole {
        if let partialExportRole = partialExportRole(in: fileName) {
            return partialExportRole
        }

        if PreviewSongIdentity.parse(fileName) != nil { return .mainMix }

        let lower = fileName.lowercased()
        if lower.contains("master") { return .master }
        if lower.contains("mixdown")
            || lower.contains(" mix")
            || lower.contains("bounce")
            || lower.contains("preview")
            || maturity(from: fileName) >= .sketch {
            return .mainMix
        }
        return .unknown
    }

    private static let videoLabel = CompiledRegex(#"(?i)\b(?:official(?:\s+music)?|lyrics?)\s+video\b"#)

    static func isSongPreview(_ candidate: PreviewCandidate) -> Bool {
        guard candidate.folderRole != .samples, candidate.folderRole != .stems,
              (candidate.durationSeconds ?? 30) >= 30,
              !isPartialExport(in: candidate.fileName),
              !isTechnicalExport(candidate.fileName),
              roleTokens(in: candidate.fileName).isDisjoint(with: ["ref", "reference"]),
              !videoLabel.hasMatch(in: candidate.fileName) else {
            return false
        }
        return candidate.folderRole == .root || candidate.folderRole == .mixdown
            || candidate.detectedRole == .mainMix || candidate.detectedRole == .master
    }

    static func isPartialExport(in fileName: String) -> Bool {
        let allTokens = roleTokens(in: fileName)
        return PreviewFilenameSemantics.isPartialExport(allTokens)
            || !taggedPartialExportTokens(in: fileName).isEmpty
    }

    static func partialExportRole(in fileName: String) -> PreviewDetectedRole? {
        let allTokens = roleTokens(in: fileName)
        if PreviewFilenameSemantics.containsAny(PreviewFilenameSemantics.vocalStemTokens, in: allTokens) {
            return .acapella
        }
        if PreviewFilenameSemantics.containsAny(PreviewFilenameSemantics.instrumentalTokens, in: allTokens) {
            return .instrumental
        }
        if PreviewFilenameSemantics.containsAny(PreviewFilenameSemantics.drumStemTokens, in: allTokens)
            || PreviewFilenameSemantics.containsAny(PreviewFilenameSemantics.stemTokens, in: allTokens)
            || !taggedPartialExportTokens(in: fileName).isEmpty {
            return .stems
        }
        return nil
    }

    static func taggedPartialExportTokens(in fileName: String) -> Set<String> {
        let stem = (fileName as NSString).deletingPathExtension
        var tagTokens: Set<String> = []
        var remaining = Substring(stem)

        while let opening = remaining.firstIndex(of: "(") {
            let afterOpening = remaining.index(after: opening)
            guard let closing = remaining[afterOpening...].firstIndex(of: ")") else {
                break
            }
            tagTokens.formUnion(PreviewFilenameSemantics.tokens(in: String(remaining[afterOpening..<closing])))
            remaining = remaining[remaining.index(after: closing)...]
        }

        return tagTokens.intersection(PreviewFilenameSemantics.taggedStemTokens)
    }

    static func roleTokens(in fileName: String) -> Set<String> {
        // Song words such as "Drums" or "Vocal" are not export labels when
        // they belong to a structured artist/title. Only inspect its suffix.
        guard let identity = PreviewSongIdentity.parse(fileName) else { return PreviewFilenameSemantics.tokens(in: fileName) }
        return PreviewFilenameSemantics.tokens(in: identity.annotations + ".wav")
    }

    private static let technicalExportLabel = CompiledRegex(#"(?i)\b(?:no[ _-]+(?:lim(?:iter)?|clip(?:per)?|master)|unlimited|unmastered|premaster|pre[ _-]+master|for[ _-]+(?:mastering|ableton|cubase))\b"#)

    static func isTechnicalExport(_ fileName: String) -> Bool {
        let text = PreviewSongIdentity.parse(fileName)?.annotations ?? fileName
        return technicalExportLabel.hasMatch(in: text)
    }

    static func maturity(from fileName: String) -> PreviewProductionMaturity {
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
