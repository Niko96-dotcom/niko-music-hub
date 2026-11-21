import AppCore
import Combine
import Foundation
import NikoMusicCore

/// What an edit commit did, so callers that chain follow-up work (the Done
/// confirmations) never continue after a refused metadata step.
///
/// Not `@discardableResult`, and every target builds with warnings as errors:
/// a caller that registers Undo/Redo, queues Vault work or reports success must
/// branch on it (a refused save still registered Undo in 3563f2e and still
/// archived in af1fefd). A plain edit whose refusal already reported its own
/// warning writes `_ =`.
enum MetadataCommitOutcome: Equatable {
    /// The visible song changed and the store accepted it (or the deliberate
    /// in-memory mode has no store).
    case saved
    /// The visible song changed but the store rejected the write, so the
    /// change is not durable. A warning was reported.
    case savedWithWarning
    /// Nothing changed: the edit was gated (Vault transfer, integrity, missing
    /// storage), the song is no longer in the catalog, or a late store
    /// backstop refused it. Gate refusals report their own warning.
    case refused
}

/// The library the metadata controller edits: the catalog it reads and replaces
/// songs in, the roots and generation the delayed index persist is bound to, and
/// the footer it reports to. `ArchiveLibraryStore` is it in the app; the
/// owner tests use a fake.
@MainActor
protocol ArchiveMetadataLibrary: AnyObject {
    var songs: [Song] { get }
    var scannedSongs: [Song] { get }
    var collaborators: [Collaborator] { get }
    var roots: [URL] { get }
    var rootGeneration: UInt64 { get }
    /// When the last scan ran; nil before the first one.
    var lastScanDate: Date? { get }
    /// Writes one edited song into the catalog (by id, no projection).
    func replaceEditedSong(_ song: Song)
    /// After a repair: a song-details warning on show becomes this one, or
    /// clears when nil. Any other warning stays.
    func refreshSongDetailsWarning(_ warning: String?)
    func recordPersistenceWarning(_ warning: String)
    func setStatusMessage(_ message: String?)
    func setProjectVaultStatusMessage(_ message: String?)
}

/// The Project Vault gates of an edit and the Done hand-off. The Vault owner is
/// it in the app; the owner tests use a fake.
@MainActor
protocol ArchiveMetadataVaultGates: AnyObject {
    func blocksGenericProjectVaultFileActions(for song: Song) -> Bool
    func canMutateWorkflowStatus(for song: Song) -> Bool
    func canArchiveInProjectVault(_ song: Song) -> Bool
    func requestWorkflowDoneArchive(for song: Song)
    func revokeBoundDoneWork(for songID: String)
}

/// Single MainActor owner for song-metadata mutation, gating, persistence
/// ordering, notes/status undo, repair IDs, and delayed index persistence.
///
/// `ArchiveCatalogCoordinator` stays the lower-level merge/store owner; this
/// controller owns the edit-level ordering on top of it. Its library and Vault
/// peers come in through the initializer and are held weakly: when a peer is
/// gone, every edit fails closed (gates refuse, snapshot-dependent work
/// no-ops, no default generation).
@MainActor
final class ArchiveMetadataController: ObservableObject {
    // MARK: - Lower-level catalog (intact, shared integrity)

    let catalog: ArchiveCatalogCoordinator

    // MARK: - Owned undo state

    /// Owned fallback stack. Never created per-window; the window manager is
    /// bound weakly while the pane is active.
    let ownedUndoManager = UndoManager()
    private(set) var injectedUndoManager: UndoManager?
    weak private(set) var boundWindowUndoManager: UndoManager?
    let undoTarget = ArchiveWorkflowUndoTarget()

    // MARK: - Owned repair + index lifecycle

    @Published private(set) var repairSongIDs: Set<String> = []
    private(set) var indexPersistTask: Task<Void, Never>?

    // MARK: - Peers (weak, set once by the initializer)

    private weak var library: (any ArchiveMetadataLibrary)?
    private weak var vault: (any ArchiveMetadataVaultGates)?

