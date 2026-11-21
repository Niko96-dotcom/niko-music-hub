import AppCore
import AppKit
import Foundation
import NikoMusicCore

/// What file access reads from the rest of the archive. `ArchiveLibraryStore` is
/// it in the app; the owner tests use a fake.
@MainActor
protocol ArchiveFileAccessLibrary: AnyObject {
    /// The visible catalog, to find the song a revealed path belongs to.
    var songs: [Song] { get }
    /// The loaded archive roots.
    var roots: [URL] { get }
    /// The configured output folder (display settings): new-song drafts live there.
    var displayedOutputFolder: URL { get }
    /// A Project Vault transfer owns the song's folder.
    func isVaultBlocked(_ song: Song) -> Bool
    /// Why the Vault blocks opening the song, nil when it does not.
    func vaultBlockReason(for song: Song) -> String?
    /// Writes the footer line (an action message).
    func setStatusMessage(_ message: String?)
}

/// Opening a song's project or preview and revealing a file, with what they
/// leave on screen: the nearby open error and the last dry-run path.
///
/// Rules it owns:
///
/// - A path opens or reveals only inside the archive roots, the output folder
///   or the song's own folder (`allowedOpenRoots`), resolved through
///   `PathSafety`; a song a Project Vault transfer owns opens nothing.
/// - An open failure shows nearby (`openError`, NMH-049) while the footer keeps
///   the technical line; a successful open or a new selection dismisses it.
/// - Dry-run opening hands nothing to a DAW and prints the E2E contract line.
///
/// `ArchiveLibraryStore` holds it; it holds the store weakly, and with the store
/// gone every song counts as Vault-blocked and nothing opens.
@MainActor
final class ArchiveFileAccessModel: ObservableObject {
    /// NMH-049: nearby open failure recovery (footer `statusMessage` stays the log).
    @Published private(set) var openError: String?
    @Published private(set) var lastDryRunLog: String?

    private let opener: MusicItemOpener
    private let pathSafety = PathSafety()
    private let fileActions: any FileActions
    private let diagnostics: Diagnostics
    private let dryRunOpen: Bool
    private weak var library: (any ArchiveFileAccessLibrary)?

    /// A Vault transfer owns the song's folder; true once the store is gone.
    private func isVaultBlocked(_ song: Song) -> Bool {
        library?.isVaultBlocked(song) ?? true
    }

    init(
        opener: MusicItemOpener,
        fileActions: any FileActions,
        diagnostics: Diagnostics,
        dryRunOpen: Bool,
        library: (any ArchiveFileAccessLibrary)?
    ) {
        self.opener = opener
        self.fileActions = fileActions
        self.diagnostics = diagnostics
        self.dryRunOpen = dryRunOpen
        self.library = library
    }

    /// A new selection dismisses the nearby open error, without a publish when
    /// there is none.
    func dismissOpenError() {
        if openError != nil {
            openError = nil
        }
    }

    // MARK: - Opening and revealing

    func openProjectVersion(_ version: ProjectVersion, for song: Song) throws {
        guard song.visibleProjectVersions.contains(where: { $0.id == version.id }) else { return }
        var selection = song
        selection.cprSelectionMode = .manual
        selection.manualMainCPRID = version.id
        try openLatestCPR(for: selection)
    }

    func openLatestCPR(for song: Song) throws {
        if let reason = library?.vaultBlockReason(for: song) {
            library?.setStatusMessage(reason)
            openError = reason
            throw MusicItemOpenerError.pathOutsideAllowedRoots(song.folderPath.standardizedFileURL)
        }
        do {
            if let result = try opener.openLatestCPR(
                for: song,
                dryRun: dryRunOpen,
                allowedRoots: allowedOpenRoots(for: song)
            ) {
                lastDryRunLog = result.path
                if dryRunOpen {
                    let displayPath = Song.displayDryRunPath(result.path)
                    diagnostics.scoped(to: .archive).log(.info, "Dry-run open project (redacted path: \(displayPath))")
                } else {
                    diagnostics.scoped(to: .archive).log(.info, "Opened project")
                }
                // NMH-049: a successful open dismisses the nearby open error.
                openError = nil
            } else {
                library?.setStatusMessage("No Cubase (.cpr) or Ableton Live (.als) project was found in this song folder.")
                openError = nil
            }
        } catch let error as MusicItemOpenerError {
            diagnostics.scoped(to: .archive).log(.error, "Open project failed: \(error.localizedDescription)")
            library?.setStatusMessage(Self.statusMessage(for: error))
            // NMH-049: nearby recovery keeps the footer as the technical log.
            if case .pathDoesNotExist = error {
                openError = ArchiveOpenErrorCopy.missingProject
            } else {
                openError = Self.statusMessage(for: error)
            }
            throw error
        }
    }

    func openMainPreview(for song: Song) throws {
        guard let id = song.mainPreviewCandidateID,
              let candidate = song.previewCandidates.first(where: { $0.id == id }) else {
            library?.setStatusMessage("No main preview was found for this song.")
            return
        }
        let resolved: URL
        do {
            resolved = try resolveRevealURL(candidate.filePath, for: song)
        } catch let error as MusicItemOpenerError {
            diagnostics.scoped(to: .archive).log(.error, "Open preview failed: \(error.localizedDescription)")
            library?.setStatusMessage(Self.statusMessage(for: error))
            openError = Self.statusMessage(for: error)
            throw error
        }
        if dryRunOpen {
            let path = resolved.path
            lastDryRunLog = path
            diagnostics.scoped(to: .archive).log(.info, "Dry-run open preview")
            return
        }
        fileActions.revealInFinder(resolved)
    }

