import Foundation

public struct Song: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    @ArchiveFileURL public var folderPath: URL
    public let originalFolderName: String
    public internal(set) var displayTitle: String
    public var projectVersions: [ProjectVersion]
    public var previewCandidates: [PreviewCandidate]
    public var scanWarnings: [String]
    /// Trimmed text from `notes.txt` at the song folder root, when present.
    public var sidecarNotes: String?
    public var mainPreviewCandidateID: String?
    public var latestCPR: ProjectVersion?
    /// App-owned display override; never renames `folderPath` on disk.
    public var virtualTitle: String?
    public var aliases: [String]
    /// App-owned searchable note (distinct from read-only sidecar `notes.txt`).
    public var appNote: String?
    public var previewSelectionMode: PreviewSelectionMode
    public var ignoredPreviewCandidateIDs: [String]
    public var collaboratorIDs: [String]
    /// Resolved at merge time for search; not persisted in the archive index snapshot.
    public var collaboratorNames: [String]
    /// App-owned workflow status; never writes into Cubase/music folders.
    public var workflowStatus: ProjectWorkflowStatus?
    /// Where the owner placed the song in its board lane: a sort key among the
    /// lane's songs, nil until placed (`ArchiveBoardProjection`).
    public var boardPosition: Double?
    public var isIgnored: Bool
    public var cprSelectionMode: CPRSelectionMode
    public var manualMainCPRID: String?
    public var ignoredCPRVersionIDs: [String]

    // Legacy CPR property/coding names are retained for saved metadata compatibility.
    public var effectiveLatestProject: ProjectVersion? { effectiveLatestCPR }
    public var openProjectLabel: String {
        effectiveLatestProject.map { "Open in \($0.applicationName)" } ?? "Open project"
    }

    public var projectFormats: [ProjectFileFormat] {
        ProjectFileFormat.allCases.filter { format in projectVersions.contains { $0.format == format } }
    }

    public var effectiveDisplayTitle: String {
        if let virtualTitle {
            let trimmed = virtualTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return displayTitle
    }

    /// Resolved file URL of the main preview candidate, when one is set.
    public var mainPreviewURL: URL? {
        guard let mainPreviewCandidateID else { return nil }
        return previewCandidates.first { $0.id == mainPreviewCandidateID }?.filePath
    }

    /// True when stems-like exports are detected (SPEC §10 Has Stems shelf).
    public var hasStems: Bool {
        previewCandidates.contains {
            $0.folderRole == .stems || $0.detectedRole == .stems
        }
    }

    /// Visible Cubase and Ableton versions after user ignores.
    public var visibleProjectVersions: [ProjectVersion] {
        projectVersions.filter { !ignoredCPRVersionIDs.contains($0.id) }
    }

    /// Effective main project after manual/auto selection and ignores (legacy persisted names).
    public var effectiveLatestCPR: ProjectVersion? {
        let visible = visibleProjectVersions
        switch cprSelectionMode {
        case .manual:
            if let manualID = manualMainCPRID,
               let manual = visible.first(where: { $0.id == manualID }) {
                return manual
            }
            fallthrough
        case .auto:
            if let latest = latestCPR, visible.contains(where: { $0.id == latest.id }) {
                return latest
            }
            return visible.max(by: { $0.modifiedAt < $1.modifiedAt })
        }
    }

    public init(
        folderPath: URL,
        originalFolderName: String,
        displayTitle: String,
        projectVersions: [ProjectVersion] = [],
        previewCandidates: [PreviewCandidate] = [],
        scanWarnings: [String] = [],
        sidecarNotes: String? = nil,
        mainPreviewCandidateID: String? = nil,
        latestCPR: ProjectVersion? = nil,
        virtualTitle: String? = nil,
        aliases: [String] = [],
        appNote: String? = nil,
        previewSelectionMode: PreviewSelectionMode = .auto,
        ignoredPreviewCandidateIDs: [String] = [],
        collaboratorIDs: [String] = [],
        collaboratorNames: [String] = [],
        workflowStatus: ProjectWorkflowStatus? = nil,
        boardPosition: Double? = nil,
        isIgnored: Bool = false,
        cprSelectionMode: CPRSelectionMode = .auto,
        manualMainCPRID: String? = nil,
        ignoredCPRVersionIDs: [String] = []
    ) {
        self._folderPath = ArchiveFileURL(wrappedValue: folderPath)
        self.originalFolderName = originalFolderName
        self.displayTitle = displayTitle
        self.projectVersions = projectVersions
        self.previewCandidates = previewCandidates
        self.scanWarnings = scanWarnings
        self.sidecarNotes = sidecarNotes
        self.mainPreviewCandidateID = mainPreviewCandidateID
        self.latestCPR = latestCPR
        self.virtualTitle = virtualTitle
        self.aliases = aliases
        self.appNote = appNote
        self.previewSelectionMode = previewSelectionMode
        self.ignoredPreviewCandidateIDs = ignoredPreviewCandidateIDs
        self.collaboratorIDs = collaboratorIDs
        self.collaboratorNames = collaboratorNames
        self.workflowStatus = workflowStatus
        self.boardPosition = boardPosition
        self.isIgnored = isIgnored
        self.cprSelectionMode = cprSelectionMode
        self.manualMainCPRID = manualMainCPRID
        self.ignoredCPRVersionIDs = ignoredCPRVersionIDs
        self.id = RootLevelSongIdentity.songID(folderPath: folderPath, versions: projectVersions)
    }

    /// Scan warnings safe for on-screen display (redacts embedded home paths).
    public func displayScanWarnings(homeDirectory: String? = nil) -> [String] {
        scanWarnings.map {
            DiagnosticsPathRedactor.redactPathsInText($0, homeDirectory: homeDirectory)
        }
    }

    /// Sidecar `notes.txt` text safe for on-screen display (redacts embedded home paths).
    public func displaySidecarNotes(homeDirectory: String? = nil) -> String? {
        guard let sidecarNotes else { return nil }
        return DiagnosticsPathRedactor.redactPathsInText(sidecarNotes, homeDirectory: homeDirectory)
    }

    /// Redacts a CPR/open path for song detail and cards.
    public static func displayDryRunPath(_ path: String, homeDirectory: String? = nil) -> String {
        DiagnosticsPathRedactor.redact(path, homeDirectory: homeDirectory)
    }

    private enum CodingKeys: String, CodingKey {
        case folderPath
        case originalFolderName
        case displayTitle
        case projectVersions
        case previewCandidates
        case scanWarnings
        case sidecarNotes
        case mainPreviewCandidateID
        case latestCPR
        case virtualTitle
        case aliases
        case appNote
        case previewSelectionMode
        case ignoredPreviewCandidateIDs
        case collaboratorIDs
        case collaboratorNames
        case workflowStatus
        case boardPosition
        case isIgnored
        case cprSelectionMode
        case manualMainCPRID
        case ignoredCPRVersionIDs
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedFolderPath = try container.decode(URL.self, forKey: .folderPath)
        _folderPath = ArchiveFileURL(wrappedValue: decodedFolderPath)
        originalFolderName = try container.decode(String.self, forKey: .originalFolderName)
        displayTitle = try container.decode(String.self, forKey: .displayTitle)
        projectVersions = try container.decodeIfPresent([ProjectVersion].self, forKey: .projectVersions) ?? []
        previewCandidates = try container.decodeIfPresent([PreviewCandidate].self, forKey: .previewCandidates) ?? []
        scanWarnings = try container.decodeIfPresent([String].self, forKey: .scanWarnings) ?? []
        sidecarNotes = try container.decodeIfPresent(String.self, forKey: .sidecarNotes)
        mainPreviewCandidateID = try container.decodeIfPresent(String.self, forKey: .mainPreviewCandidateID)
        latestCPR = try container.decodeIfPresent(ProjectVersion.self, forKey: .latestCPR)
        virtualTitle = try container.decodeIfPresent(String.self, forKey: .virtualTitle)
        aliases = try container.decodeIfPresent([String].self, forKey: .aliases) ?? []
        appNote = try container.decodeIfPresent(String.self, forKey: .appNote)
        previewSelectionMode = try container.decodeIfPresent(PreviewSelectionMode.self, forKey: .previewSelectionMode) ?? .auto
        ignoredPreviewCandidateIDs = try container.decodeIfPresent([String].self, forKey: .ignoredPreviewCandidateIDs) ?? []
        collaboratorIDs = try container.decodeIfPresent([String].self, forKey: .collaboratorIDs) ?? []
        collaboratorNames = try container.decodeIfPresent([String].self, forKey: .collaboratorNames) ?? []
        workflowStatus = try container.decodeIfPresent(ProjectWorkflowStatus.self, forKey: .workflowStatus)
        boardPosition = try container.decodeIfPresent(Double.self, forKey: .boardPosition)
        isIgnored = try container.decodeIfPresent(Bool.self, forKey: .isIgnored) ?? false
        cprSelectionMode = try container.decodeIfPresent(CPRSelectionMode.self, forKey: .cprSelectionMode) ?? .auto
        manualMainCPRID = try container.decodeIfPresent(String.self, forKey: .manualMainCPRID)
        ignoredCPRVersionIDs = try container.decodeIfPresent([String].self, forKey: .ignoredCPRVersionIDs) ?? []
        id = RootLevelSongIdentity.songID(folderPath: decodedFolderPath, versions: projectVersions)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(folderPath, forKey: .folderPath)
        try container.encode(originalFolderName, forKey: .originalFolderName)
        try container.encode(displayTitle, forKey: .displayTitle)
        try container.encode(projectVersions, forKey: .projectVersions)
        try container.encode(previewCandidates, forKey: .previewCandidates)
        try container.encode(scanWarnings, forKey: .scanWarnings)
        try container.encodeIfPresent(sidecarNotes, forKey: .sidecarNotes)
        try container.encodeIfPresent(mainPreviewCandidateID, forKey: .mainPreviewCandidateID)
        try container.encodeIfPresent(latestCPR, forKey: .latestCPR)
        try container.encodeIfPresent(virtualTitle, forKey: .virtualTitle)
        try container.encode(aliases, forKey: .aliases)
        try container.encodeIfPresent(appNote, forKey: .appNote)
        try container.encode(previewSelectionMode, forKey: .previewSelectionMode)
        try container.encode(ignoredPreviewCandidateIDs, forKey: .ignoredPreviewCandidateIDs)
        try container.encode(collaboratorIDs, forKey: .collaboratorIDs)
        try container.encode(collaboratorNames, forKey: .collaboratorNames)
        try container.encodeIfPresent(workflowStatus, forKey: .workflowStatus)
        try container.encodeIfPresent(boardPosition, forKey: .boardPosition)
        try container.encode(isIgnored, forKey: .isIgnored)
        try container.encode(cprSelectionMode, forKey: .cprSelectionMode)
        try container.encodeIfPresent(manualMainCPRID, forKey: .manualMainCPRID)
        try container.encode(ignoredCPRVersionIDs, forKey: .ignoredCPRVersionIDs)
    }
}