    init(
        catalog: ArchiveCatalogCoordinator,
        library: (any ArchiveMetadataLibrary)?,
        vault: (any ArchiveMetadataVaultGates)?
    ) {
        self.catalog = catalog
        self.library = library
        self.vault = vault
        undoTarget.controller = self
    }

    deinit {
        indexPersistTask?.cancel()
    }

    // MARK: - Undo managers (owned/injected/weak window-bound)

    /// Manager for fresh edits: injected test precedence, native window
    /// primary, owned fallback. Never creates a manager.
    var effectiveUndoManager: UndoManager? {
        injectedUndoManager ?? boundWindowUndoManager ?? ownedUndoManager
    }

    /// Manager currently driving an undo/redo, so the inverse re-registers on
    /// the same stack that drove it. Falls back to `effectiveUndoManager` for
    /// fresh edits.
    var drivingUndoManager: UndoManager? {
        let candidates: [UndoManager?] = [
            injectedUndoManager,
            boundWindowUndoManager,
            ownedUndoManager,
        ]
        for candidate in candidates {
            if let manager = candidate, manager.isUndoing || manager.isRedoing {
                return manager
            }
        }
        return effectiveUndoManager
    }

    /// Intentional test injection. Replaces the writable-storage alias;
    /// production uses the window binding or the owned fallback.
    func bindInjectedUndoManager(_ manager: UndoManager?) {
        injectedUndoManager = manager
    }

    /// Primary native route: publish the window's EXISTING undo manager while
    /// the pane is active. Never creates a manager. Scrub removes only this
    /// owner's actions, leaving unrelated window actions intact.
    func bindWindowUndoManager(_ manager: UndoManager?) {
        if boundWindowUndoManager === manager { return }
        if let old = boundWindowUndoManager {
            old.removeAllActions(withTarget: undoTarget)
        }
        boundWindowUndoManager = manager
    }

    func unbindWindowUndoManager() {
        if let old = boundWindowUndoManager {
            old.removeAllActions(withTarget: undoTarget)
        }
        boundWindowUndoManager = nil
    }

    // MARK: - Notes edits (normalized once, single atomic commit)

    func updateVirtualTitle(for song: Song, title: String) {
        _ = commitVirtualTitle(for: song, title: title)
    }

    /// Single-field title edit that reports its outcome, so a form that keeps
    /// a draft can leave it dirty when the save is refused.
    func commitVirtualTitle(for song: Song, title: String) -> MetadataCommitOutcome {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return commitNotes(for: song) { metadata, _ in
            metadata.virtualTitle = trimmed.isEmpty ? nil : trimmed
        }
    }

    func updateAppNote(for song: Song, note: String) {
        _ = commitAppNote(for: song, note: note)
    }

    func commitAppNote(for song: Song, note: String) -> MetadataCommitOutcome {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        return commitNotes(for: song) { metadata, _ in
            metadata.appNote = trimmed.isEmpty ? nil : trimmed
        }
    }

    func updateAliases(for song: Song, aliasesText: String) {
        _ = commitAliases(for: song, aliasesText: aliasesText)
    }

    func commitAliases(for song: Song, aliasesText: String) -> MetadataCommitOutcome {
        let aliases = aliasesText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return commitNotes(for: song) { metadata, _ in
            metadata.aliases = aliases
        }
    }

    /// Single-commit title/aliases/note edit. Normalizes exactly like the
    /// single-field updaters, then goes through the one apply/commit path so
    /// a three-field save persists/replaces/recomputes once. Unrelated stored
    /// fields are preserved by the merge.
    func applySongNotes(
        for song: Song,
        virtualTitle: String,
        aliasesText: String,
        appNote: String
    ) -> MetadataCommitOutcome {
        applySongNotes(for: song, virtualTitle: virtualTitle, aliasesText: aliasesText, appNote: appNote, registerUndo: true)
    }

    private func applySongNotes(
        for song: Song,
        virtualTitle: String,
        aliasesText: String,
        appNote: String,
        registerUndo: Bool
    ) -> MetadataCommitOutcome {
        let trimmedTitle = virtualTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNote = appNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let aliases = aliasesText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return commitNotes(for: song, registerUndo: registerUndo) { metadata, _ in
            metadata.virtualTitle = trimmedTitle.isEmpty ? nil : trimmedTitle
            metadata.aliases = aliases
            metadata.appNote = trimmedNote.isEmpty ? nil : trimmedNote
        }
    }

