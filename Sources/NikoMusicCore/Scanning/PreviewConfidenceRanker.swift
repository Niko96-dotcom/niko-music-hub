import Foundation

/// Ranks the audio files of a song as automatic preview candidates. These are filename, location and
/// metadata heuristics with no song or artist exceptions, not an audio-content judgment; candidate
/// explanations and manual preview selection stay available for ambiguous sessions.
///
/// - Full-song suitability is checked before scores, versions or modification dates. Stems, references,
///   short clips and technical exports such as `for ableton` or `for mastering` cannot outrank a usable
///   full-song mix. Partial exports, reference files, mastering handoffs (`NO LIM`, `NO CLIP`, premaster)
///   and very short clips are penalized. Internal Ableton processed samples are not full-song bounces
///   because their names contain "Bounce". Sample BPM labels and track-only artist fields are not song
///   identities. `.asd` sidecars never become candidates.
/// - Among usable full songs, exports in the song root or the Mixdown folder (and a root-level named
///   export, which gets the same location evidence) beat imported audio in project subfolders, which keeps
///   lower location confidence. A finished song inside Cubase's Audio folder stays eligible when no such
///   export exists. A longer recording does not automatically beat a newer, plausible song-length revision.
/// - Named deliveries such as `Artist - Song DEMO V2 (writers)` and `Artist - Song V2` are recognized,
///   including exports with no production label. For them `demo`, `prod`, `mix` and an absent label are
///   not a universal chronology: prefer a current delivery family, then its explicit revision, then
///   modification time, format and duration. Version numbers compare only within the same cleaned
///   artist and title (an old alternate's V8 must not beat today's main demo V2), and CPR save numbers do
///   not override named delivery revisions.
/// - WAV duration is read from RIFF chunks, including extra metadata and extended format chunks, never
///   from an assumed 44-byte header. Other formats use native audio metadata. An unknown duration is
///   neutral, and CloudStorage files are not opened for duration while scanning.
/// - The same rules run on fresh scans and on cached automatic selections (`PreviewAutoSelectionNormalizer`
///   reclassifies them and recalculates base titles). Manual preview choices, ignored candidates and
///   virtual titles stay intact. A fresh scan refreshes duration metadata.
/// - The card title comes from `SongTitleResolver`.
public struct PreviewConfidenceRanker: Sendable {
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

    public init() {}

    public func rank(
        _ candidates: [PreviewCandidate],
        projectContext: PreviewRankingProjectContext? = nil
    ) -> [PreviewCandidate] {
        rank(candidates.map { ($0, PreviewFilenameFacts($0.fileName)) }, projectContext: projectContext)
    }