    func preferredRevealURL(for song: Song) -> URL? {
        guard !isVaultBlocked(song) else { return nil }
        if let latest = song.effectiveLatestCPR?.filePath ?? song.visibleProjectVersions.first?.filePath {
            return latest
        }
        return song.folderPath
    }

    func revealInFinder(url: URL?) {
        guard let url else { return }
        do {
            let resolved = try resolveRevealURL(url)
            fileActions.revealInFinder(resolved)
        } catch let error as MusicItemOpenerError {
            diagnostics.scoped(to: .archive).log(.error, "Open project failed: \(error.localizedDescription)")
            library?.setStatusMessage(Self.statusMessage(for: error))
            diagnostics.log(.warning, "Reveal refused: \(error)")
        } catch {
            diagnostics.scoped(to: .archive).log(.error, "Reveal failed: \(error.localizedDescription)")
            library?.setStatusMessage("Cannot reveal path: \(error.localizedDescription)")
        }
    }

    func resolveRevealURL(_ url: URL, for song: Song? = nil) throws -> URL {
        let actionSong = song ?? catalogSong(containing: url)
        if let actionSong, isVaultBlocked(actionSong) {
            throw MusicItemOpenerError.pathOutsideAllowedRoots(url.standardizedFileURL)
        }
        let allowed = song.map { allowedOpenRoots(for: $0) } ?? allowedOpenRoots(includingURL: url)
        guard !allowed.isEmpty else {
            throw MusicItemOpenerError.pathOutsideAllowedRoots(url.standardizedFileURL)
        }
        do {
            return try pathSafety.resolve(url, allowedRoots: allowed)
        } catch PathSafetyError.pathOutsideAllowedRoots(let outside) {
            throw MusicItemOpenerError.pathOutsideAllowedRoots(outside)
        } catch PathSafetyError.pathDoesNotExist(let missing) {
            throw MusicItemOpenerError.pathDoesNotExist(missing)
        }
    }

    /// Archive roots plus the configured output folder (new-song drafts live
    /// there), plus the song's own folder when no Vault transfer owns it.
    func allowedOpenRoots(for song: Song? = nil, includingURL url: URL? = nil) -> [URL] {
        var allowed = (library?.roots ?? []).map(\.standardizedFileURL)
        let standardizedOutput = (library?.displayedOutputFolder ?? AppSettings.default.outputFolder.url).standardizedFileURL
        if !allowed.contains(where: { $0.path == standardizedOutput.path }) {
            allowed.append(standardizedOutput)
        }
        if let song, !isVaultBlocked(song) {
            appendSongFolderRoot(song.folderPath, to: &allowed)
        } else if let url, let song = catalogSong(containing: url), !isVaultBlocked(song) {
            appendSongFolderRoot(song.folderPath, to: &allowed)
        }
        return allowed
    }

    private func appendSongFolderRoot(_ folderPath: URL, to allowed: inout [URL]) {
        let songFolder = folderPath.standardizedFileURL
        if !allowed.contains(where: { songFolder.path == $0.path || songFolder.path.hasPrefix($0.path + "/") }) {
            allowed.append(songFolder)
        }
    }

    /// The catalog song whose folder is or contains `url`.
    private func catalogSong(containing url: URL) -> Song? {
        let candidatePath = url.standardizedFileURL.path
        return (library?.songs ?? []).first { catalogSong in
            let folderPath = catalogSong.folderPath.standardizedFileURL.path
            return candidatePath == folderPath || candidatePath.hasPrefix(folderPath + "/")
        }
    }

    static func statusMessage(for error: MusicItemOpenerError) -> String {
        switch error {
        case .pathDoesNotExist(let url):
            return "Path does not exist: \(url.path)"
        case .applicationOpenFailed(let url):
            return "Could not open \(url.lastPathComponent). Check that \(ProjectFileFormat(url: url)?.displayName ?? "its DAW") is installed and set as the default app for this file type."
        case .pathOutsideAllowedRoots(let url):
            return "Path is outside allowed archive roots: \(url.path)"
        }
    }
}

struct AppKitWorkspaceOpener: WorkspaceOpening {
    func open(_ url: URL) -> Bool {
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// NMH-049 copy: nearby recovery sentences for open/scan failures.
/// The footer `statusMessage` remains the technical log; these strings are
/// shown next to the failing action.
public enum ArchiveOpenErrorCopy {
    /// Nearby recovery copy for a missing project file (verbatim).
    public static let missingProject = "This project file is missing. Reveal the song folder or rescan."
    /// Scan card title (verbatim).
    public static let scanTitle = "Scan failed"
    /// Scan card body (verbatim). `scanError` equals this string.
    public static let scanBody = "The archive scan did not finish. Try again, or check that the folder is still available."
    /// Scan retry button (verb, verbatim).
    public static let tryAgain = "Try Again"
    /// Reveal button shown next to the open error (verbatim).
    public static let revealSongFolder = "Reveal Song Folder"
}