    /// A notes edit and its "Edit Song Notes" Undo (NMH-048), registered here
    /// for every note commit: only when the edit was not refused and a note
    /// value changed, with the values the catalog held before the edit. Undo
    /// restores only these SQLite values; music files are never written.
    private func commitNotes(
        for song: Song,
        registerUndo: Bool = true,
        mutate: (inout SongUserMetadata, inout Song) -> Void
    ) -> MetadataCommitOutcome {
        let before = library?.songs.first(where: { $0.id == song.id }) ?? song
        let result = mergeAndCommit(for: song, mutate: mutate)
        if registerUndo, result.outcome != .refused, let after = result.merged,
           after.virtualTitle != before.virtualTitle || after.aliases != before.aliases || after.appNote != before.appNote {
            registerMetadataUndo(
                songID: song.id,
                previousVirtualTitle: before.virtualTitle,
                previousAliases: before.aliases,
                previousAppNote: before.appNote
            )
        }
        return result.outcome
    }

    func flushMetadataDrafts(
        songID: String,
        virtualTitle: String,
        aliases: String,
        appNote: String
    ) {
        guard let songs = library?.songs,
              let song = songs.first(where: { $0.id == songID }) else { return }
        _ = applySongNotes(for: song, virtualTitle: virtualTitle, aliasesText: aliases, appNote: appNote)
    }

    func statusHistory(for song: Song, limit: Int = 5) -> [WorkflowStatusChange] {
        guard let reader = catalog.songMetadataStore as? WorkflowStatusHistoryReading else {
            return []
        }
        let all = (try? reader.statusHistory(forSongID: song.id)) ?? []
        return Array(all.suffix(limit))
    }

    private func registerMetadataUndo(
        songID: String,
        previousVirtualTitle: String?,
        previousAliases: [String],
        previousAppNote: String?,
        actionName: String = "Edit Song Notes"
    ) {
        guard let undoManager = drivingUndoManager else { return }
        undoManager.registerUndo(withTarget: undoTarget) { target in
            MainActor.assumeIsolated {
                target.undoMetadata(
                    songID: songID,
                    previousVirtualTitle: previousVirtualTitle,
                    previousAliases: previousAliases,
                    previousAppNote: previousAppNote,
                    actionName: actionName
                )
            }
        }
        if !undoManager.isUndoing, !undoManager.isRedoing {
            undoManager.setActionName(actionName)
        }
    }

    func undoMetadata(
        songID: String,
        previousVirtualTitle: String?,
        previousAliases: [String],
        previousAppNote: String?,
        actionName: String = "Edit Song Notes"
    ) {
        guard let songs = library?.songs,
              let song = songs.first(where: { $0.id == songID }) else { return }
        let currentTitle = song.virtualTitle
        let currentAliases = song.aliases
        let currentNote = song.appNote
        let outcome = applySongNotes(
            for: song,
            virtualTitle: previousVirtualTitle ?? "",
            aliasesText: previousAliases.joined(separator: ", "),
            appNote: previousAppNote ?? "",
            registerUndo: false
        )
        // A refused commit restored nothing, so there is nothing to redo.
        guard outcome != .refused else { return }
        registerMetadataUndo(
            songID: songID,
            previousVirtualTitle: currentTitle,
            previousAliases: currentAliases,
            previousAppNote: currentNote,
            actionName: actionName
        )
    }

    // MARK: - Workflow status (ordinary commits; Done capture stays in VM/Vault)

    func applyWorkflowStatus(
        _ status: ProjectWorkflowStatus?,
        for song: Song,
        boardPosition: Double? = nil,
        registerUndo: Bool = true
    ) {
        updateWorkflowStatus(for: song, status: status, boardPosition: boardPosition, registerUndo: registerUndo)
    }