    /// Each candidate comes with the facts of its file name.
    func rank(
        _ candidates: [(candidate: PreviewCandidate, facts: PreviewFilenameFacts)],
        projectContext: PreviewRankingProjectContext?
    ) -> [PreviewCandidate] {
        var scoredCandidates = candidates.map { scored($0.candidate, facts: $0.facts, projectContext: projectContext) }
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

    public func mainPreviewID(from ranked: [PreviewCandidate]) -> String? {
        ranked.first?.id
    }

    /// Returns which comparison step would rank `winner` above `runnerUp`.
    public func decidingFactor(
        winner: PreviewCandidate,
        runnerUp: PreviewCandidate,
        projectContext: PreviewRankingProjectContext? = nil
    ) -> PreviewRankingDecidingFactor {
        if PreviewFilenameSemantics.isSongPreview(winner) != PreviewFilenameSemantics.isSongPreview(runnerUp) {
            return .songSuitability
        }
        if PreviewFilenameSemantics.isSongPreview(winner),
           Self.isDeliveryLocation(winner) != Self.isDeliveryLocation(runnerUp) {
            return .deliveryLocation
        }
        if winner.confidenceScore != runnerUp.confidenceScore {
            return .score
        }
        let wm = Self.rankingMaturity(for: winner)
        let rm = Self.rankingMaturity(for: runnerUp)
        if wm != rm { return .productionMaturity }
        if winner.namedDeliveryModifiedAt != runnerUp.namedDeliveryModifiedAt { return .recency }
        let lv = winner.detectedVersionNumber ?? 0
        let rv = runnerUp.detectedVersionNumber ?? 0
        if lv != rv { return .version }
        if projectContext?.anchorCPRVersion != nil,
           titleTokenMatchCount(PreviewFilenameSemantics.tokens(in: winner.fileName), context: projectContext)
            != titleTokenMatchCount(PreviewFilenameSemantics.tokens(in: runnerUp.fileName), context: projectContext) {
            return .titleMatch
        }
        if winner.modifiedAt != runnerUp.modifiedAt { return .recency }
        let le = Self.extensionPreference[winner.fileExtension] ?? 0
        let re = Self.extensionPreference[runnerUp.fileExtension] ?? 0
        if le != re { return .extensionFormat }
        let ld = winner.durationSeconds ?? 0
        let rd = runnerUp.durationSeconds ?? 0
        if ld != rd { return .duration }
        return .filename
    }

    private static func rankingMaturity(for candidate: PreviewCandidate) -> PreviewProductionMaturity {
        let maturity = PreviewProductionMaturity.detect(from: candidate.fileName)
        let identity = candidate.folderRole != .samples && candidate.folderRole != .stems
            ? PreviewSongIdentity.parse(candidate.fileName) : nil
        return identity != nil && maturity != .sketch ? .demo : maturity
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

    private func compareCandidates(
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

    private func titleTokenMatchCount(
        _ tokens: Set<String>,
        context: PreviewRankingProjectContext?
    ) -> Int {
        guard let context else { return 0 }
        return min(3, context.titleTokens.filter { tokens.contains($0) }.count)
    }

    private func scored(
        _ candidate: PreviewCandidate,
        facts: PreviewFilenameFacts,
        projectContext: PreviewRankingProjectContext?
    ) -> RankedCandidate {
        var score = 0.0
        var reasons: [String] = []

        let maturity = facts.maturity
        let parsedVersion = facts.rankVersion
        let previewVersion = parsedVersion ?? candidate.detectedVersionNumber
        let tokenHits = titleTokenMatchCount(facts.tokens, context: projectContext)
        let identity = candidate.folderRole != .samples && candidate.folderRole != .stems ? facts.identity : nil
        if identity != nil, !facts.isPartialExport {
            score += 55
            reasons.append("filename:artist-title")
        }
        if facts.isTechnicalExport {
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
        let filenameTokens = facts.roleTokens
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
        for token in facts.taggedPartialExportTokens.sorted() {
            score -= 35
            reasons.append("filename:negative-\(token)")
        }
        if filenameTokens.contains("cover"), facts.isPartialExport {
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
        let isDelivery = identity != nil && !facts.isPartialExport && !facts.isTechnicalExport
            && candidate.folderRole != .stems && candidate.folderRole != .samples && (candidate.durationSeconds ?? 30) >= 30
        return RankedCandidate(
            candidate: updated, isSongPreview: PreviewFilenameSemantics.isSongPreview(updated, facts: facts),
            maturity: identity != nil && maturity != .sketch ? .demo : maturity,
            version: previewVersion, titleMatches: tokenHits,
            deliveryFamily: isDelivery ? identity?.displayTitle.lowercased() : nil
        )
    }
}

/// Which comparison step separated two preview candidates (after scoring).
public enum PreviewRankingDecidingFactor: String, Sendable, Equatable, Codable {
    case songSuitability
    case deliveryLocation
    case score
    case productionMaturity
    case version
    case titleMatch
    case extensionFormat
    case duration
    case recency
    case filename
}

/// CPR-derived hints so preview ranking tracks the real project version, not orphan demo files.
public struct PreviewRankingProjectContext: Sendable, Equatable {
    public let anchorCPRVersion: Int?
    public let titleTokens: [String]

    public init(anchorCPRVersion: Int?, titleTokens: [String]) {
        self.anchorCPRVersion = anchorCPRVersion
        self.titleTokens = titleTokens
    }

    public static func from(
        projectVersions: [ProjectVersion],
        titleResolver: SongTitleResolver = SongTitleResolver()
    ) -> PreviewRankingProjectContext {
        let anchor = projectVersions.compactMap(\.detectedVersionNumber).max()
        let ranked = projectVersions.sorted { lhs, rhs in
            let lv = lhs.detectedVersionNumber ?? 0
            let rv = rhs.detectedVersionNumber ?? 0
            if lv != rv { return lv > rv }
            return lhs.modifiedAt > rhs.modifiedAt
        }
        let tokens: [String]
        if let fileName = ranked.first?.fileName,
           let title = titleResolver.titleFromCPRFileName(fileName) {
            tokens = Self.tokens(fromTitle: title)
        } else {
            tokens = []
        }
        return PreviewRankingProjectContext(anchorCPRVersion: anchor, titleTokens: tokens)
    }

    static func tokens(fromTitle title: String) -> [String] {
        title
            .lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 2 && !$0.allSatisfy(\.isNumber) }
    }
}
