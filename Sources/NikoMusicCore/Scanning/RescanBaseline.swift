import Darwin
import Foundation

/// The songs of an earlier scan, and for each song folder the proof that a scan of it would give that song again.
///
/// A fingerprint is one hash over three things: the rules a scan follows (`rules`), the state of the song folder on
/// disk (`SongFolderState`) and every value the scan read from it. It says "this folder, scanned by these rules,
/// gave this song", which stays true whatever happens later. So it does not matter which songs, snapshot or
/// metadata were saved with it: if anything differs, the hash differs and the folder is scanned.
///
/// Only the rescan after launch gets a baseline. Rescan, file changes and new roots read every file again.
public struct RescanBaseline: Sendable {
    /// Raise it when a scan of an unchanged song folder can give a different song. `PreviewAutoSelectionNormalizer`
    /// has its own version for the preview rules, and `appBuild` covers a release that forgot this one.
    static let scannerVersion = 1
    /// A write in the same moment as a scan can leave times the scan already saw. Such a folder is left out.
    private static let settlingSeconds = 2.0

    let fingerprints: [String: Data]
    private let songs: [String: Song]
    private let rules: FingerprintBytes
    private let settledBefore: Double

    /// Create it before the scan starts. `songs` may carry user metadata; `fingerprints` are keyed by song ID.
    public init(songs: [Song], fingerprints: [String: Data], appBuild: String, startedAt: Date = Date()) {
        self.init(songs: songs, fingerprints: fingerprints, appBuild: appBuild, startedAt: startedAt, nameOrder: Self.nameOrder)
    }

    init(songs: [Song], fingerprints: [String: Data], appBuild: String, startedAt: Date, nameOrder: [String]) {
        self.songs = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.fingerprints = fingerprints
        settledBefore = startedAt.timeIntervalSince1970 - Self.settlingSeconds
        var rules = FingerprintBytes()
        rules.add(Self.scannerVersion)
        rules.add(PreviewAutoSelectionNormalizer.currentVersion)
        rules.add(appBuild)
        // Audio files other than WAV are read by a system framework.
        rules.add(Self.systemBuild)
        rules.add(list: nameOrder) { $0.add($1) }
        self.rules = rules
    }

    /// Equal previews are ranked by name in the user's language and "List sort order" (System Settings).
    static var nameOrder: [String] { [Locale.current.identifier, Locale.current.collatorIdentifier ?? ""] }

    /// The song a scan of `folder` would give, without the user's metadata. Nil: scan the folder.
    func song(for folder: URL, in state: SongFolderState) -> (song: Song, fingerprint: Data)? {
        let id = folder.standardizedFileURL.path
        guard let expected = fingerprints[id], let song = songs[id]?.asScanned,
              song.folderPath.absoluteString == folder.absoluteString,
              fingerprint(of: song, in: state) == expected else { return nil }
        return (song, expected)
    }

    /// The fingerprint of a folder that was just scanned, with its state before and after the scan. Nil: unsure.
    func fingerprint(of song: Song, before: SongFolderState, after: @autoclosure () -> SongFolderState?) -> Data? {
        guard before.newestTime < settledBefore,
              // A file that could not be opened looks like one without a duration, or like no notes.
              song.previewCandidates.allSatisfy({ $0.durationSeconds != nil }),
              song.sidecarNotes != nil || !before.hasSidecarNotes,
              before == after() else { return nil }
        return fingerprint(of: song, in: before)
    }

    private func fingerprint(of song: Song, in state: SongFolderState) -> Data {
        var bytes = rules
        bytes.add(state.digest)
        bytes.add(scanned: song)
        return bytes.digest
    }

    private static let systemBuild: String = {
        var length = 0
        guard sysctlbyname("kern.osversion", nil, &length, nil, 0) == 0 else { return "" }
        var value = [UInt8](repeating: 0, count: length)
        guard sysctlbyname("kern.osversion", &value, &length, nil, 0) == 0 else { return "" }
        return String(decoding: value.prefix { $0 != 0 }, as: UTF8.self)
    }()
}

private extension Song {
    /// The song as the scanner built it. Nil when a choice of the user changed what the scan had found.
    var asScanned: Song? {
        guard previewSelectionMode == .auto, ignoredPreviewCandidateIDs.isEmpty,
              cprSelectionMode == .auto, ignoredCPRVersionIDs.isEmpty else { return nil }
        return Song(
            folderPath: folderPath,
            originalFolderName: originalFolderName,
            displayTitle: displayTitle,
            projectVersions: projectVersions,
            previewCandidates: previewCandidates,
            scanWarnings: scanWarnings,
            sidecarNotes: sidecarNotes,
            mainPreviewCandidateID: mainPreviewCandidateID,
            latestCPR: latestCPR
        )
    }
}

extension FingerprintBytes {
    /// Every value a scan fills in; `RescanBaselineTests` fails when a new one is missing here.
    mutating func add(scanned song: Song) {
        add(song.id)
        add(song.folderPath.absoluteString)
        add(song.originalFolderName)
        add(song.displayTitle)
        add(list: song.projectVersions) { $0.add($1) }
        add(list: song.previewCandidates) { $0.add($1) }
        add(list: song.scanWarnings) { $0.add($1) }
        add(optional: song.sidecarNotes) { $0.add($1) }
        add(optional: song.mainPreviewCandidateID) { $0.add($1) }
        add(optional: song.latestCPR) { $0.add($1) }
    }

    private mutating func add(_ version: ProjectVersion) {
        add(version.id)
        add(version.filePath.absoluteString)
        add(version.fileName)
        add(version.modifiedAt.timeIntervalSinceReferenceDate)
        add(optional: version.detectedVersionNumber) { $0.add($1) }
    }

    private mutating func add(_ preview: PreviewCandidate) {
        add(preview.id)
        add(preview.filePath.absoluteString)
        add(preview.fileName)
        add(preview.folderRole.rawValue)
        add(preview.modifiedAt.timeIntervalSinceReferenceDate)
        add(preview.detectedRole.rawValue)
        add(preview.fileExtension)
        add(optional: preview.detectedVersionNumber) { $0.add($1) }
        add(optional: preview.durationSeconds) { $0.add($1) }
        add(optional: preview.namedDeliveryModifiedAt) { $0.add($1.timeIntervalSinceReferenceDate) }
        add(preview.confidenceScore)
        add(list: preview.confidenceReasons) { $0.add($1) }
    }
}