    /// `boardPosition` places the song in its lane (a board drop, which may keep
    /// the status). Without one, a status change clears the song's place, so it
    /// sorts by recent work in its new lane, and an unchanged status changes
    /// nothing. Status and place change in one save and one Undo step.
    func updateWorkflowStatus(
        for song: Song,
        status: ProjectWorkflowStatus?,
        boardPosition: Double? = nil,
        registerUndo: Bool = true
    ) {
        guard vault?.canMutateWorkflowStatus(for: song) ?? false else { return }
        guard let songs = library?.songs else { return }
        let current = songs.first(where: { $0.id == song.id }) ?? song
        let previous = current.workflowStatus
        let previousPosition = current.boardPosition
        guard previous != status || (boardPosition != nil && boardPosition != previousPosition) else { return }
        if status == .done, previous != .done {
            if vault?.canArchiveInProjectVault(song) ?? false {
                vault?.requestWorkflowDoneArchive(for: song)
                return
            }
        }
        let outcome = commitWorkflowStatus(status, boardPosition: boardPosition, for: song)
        if previous == .done, status != .done {
            // Revoked even when the save was refused: cancelling pending Done archive work is the fail-safe direction.
            vault?.revokeBoundDoneWork(for: song.id)
        }
        // A refused commit changed nothing, so there is nothing to undo.
        guard outcome != .refused else { return }
        if registerUndo {
            registerWorkflowStatusUndo(
                songID: song.id,
                previousStatus: previous,
                previousPosition: previousPosition,
                actionName: previous == status ? "Move Song" : "Change Workflow Status"
            )
        }
    }

    func commitWorkflowStatus(
        _ status: ProjectWorkflowStatus?,
        boardPosition: Double? = nil,
        for song: Song
    ) -> MetadataCommitOutcome {
        applyMetadataMerge(for: song) { metadata, _ in
            metadata.workflowStatus = status
            metadata.boardPosition = boardPosition
        }
    }

    func registerWorkflowStatusUndo(
        songID: String,
        previousStatus: ProjectWorkflowStatus?,
        previousPosition: Double?,
        actionName: String
    ) {
        guard let undoManager = drivingUndoManager else { return }
        undoManager.registerUndo(withTarget: undoTarget) { target in
            MainActor.assumeIsolated {
                target.undoWorkflowStatus(
                    songID: songID,
                    previousStatus: previousStatus,
                    previousPosition: previousPosition,
                    actionName: actionName
                )
            }
        }
        if !undoManager.isUndoing, !undoManager.isRedoing {
            undoManager.setActionName(actionName)
        }
    }

    func undoWorkflowStatus(
        songID: String,
        previousStatus: ProjectWorkflowStatus?,
        previousPosition: Double?,
        actionName: String
    ) {
        guard let songs = library?.songs,
              let song = songs.first(where: { $0.id == songID }) else { return }
        let currentStatus = song.workflowStatus
        let currentPosition = song.boardPosition
        let leavingDone = currentStatus == .done && previousStatus != .done
        let outcome = commitWorkflowStatus(previousStatus, boardPosition: previousPosition, for: song)
        if leavingDone {
            // Revoked even when the save was refused: cancelling pending Done archive work is the fail-safe direction.
            vault?.revokeBoundDoneWork(for: songID)
        }
        // A refused commit restored nothing, so there is nothing to redo.
        guard outcome != .refused else { return }
        if leavingDone, let live = library?.songs.first(where: { $0.id == songID }) {
            library?.setProjectVaultStatusMessage(FileManager.default.fileExists(atPath: live.folderPath.path)
                ? "Undo restored the workflow status."
                : "Undo restored the workflow status. The Active Projects folder was already archived and removed; use Restore & Open to review the verified archive.")
        }
        registerWorkflowStatusUndo(
            songID: songID,
            previousStatus: currentStatus,
            previousPosition: currentPosition,
            actionName: actionName
        )
    }

    // MARK: - Preview / CPR / hidden / collaborators (core merge; invalidation stays in VM)

    func assignCollaborators(to song: Song, collaboratorIDs: [String]) {
        _ = applyMetadataMerge(for: song) { metadata, _ in
            metadata.collaboratorIDs = collaboratorIDs
        }
    }

