import Foundation

public enum ReadOnlyArchivePolicyError: Error, Equatable, Sendable {
    case writeDenied(URL)
}

public struct ReadOnlyArchivePolicy: Sendable {
    @SendableFileManager private var fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        _fileManager = SendableFileManager(fileManager)
    }

    /// Returns false when a write under `archiveRoot` must be blocked.
    ///
    /// A write is denied when EITHER spelling of `url` is at or below the root:
    /// - its lexical path: the path as given (standardized, not resolved), and the
    ///   directory entries it passes (`PathSafety.passesThroughEntry`: each parent
    ///   resolved, the entry itself not followed). A write goes through the path it
    ///   names, so `Archive/diag.txt` is refused even when it is a symlink (dangling
    ///   or not) to a file outside: an atomic write would replace that entry.
    /// - its resolved path (symlinks followed, also through a missing tail and a
    ///   dangling link), so an outside path that points into an archive is refused.
    public func allowsWrite(at url: URL, archiveRoot: URL) -> Bool {
        let safety = PathSafety(fileManager: fileManager)
        return !safety.isContained(url, in: [archiveRoot])
            && !safety.passesThroughEntry(url, in: [archiveRoot])
            && !safety.isResolvedContained(url, in: [archiveRoot])
    }

    public func enforceNoWrite(at url: URL, archiveRoot: URL) throws {
        if !allowsWrite(at: url, archiveRoot: archiveRoot) {
            throw ReadOnlyArchivePolicyError.writeDenied(url)
        }
    }

    /// Denies a write when `url` is, lexically or resolved, inside any of the protected archive roots.
    public func enforceNoWrite(at url: URL, archiveRoots: [URL]) throws {
        for root in archiveRoots {
            try enforceNoWrite(at: url, archiveRoot: root)
        }
    }

    /// Policy self-check: returns true when the policy denies a write to a probe path under
    /// the archive root. This never touches the disk (no write, no delete), so it only proves
    /// that the policy itself guards the root, not that every writer consults the policy.
    public func writeProbeDenied(under archiveRoot: URL) -> Bool {
        let probeURL = archiveRoot
            .appendingPathComponent(".niko-music-hub-write-probe", isDirectory: false)
        do {
            try enforceNoWrite(at: probeURL, archiveRoot: archiveRoot)
            return false
        } catch ReadOnlyArchivePolicyError.writeDenied {
            return true
        } catch {
            return true
        }
    }
}