extension Array where Element == Song {
    /// The songs that differ from the song with the same id in `held`, or that `held` does not contain,
    /// in their original order.
    ///
    /// A rescan hands back every song of the catalog, nearly all of them equal to what is already held; what has to
    /// react to a changed song (analysis caches, plugin summaries) only needs the few that are not. Songs that
    /// share storage with the held one are equal without a field-by-field comparison, and the rest compare on several
    /// cores (`ParallelMap`).
    public func songsDiffering(from held: [String: Song]) -> [Song] {
        songsDiffering { held[$0] }
    }

    /// The same with a lookup by id.
    public func songsDiffering(from held: @Sendable (String) -> Song?) -> [Song] {
        let differs: [Bool] = ParallelMap.map(self) { song in held(song.id) != song }
        return zip(self, differs).compactMap { $1 ? $0 : nil }
    }
}

public enum CPRSelectionMode: String, Sendable, Codable, Equatable {
    case auto
    case manual
}

public enum PreviewSelectionMode: String, Sendable, Codable, Equatable {
    case auto
    case manual
}

/// Loose project versions share an identity; their opening path still names the latest file.
/// The same filename grouping is used by scanning and by legacy metadata migration.
public enum RootLevelSongIdentity {
    // This grouping is part of the persisted key grammar; changing it requires a key migration.
    static func groupKey(for version: ProjectVersion) -> String {
        let title = SongTitleResolver().bestTitle(from: [version])
            ?? (version.fileName as NSString).deletingPathExtension
        return title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let prefix = "loose-project:"

    /// False for the path that every song folder has as its ID.
    static func isLooseProjectID(_ id: String) -> Bool { id.utf8.starts(with: prefix.utf8) }

    public static func id(forProjectFile file: URL) -> String? {
        guard file.isFileURL, ProjectFileFormat(url: file) != nil else { return nil }
        let version = ProjectVersion(filePath: file, fileName: file.lastPathComponent, modifiedAt: .distantPast)
        let root = file.deletingLastPathComponent().standardizedFileURL.absoluteString
        let key = Data(groupKey(for: version).utf8).base64EncodedString()
        return "\(prefix)\(root)#\(key)"
    }

    static func songID(folderPath: URL, versions: [ProjectVersion]) -> String {
        let path = folderPath.standardizedFileURL.path
        // Almost every song is a folder: avoid walking its versions to decide that.
        guard let id = id(forProjectFile: folderPath),
              versions.contains(where: { $0.filePath.standardizedFileURL.path == path }) else { return path }
        return id
    }
}