    // MARK: - Core gate / merge / authoritative persist / replace

    func applyMetadataMerge(
        for song: Song,
        rankingRefresh: ArchiveSongMetadataEditor.RankingRefresh = .none,
        mutate: (inout SongUserMetadata, inout Song) -> Void
    ) -> MetadataCommitOutcome {
        mergeAndCommit(for: song, rankingRefresh: rankingRefresh, mutate: mutate).outcome
    }

    /// The merge and commit behind every metadata edit, with the merged song
    /// (nil when the edit was refused before a merge).
    private func mergeAndCommit(
        for song: Song,
        rankingRefresh: ArchiveSongMetadataEditor.RankingRefresh = .none,
        mutate: (inout SongUserMetadata, inout Song) -> Void
    ) -> (outcome: MetadataCommitOutcome, merged: Song?) {
        if vault?.blocksGenericProjectVaultFileActions(for: song) ?? true { return (.refused, nil) }
        if let blockWarning = catalog.metadataEditBlockWarning(for: song.id) {
            library?.recordPersistenceWarning(blockWarning)
            return (.refused, nil)
        }
        guard let songs = library?.songs else { return (.refused, nil) }
        // `mergedSongAfterEdit` returns nil only when the song is not in the
        // current catalog; the merge itself always yields a song. Nothing can
        // be edited then, so it is a refusal, never "nothing to change".
        guard let merged = ArchiveSongMetadataEditor.mergedSongAfterEdit(
            for: song,
            in: songs,
            collaborators: library?.collaborators ?? [],
            rankingRefresh: rankingRefresh,
            mutate: mutate
        ) else { return (.refused, nil) }
        return (commitSongMetadataUpdate(merged), merged)
    }

    private func commitSongMetadataUpdate(_ updated: Song) -> MetadataCommitOutcome {
        if let blockWarning = catalog.metadataEditBlockWarning(for: updated.id) {
            library?.recordPersistenceWarning(blockWarning)
            syncRepairState()
            return .refused
        }
        let warning = catalog.persistUserMetadata(for: [updated])
        if let warning, catalog.metadataEditBlockWarning(for: updated.id) != nil {
            library?.recordPersistenceWarning(warning)
            syncRepairState()
            return .refused
        }
        library?.replaceEditedSong(updated)
        if let warning {
            library?.recordPersistenceWarning(warning)
        }
        scheduleDebouncedIndexPersist()
        return warning == nil ? .saved : .savedWithWarning
    }

    // MARK: - Delayed index persistence (serialized, live snapshot, generation gate)

    func scheduleDebouncedIndexPersist() {
        scheduleIndexPersist(afterNanoseconds: 500_000_000)
    }

    func scheduleIndexPersist(afterNanoseconds delay: UInt64) {
        guard let roots = library?.roots, !roots.isEmpty else { return }
        guard let generation = library?.rootGeneration else { return }
        let previous = indexPersistTask
        previous?.cancel()
        indexPersistTask = Task { @MainActor [weak self] in
            _ = await previous?.value
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard let self, !Task.isCancelled else { return }
            guard let liveRoots = self.library?.roots, !liveRoots.isEmpty,
                  self.library?.rootGeneration == generation else { return }
            guard let liveSongs = self.library?.scannedSongs else { return }
            let scannedAt = self.library?.lastScanDate ?? Date()
            if let warning = await self.catalog.persistCachedIndexDetached(
                roots: liveRoots,
                songs: liveSongs,
                scannedAt: scannedAt
            ) {
                self.library?.recordPersistenceWarning(warning)
            }
        }
    }

    /// Cancels the pending delayed write but RETAINS the handle as the
    /// predecessor for the next schedule. The detached cache write itself is
    /// not cancellable mid-flight, so a newer root snapshot must still await
    /// the held older write; nil-ing here would let the newer snapshot land
    /// first and then get overwritten by the stale write.
    func cancelPendingIndexPersist() {
        indexPersistTask?.cancel()
    }

    // MARK: - Repair (exact rows, integrity warning, no whole-store per-edit load)

