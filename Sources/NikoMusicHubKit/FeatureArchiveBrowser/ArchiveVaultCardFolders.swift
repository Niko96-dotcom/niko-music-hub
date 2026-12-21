import Foundation
import NikoMusicCore

/// Where the songs' folders resolve on disk, kept between two card passes.
///
/// Resolving 10,000 folders takes about 0.4 s and cards are rebuilt after every
/// catalog change, so a pass resolves only the folders it does not know.
///
/// For display only. A kept folder says which card a song shows; a Vault
/// action, an admission or a permission check resolves the song's folder again
/// (`ArchiveVaultObservation.snapshot(for:)`, `blocksGenericFileActions(for:)`,
/// `snapshotAllowsWorkflowMutation(for:)`).
struct ArchiveVaultCardFolders {
    struct Folder: Equatable, Sendable {
        /// The folder's key in the snapshot path index (`KeepLocalPins.canonicalFolderPath`).
        let canonicalPath: String
        let isInActiveRoot: Bool
        /// A path through a symbolic link resolves to another one once a missing
        /// folder is back, so the answer for a missing folder does not last.
        let exists: Bool
    }

    /// The resolved Active root the folders were compared with; nil without one.
    let activeRoot: [String]?
    /// By the song's folder path as the catalog spells it.
    private var known: [String: Folder] = [:]

    init(activeRoot: URL? = nil) {
        self.activeRoot = activeRoot.map(Self.resolvedComponents(ofRoot:))
    }

    static func resolvedComponents(ofRoot root: URL) -> [String] {
        root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
    }

    /// The kept folder of a path as the catalog spells it; never asks the disk.
    func knownFolder(at path: String) -> Folder? {
        known[path]
    }

    /// Looks at the disk and keeps the answer.
    mutating func resolve(_ song: Song) -> Folder {
        let folder = Self.resolve(song.folderPath, activeRoot: activeRoot)
        known[song.folderPath.path] = folder
        return folder
    }

    /// The folders of `songs`, in their order. Looks at the disk for each folder
    /// that is not known and for each song `needsDisk` names.
    mutating func folders(
        for songs: [Song],
        resolvingAgain needsDisk: (_ song: Song, _ path: String, _ known: Folder) -> Bool
    ) -> [Folder] {
        let paths = songs.map(\.folderPath.path)
        var folders = zip(songs, paths).map { song, path -> Folder? in
            guard let folder = known[path], !needsDisk(song, path, folder) else { return nil }
            return folder
        }
        let missing = folders.indices.filter { folders[$0] == nil }
        let resolved = ParallelMap.map(missing.map { songs[$0].folderPath }) { [activeRoot] in
            Self.resolve($0, activeRoot: activeRoot)
        }
        for (index, folder) in zip(missing, resolved) {
            folders[index] = folder
            known[paths[index]] = folder
        }
        return folders.compactMap(\.self)
    }

    /// Looks at the disk and keeps nothing.
    static func resolve(_ folder: URL, activeRoot: [String]?) -> Folder {
        let resolved = folder.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalPath = KeepLocalPins.canonicalPath(ofResolvedFolder: resolved)
        return Folder(
            canonicalPath: canonicalPath,
            isInActiveRoot: activeRoot.map { resolved.pathComponents.starts(with: $0) } ?? false,
            exists: FileManager.default.fileExists(atPath: canonicalPath)
        )
    }
}