    func syncRepairState() {
        guard library != nil else { return }
        let corrupt = catalog.corruptSongIDs()
        // The usual archive has no corrupt row: nothing is present to intersect, and building two id sets
        // of the whole catalog to find that out is the whole cost.
        if corrupt.isEmpty {
            if !repairSongIDs.isEmpty { repairSongIDs = [] }
            return
        }
        let scanned = Set((library?.scannedSongs ?? []).map(\.id))
        let visible = Set((library?.songs ?? []).map(\.id))
        let present = scanned.union(visible)
        let ids = corrupt.intersection(present)
        if ids != repairSongIDs {
            repairSongIDs = ids
        }
    }

    func clearRepairStateForRootChange() {
        if !repairSongIDs.isEmpty {
            repairSongIDs = []
        }
    }

    func clearForRootChange() {
        cancelPendingIndexPersist()
        clearRepairStateForRootChange()
    }

    func repairSongMetadata(songIDs: [String]) {
        guard !songIDs.isEmpty else { return }
        let result = catalog.repairSongMetadata(songIDs: songIDs)
        let collaboratorsByID = Dictionary(uniqueKeysWithValues: (library?.collaborators ?? []).map { ($0.id, $0) })
        var repairedNames: [String] = []
        for songID in songIDs {
            guard let metadata = result.reloaded[songID] else { continue }
            let current = library?.songs.first(where: { $0.id == songID })
                ?? library?.scannedSongs.first(where: { $0.id == songID })
            guard let current else { continue }
            let merged = ArchiveMetadataMerger.merge(
                scanned: current,
                metadata: metadata,
                collaboratorsByID: collaboratorsByID
            )
            library?.replaceEditedSong(merged)
            repairedNames.append(SongMetadataIntegrityCopy.name(of: merged))
        }
        syncRepairState()
        library?.refreshSongDetailsWarning(catalog.metadataIntegrityWarning())
        var parts: [String] = []
        if !repairedNames.isEmpty {
            parts.append(SongMetadataIntegrityCopy.repaired(names: repairedNames, cleared: result.clearedLists))
        }
        if !result.failedSongIDs.isEmpty {
            let failedNames = result.failedSongIDs.map { id in
                library?.songs.first(where: { $0.id == id }).map(SongMetadataIntegrityCopy.name(of:))
                    ?? SongMetadataIntegrityCopy.folderName(for: id)
            }
            parts.append(SongMetadataIntegrityCopy.repairFailed(names: failedNames))
        }
        library?.setStatusMessage(parts.joined(separator: " "))
        if !repairedNames.isEmpty {
            scheduleIndexPersist(afterNanoseconds: 0)
        }
    }
}

/// Applies user-metadata edits and optional preview/CPR ranking refresh after metadata changes.
enum ArchiveSongMetadataEditor {
    enum RankingRefresh {
        case none
        case previewAuto
        case cprAuto
    }

    static func mergedSongAfterEdit(
        for song: Song,
        in songs: [Song],
        collaborators: [Collaborator],
        rankingRefresh: RankingRefresh = .none,
        mutate: (inout SongUserMetadata, inout Song) -> Void
    ) -> Song? {
        guard var scanned = songs.first(where: { $0.id == song.id }) else { return nil }
        var metadata = SongUserMetadata.from(song: scanned)
        mutate(&metadata, &scanned)

        switch rankingRefresh {
        case .none:
            break
        case .previewAuto:
            let context = PreviewRankingProjectContext.from(projectVersions: scanned.projectVersions)
            let ranker = PreviewConfidenceRanker()
            let ranked = ranker.rank(scanned.previewCandidates, projectContext: context)
            scanned.previewCandidates = ranked
            scanned.mainPreviewCandidateID = ranker.mainPreviewID(from: ranked)
        case .cprAuto:
            let detector = ProjectVersionDetector()
            scanned.latestCPR = detector.latestCPR(from: scanned.projectVersions)
        }

        let map = Dictionary(uniqueKeysWithValues: collaborators.map { ($0.id, $0) })
        return ArchiveMetadataMerger.merge(
            scanned: scanned,
            metadata: metadata,
            collaboratorsByID: map
        )
    }
}
