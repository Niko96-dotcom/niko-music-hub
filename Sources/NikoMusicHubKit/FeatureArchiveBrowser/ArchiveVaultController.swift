import Foundation
import NikoMusicCore

/// The archive's Project Vault owner: the Vault's observation (settings context,
/// health, snapshots, cards, recovery timer), the archive, restore, recovery and
/// Keep Local intents, the bound-authorization captures and confirmations, the
/// Done-archive flow and the identity review. Its state lives in three parts
/// that views observe directly:
///
/// - `observation` (`ArchiveVaultObservation`): context, snapshots, cards, the
///   archived count, "Show archived" and the recovery timer;
/// - `operations` (`ProjectVaultOperationCoordinator`): the one Vault queue,
///   retries, stop and capacity accounting;
/// - `dialogs` (`ArchiveVaultDialogsModel`): what the page presents.
///
/// It holds its library weakly and reaches it for the catalog (songs, the
/// reprojection after a snapshot change, a rescan after a restore) and the
/// footer; the metadata controller (weak too) commits Done and its Undo. With a
/// peer gone, Vault work fails closed: no song is found and nothing is queued.
@MainActor
final class ArchiveVaultController {
    let projectVaultRuntime: (any ProjectVaultOperating)?
    let projectCatalogStore: SQLiteProjectCatalogStore?
    let identityReviewViewModel: ProjectIdentityReviewViewModel
    /// Vault settings context, health, snapshots and their path index, the card
    /// cache, the archived count, the "Show archived" choice and the automatic
    /// recovery timer.
    let observation = ArchiveVaultObservation()
    /// The Vault transfer queue, retries, stop and capacity accounting.
    let operations = ProjectVaultOperationCoordinator()
    /// The Vault dialogs the page presents (archive/Done confirmation, restore,
    /// identity review, stop transfer), the bound-authorization capture before the
    /// archive dialog, restore progress, and whether quit stopped the Vault.
    let dialogs = ArchiveVaultDialogsModel()

    private let settingsStore: SettingsStore
    private let appSettings: AppSettingsObserver
    let diagnostics: Diagnostics
    private let fileActions: any FileActions
    private let jobStatusCenter: ShellJobStatusCenter
    let runtime: MusicHubRuntimeEnvironment
    private weak var library: ArchiveLibraryStore?
    private weak var metadata: ArchiveMetadataController?

    init(
        projectVaultRuntime: (any ProjectVaultOperating)?,
        projectCatalogStore: SQLiteProjectCatalogStore?,
        settingsStore: SettingsStore,
        appSettings: AppSettingsObserver,
        diagnostics: Diagnostics,
        fileActions: any FileActions,
        jobStatusCenter: ShellJobStatusCenter,
        runtime: MusicHubRuntimeEnvironment,
        library: ArchiveLibraryStore?
    ) {
        self.projectVaultRuntime = projectVaultRuntime
        self.projectCatalogStore = projectCatalogStore
        self.identityReviewViewModel = ProjectIdentityReviewViewModel(catalogStore: projectCatalogStore)
        self.settingsStore = settingsStore
        self.appSettings = appSettings
        self.diagnostics = diagnostics
        self.fileActions = fileActions
        self.jobStatusCenter = jobStatusCenter
        self.runtime = runtime
        self.library = library
        wireOperations()
    }

    /// The metadata controller is built with this owner as its Vault peer, so
    /// it arrives after the initializer.
    func attach(metadata: ArchiveMetadataController) {
        self.metadata = metadata
    }

    deinit {
        // Each part cancels its own work when it is released: the Vault queue
        // and retries (`ProjectVaultOperationCoordinator`), the recovery timer
        // (`ArchiveVaultObservation`) and the authorization capture
        // (`ArchiveVaultDialogsModel`).
    }

    /// The library's visible songs; none once the library is gone.
    private var songs: [Song] { library?.songs ?? [] }

    /// Settings for a Vault decision. Unreadable settings, or a library that
    /// is gone, refuse the action.
    private func loadSettingsForWrite() throws -> AppSettings {
        guard let library else { throw ArchiveWriteGuardError.settingsUnreadable }
        return try library.loadSettingsForWrite()
    }

    /// The footer line of a Project Vault action.
    func setProjectVaultStatusMessage(_ message: String?) {
        library?.setProjectVaultStatusMessage(message)
    }

    /// Injects the operation owner's narrow callbacks. All captures are weak;
    /// the coordinator never retains this owner.
    private func wireOperations() {
        operations.onStatus = { [weak self] message in
            self?.setProjectVaultStatusMessage(message)
        }
        operations.currentStatusBase = { [weak self] in
            self?.library?.statusBaseMessage
        }
        operations.currentRootIDs = { [weak self] in
            self?.vaultQueueRootIDs ?? []
        }
        operations.refreshPresentationForDispatch = { [weak self] in
            self?.refreshProjectVaultPresentationContext()
        }
        operations.onActiveChanged = { [weak self] in
            self?.publishVaultTransferJobStatus()
        }
        operations.onLogStart = { [weak self] label in
            self?.diagnostics.scoped(to: .vault).log(.info, "Vault operation started (label=\(label))")
        }
        operations.onLogFinish = { [weak self] label, succeeded, stopped in
            self?.diagnostics.scoped(to: .vault).log(
                succeeded && !stopped ? .info : .error,
                "Vault operation finished (label=\(label), succeeded=\(succeeded), stopped=\(stopped))"
            )
        }
        operations.onQueueDrained = { [weak self] in
            await self?.scheduleProjectVaultRecovery()
        }
    }

    /// Mirrors the running Vault transfer into the shell job status center;
    /// driven by the operation owner's `onActiveChanged` hook.
    func publishVaultTransferJobStatus() {
        if let operation = operations.activeOperation {
            jobStatusCenter.setExtraJob(
                sourceID: ShellJobExtraSourceID.vaultTransfer,
                status: ShellJobStatusCopy.vaultTransferStatus(songName: operation.songName, progress: nil),
                cancel: { [weak self] in
                    Task { @MainActor in
                        self?.requestStopActiveProjectVaultTransfer()
                    }
                },
                quitCancel: { [weak self] in
                    Task { @MainActor in
                        self?.stopProjectVaultWorkForQuit()
                    }
                }
            )
        } else {
            jobStatusCenter.setExtraJob(sourceID: ShellJobExtraSourceID.vaultTransfer, status: nil)
        }
    }

    /// Revokes a Done approval for one song. Cancels the matching capture and
    /// dialog, any pending queued Done operation that never started, the retry
    /// budget, and the inflight Done task where possible. A revoked approval
    /// is never reused by a later retry or relaunch; a new destructive action
    /// always needs a fresh confirmation. Other songs are untouched. Queue,
    /// retry, and stop mutations are owned by
    /// `ProjectVaultOperationCoordinator`; this method only owns the
    /// capture/dialog presentation before delegating. The metadata controller
    /// calls it when a song leaves Done.
    func revokeBoundDoneWork(for songID: String) {
        dialogs.cancelCapture(for: songID)
        dialogs.dismissConfirmation(for: songID)
        operations.revokeDoneWork(songID: songID)
    }

    /// Project Vault is deliberately exposed as a separate browse layer. The generic
    /// archive scanner never walks the Dropbox root. Verified generations are projected
    /// from the catalog when the user asks to see them.
    var canBrowseArchivedProjects: Bool {
        projectVaultRuntime != nil && observation.context != nil
    }

    func recoverProjectVaultAndRefresh() async {
        guard let projectVaultRuntime else { return }
        let hadPendingRestore: Bool
        do {
            hadPendingRestore = try await projectVaultRuntime.snapshots().contains { $0.restore != nil }
        } catch ProjectVaultRuntimeError.unavailable {
            await refreshProjectVaultSnapshots()
            return
        } catch ProjectVaultRuntimeError.journalRecordsUnreadable {
            // Launch recovery reads the journal row by row: it leaves the
            // unreadable rows untouched and holds any work they could own, and
            // still settles the readable ones. Presentation stays as it is.
            recordProjectVaultReadFailure(
                ProjectVaultRuntimeError.journalRecordsUnreadable,
                context: "Project Vault recovery preflight found unreadable journal records"
            )
            await projectVaultRuntime.recoverAtLaunch()
            // A recovered restore can create an Active folder.
            await library?.scanInBackground()
            return
        } catch {
            // Recovery must not treat an unreadable transfer journal as empty.
            // Preserve the current presentation and show the persistence fault.
            recordProjectVaultReadFailure(error, context: "Project Vault recovery preflight failed")
            return
        }
        await projectVaultRuntime.recoverAtLaunch()
        await refreshProjectVaultSnapshots()
        // Recovery can create an Active folder after the initial scan completed.
        // Refresh even without filesystem observation, preserving any newer Vault action's status.
        if hadPendingRestore { await library?.scanInBackground() }
    }

    /// Archived visibility toggle rebuilds the catalog from the retained
    /// snapshot list without another scan or round trip. Showing refreshes
    /// snapshots for liveness; hiding never scans.
    func setShowArchivedProjects(_ isShown: Bool) {
        guard observation.setShowsArchivedProjects(isShown) else {
            if isShown {
                Task { await refreshProjectVaultSnapshots() }
            }
            return
        }
        library?.applyCatalogEdit(.reproject)
        if isShown {
            Task { await refreshProjectVaultSnapshots() }
        }
    }

    func isArchivedProject(_ song: Song) -> Bool {
        projectVaultPresentation(for: song)?.state == .archived
    }

    func projectOpenBlockReason(for song: Song) -> String? {
        guard blocksGenericProjectVaultFileActions(for: song) else { return nil }
        guard let presentation = projectVaultPresentation(for: song) else {
            return "Check this project's storage in Project Vault before opening a version."
        }
        switch presentation.primaryAction {
        case .restoreAndOpen:
            return "Use Restore & Open to choose a version and restore this project."
        case .openInCubase, .retry, .review, .freeUpSpace:
            return presentation.explanation
        }
    }

    /// Thin delegate to the observation owner, which holds the snapshot
    /// index and bound-generation gating. Preserves existing callers in
    /// non-migrated files with no duplicate logic here.
    func blocksGenericProjectVaultFileActions(for song: Song) -> Bool {
        observation.blocksGenericFileActions(for: song)
    }

    /// What a card shows for `blocksGenericProjectVaultFileActions(for:)`,
    /// prepared with the card. The action behind the control asks again.
    func cardBlocksFileActions(for song: Song) -> Bool {
        observation.cardBlocksFileActions(for: song)
    }

    /// The card answers from the last card rebuild; the live checks here also
    /// refuse a lock that newer snapshots brought before the cards were rebuilt,
    /// and a Vault project the folder leads to since then.
    func canMutateWorkflowStatus(for song: Song) -> Bool {
        guard !blocksGenericProjectVaultFileActions(for: song),
              projectVaultPresentation(for: song)?.allowsWorkflowMutation ?? true else { return false }
        return observation.snapshotAllowsWorkflowMutation(for: song)
    }

    /// False while the Vault is off or its folders are not chosen: Done is then
    /// a plain status change and no Vault action is offered.
    func canArchiveInProjectVault(_ song: Song) -> Bool {
        guard projectVaultRuntime != nil,
              observation.context?.rootsConfigured == true,
              !blocksGenericProjectVaultFileActions(for: song),
              projectVaultPresentation(for: song)?.state != .archived else { return false }
        if let restore = projectVaultSnapshot(for: song)?.restore,
           restore.completedAt == nil {
            return false
        }
        if let transfer = projectVaultSnapshot(for: song)?.transfer,
           VaultTransferOwnershipPolicy.ownsProject(transfer.state) {
            return false
        }
        return !operations.busySongIDs.contains(song.id)
    }

    func setProjectKeepLocal(_ keepLocal: Bool, for song: Song) {
        do {
            let project = observation.keepLocalProject(for: song)
            try settingsStore.updateSettings { settings in
                if keepLocal {
                    settings.vault.keepLocalPins.pin(project)
                } else {
                    // Also removes a restore pin written under another spelling
                    // of the same folder (symlinked root, `/private` alias).
                    settings.vault.keepLocalPins.unpin(project)
                }
            }
            refreshProjectVaultPresentationContext()
        } catch {
            diagnostics.log(.error, "Project Vault Keep Local setting failed: \(error)")
            setProjectVaultStatusMessage("Keep Local could not be saved. No project files were changed.")
        }
    }

    /// Snapshot refresh orchestration. Runtime execution and user-visible
    /// status stay here; snapshot/index/count/card storage and derivation
    /// live in `ArchiveVaultObservation`. Fail-closed semantics preserved:
    /// unavailable runtime clears to empty with no warning, while an
    /// unreadable journal preserves the current presentation and records the
    /// persistence fault.
    @discardableResult
    func refreshProjectVaultSnapshots() async -> Bool {
        guard let projectVaultRuntime else { return false }
        do {
            let snapshots = try await projectVaultRuntime.snapshots()
            library?.resolveFooterWarning(.projectVaultRead)
            if !snapshots.contains(where: { $0.transfer?.isWaitingForProviderUpload == true }) {
                library?.withdrawFooterMessage(ProjectVaultActivityExplanation.transfer(.awaitingProviderDurability))
            }
            observation.stageSnapshots(snapshots)
            library?.applyCatalogEdit(.reproject)
            // Refresh cards even when catalog values stayed unchanged. A
            // changed catalog also prebuilds cards in `applyCatalogEdit`, before
            // publishing the new songs.
            observation.rebuildCards(for: songs, notifyWhenChanged: false)
            // Single coalesced publish for the whole refresh (snapshots,
            // catalog, cards); silent builds above never publish.
            // `enqueueDone` may enqueue and publish separately through the
            // operation owner, preserving existing timing.
            observation.objectWillChange.send()
            enqueueDoneVaultProjectsIfNeeded()
            await scheduleProjectVaultRecovery()
            return true
        } catch ProjectVaultRuntimeError.unavailable {
            observation.cancelRecovery()
            observation.stageSnapshots([])
            library?.applyCatalogEdit(.reproject)
            observation.rebuildCards(for: songs, notifyWhenChanged: false)
            observation.objectWillChange.send()
            return false
        } catch {
            observation.cancelRecovery()
            recordProjectVaultReadFailure(error, context: "Project Vault state refresh failed")
            return false
        }
    }

    /// Plain footer copy for an unreadable Vault state; the technical detail
    /// goes to diagnostics only. While settings themselves are unreadable the
    /// Vault read fails for that reason, and the settings-repair notice
    /// already explains it, so nothing is added here.
    func recordProjectVaultReadFailure(_ error: any Error, context: String) {
        diagnostics.log(.error, "\(context): \(error)")
        // Probe: only a failed load tells unreadable settings apart from defaults.
        if (try? settingsStore.loadSettings()) == nil { return }
        library?.recordPersistenceWarning(
            .projectVaultUnreadable(recordsOnly: error as? ProjectVaultRuntimeError == .journalRecordsUnreadable)
        )
    }

    /// Recovery scheduling orchestration. Fetches the due date from the
    /// runtime (execution stays here) and delegates timer lifecycle,
    /// deduplication, and 30-second backoff to the observation owner with
    /// narrow weak callbacks. The observation owner never retains this controller.
    func scheduleProjectVaultRecovery() async {
        guard let projectVaultRuntime, !dialogs.stoppedForQuit else {
            observation.cancelRecovery()
            return
        }
        guard operations.busySongIDs.isEmpty else { return }
        let due = try? await projectVaultRuntime.nextAutomaticRecoveryDate()
        observation.scheduleRecovery(
            isBusy: { [weak self] in self?.operations.busySongIDs.isEmpty == false },
            dueDate: due,
            recover: { [projectVaultRuntime] in
                await projectVaultRuntime.recoverAtLaunch()
            },
            didRecover: { [weak self] in
                await self?.refreshProjectVaultSnapshots()
            }
        )
    }

    private func enqueueDoneVaultProjectsIfNeeded() {
        // A refused copy refreshes the snapshots, and that refresh queued the
        // next Done song without a copy: with Emergency Stop on and two such
        // songs the queue never emptied and kept the Mac busy. While the
        // settings refuse a copy, queue nothing; the first refresh after the
        // refusal ends backs them up.
        guard observation.context?.allowsDoneCopy == true else { return }
        for song in songs where song.workflowStatus == .done {
            // P2: an unresolved identity sheet promises "Nothing is archived
            // until you choose." Never auto-archive the exact song that owns
            // the presented review. Stable song binding only (songID); never
            // titles. Unrelated Done songs keep their automatic copy, and
            // explicit resolution clears the presentation so the next refresh
            // resumes normally via the fresh-confirmation path.
            if isBlockedByUnresolvedIdentityReview(song) { continue }
            // Intentional Keep Local pins never auto-archive: skip silently so
            // relaunch, queue-drain, and other-copy refreshes enqueue nothing,
            // record no failure, and leave the footer alone. Explicit manual
            // archiving still runs runtime admission and reports its actionable
            // Keep Local error; only the automatic path is quieted here.
            // Gating lives in the observation owner (pin OR over all key
            // forms, runtime pin, presentation pin, and catalog Active-location
            // matches); this loop stays as composition.
            if observation.isIntentionalKeepLocalSkip(for: song) { continue }
            let transfer = projectVaultSnapshot(for: song)?.transfer
            if transfer != nil {
                // A persisted transfer releases any capacity postponement
                // recorded for this song; recovery/manual review owns next steps.
                operations.releaseCapacityPostponement(for: song.id)
            }
            // A persisted transfer—terminal, in progress, or failed—is owned by
            // recovery/manual review. Never create another automatic generation
            // merely because the project remains marked Done. The nil
            // authorization here is always copy-only; removal needs a fresh
            // explicit confirmation and a revoked approval is never reused.
            // A Done song already postponed for non-retryable destination
            // capacity stays quiet until a manual attempt, success, or undo
            // clears it: otherwise every snapshots refresh (launch recovery,
            // settings changes, the recovery timer) would immediately
            // re-attempt a destination known to be full.
            if transfer == nil,
               !operations.busySongIDs.contains(song.id),
               operations.retryTasks[song.id] == nil,
               !operations.capacityPostponedSongIDs.contains(song.id) {
                archiveInProjectVault(song, trigger: .workflowDone)
            }
        }
    }

    private func isBlockedByUnresolvedIdentityReview(_ song: Song) -> Bool {
        guard let presented = dialogs.identityReviewPresentation,
              let bound = presented.song else { return false }
        return bound.id == song.id
    }

    // MARK: - Card presentation (owned by ArchiveVaultObservation)

    /// O(1) card lookup. Owned by `ArchiveVaultObservation`; no settings reads.
    func projectVaultPresentation(for song: Song) -> ProjectVaultCardPresentation? {
        observation.presentation(for: song)
    }

    /// Loads the narrow settings context at an explicit settings boundary, then
    /// rebuilds the card map. The render path itself never calls `SettingsStore`.
    /// Derivation lives in `ArchiveVaultObservation`; this is the explicit
    /// boundary that loads settings once and forwards the snapshot.
    func refreshProjectVaultPresentationContext(notifyWhenChanged: Bool = true) {
        // nil keeps the last health and hides cards; appSettings would lag this model's own saves.
        let settings = try? settingsStore.loadSettings()
        observation.refreshContext(settings: settings, songs: songs, notifyWhenChanged: notifyWhenChanged)
    }

    /// Rebuilds immutable card data at a catalog or snapshot boundary. This is
    /// intentionally internal: `songs` is owned in the primary view-model file
    /// and calls this before it publishes a replacement catalog. Delegates to
    /// the observation owner, which never reads settings here.
    @discardableResult
    func rebuildProjectVaultPresentationCache(
        for songs: [Song]? = nil,
        notifyWhenChanged: Bool = true
    ) -> Bool {
        observation.rebuildCards(for: songs ?? self.songs, notifyWhenChanged: notifyWhenChanged)
    }

    // MARK: - Snapshot lookups (owned by ArchiveVaultObservation)

    /// O(1) snapshot lookup. Owned by `ArchiveVaultObservation`.
    func projectVaultSnapshot(for song: Song) -> ProjectVaultRuntimeSnapshot? {
        observation.snapshot(for: song)
    }

    /// Caches one live snapshot through the observation owner. Index-only;
    /// callers rebuild cards explicitly to stay coalesced.
    func cacheProjectVaultSnapshot(_ snapshot: ProjectVaultRuntimeSnapshot) {
        observation.cache(snapshot)
    }

    /// Canonical path for Vault lookups. Owned by the observation; thin
    /// delegate here preserves existing callers (`+ProjectVaultActions`,
    /// `+ProjectVaultIdentityReview`).
    static func vaultCanonicalPath(_ url: URL) -> String {
        ArchiveVaultObservation.vaultCanonicalPath(url)
    }

    // MARK: - Catalog projection

    /// Projects a baseline with the current "Show archived" toggle, collaborators
    /// and the catalog metadata store; `library?.applyCatalogEdit(_:)` calls it for every
    /// edit. The archive-only projection itself is owned by
    /// `ArchiveVaultObservation`: it can read persisted metadata and inspect
    /// archive paths, but never starts a scan or reloads settings. A metadata-load
    /// failure is reported through `recordPersistenceWarning`.
    func projectVaultCatalog(from baselineSongs: [Song]) -> (scannedSongs: [Song], visibleSongs: [Song]) {
        observation.projectCatalog(
            from: baselineSongs,
            collaborators: library?.collaborators ?? [],
            metadataStore: library?.catalog.songMetadataStore,
            onMetadataWarning: { [weak self] message in self?.library?.recordPersistenceWarning(message) }
        )
    }

    var vaultQueueRootIDs: [UUID?] {
        [observation.context?.activeRoot?.id, observation.context?.archiveRoot?.id]
    }

    var projectVaultActivityMessages: [String: String] {
        let songIDs = Set(operations.pendingOperations.map(\.songID) + [operations.activeOperation?.songID].compactMap(\.self))
        return songIDs.reduce(into: [:]) { $0[$1] = projectVaultActivityMessage(for: $1) }
    }

    /// One card's activity line. A list row asks for its own, so only the row of
    /// the running operation looks up the archive phase.
    func projectVaultActivityMessage(for songID: String) -> String? {
        if let operation = operations.activeOperation, operation.songID == songID {
            return dialogs.projectVaultRestoreProgress?.title
                ?? projectVaultLiveArchivePhaseMessage(for: songID)
                ?? operation.startMessage
        }
        return operations.pendingOperations.lastIndex { $0.songID == songID }.map { "Queued · \($0 + 1) ahead" }
    }

    func projectVaultQueueMessage(for song: Song) -> String? {
        if let position = operations.pendingOperations.firstIndex(where: { $0.songID == song.id }) {
            return "Queued: \(operations.pendingOperations[position].label) — \(position + 1) ahead."
        }
        if let operation = operations.activeOperation, operation.songID == song.id {
            return dialogs.projectVaultRestoreProgress?.title
                ?? projectVaultLiveArchivePhaseMessage(for: song.id)
                ?? operation.startMessage
        }
        let message = operations.operationMessages[song.id]
        if message == ProjectVaultActivityExplanation.transfer(.awaitingProviderDurability),
           projectVaultSnapshot(for: song)?.transfer?.isWaitingForProviderUpload != true {
            return nil // The current presentation owns the result of background recovery.
        }
        return message
    }

    /// Live archive phase for the active queue entry, derived from the
    /// already-persisted transfer snapshot. Returns the current
    /// `transferStatusLabel` once the engine has persisted phase evidence, so
    /// the card/detail message names the actual phase
    /// (Queued/Copying/Verifying/Waiting for upload) instead of the static
    /// start message. Nil without evidence: callers keep the start message,
    /// restore operations keep their progress title, and post-operation
    /// failure text is never rewritten here.
    private func projectVaultLiveArchivePhaseMessage(for songID: String) -> String? {
        guard let operation = operations.activeOperation,
              operation.songID == songID,
              !operation.tracksRestoreProgress,
              let song = songs.first(where: { $0.id == songID }),
              let state = projectVaultSnapshot(for: song)?.transfer?.state else { return nil }
        return ProjectVaultCardPresentation.transferStatusLabel(state)
    }

    func cancelQueuedProjectVaultOperation(for song: Song) {
        dialogs.cancelCapture(for: song.id)
        dialogs.dismissConfirmation(for: song.id)
        // Single cancellation owner: `cancelQueued` already cancels this
        // song's Done retry budget and capacity postponement.
        operations.cancelQueued(songID: song.id, songTitle: song.effectiveDisplayTitle)
    }

    public func requestStopActiveProjectVaultTransfer() {
        guard operations.activeOperation != nil else { return }
        dialogs.askToStopTransfer()
    }

    public func keepActiveProjectVaultTransfer() {
        dialogs.closeStopTransferQuestion()
    }

    public func confirmStopActiveProjectVaultTransfer() {
        dialogs.closeStopTransferQuestion()
        operations.confirmStopActiveTransfer()
    }

    /// Confirmed quit (ADR-019): the quit alert already asked, so cancel every
    /// waiting request and stop the running transfer without the stop sheet.
    func stopProjectVaultWorkForQuit() {
        dialogs.markStoppedForQuit()
        observation.cancelRecovery()
        cancelPendingProjectVaultOperations()
        dialogs.closeStopTransferQuestion()
        operations.confirmStopActiveTransfer()
    }

    func cancelPendingProjectVaultOperations() {
        dialogs.cancelCapture()
        operations.cancelAllPending()
        dialogs.dismissConfirmation()
    }

    /// P2 batch-stop truth lives in the single operation owner
    /// (`ProjectVaultOperationCoordinator`); stable songID binding, never titles.

    func enqueueProjectVaultOperation(
        for song: Song,
        label: String,
        startMessage: String,
        tracksRestoreProgress: Bool = false,
        trigger: ProjectVaultArchiveTrigger? = nil,
        perform: @escaping @MainActor (ArchiveVaultController) async -> Bool
    ) {
        // After quit stopped the Vault, a refresh from the stopped operation
        // must not queue new work (a Done auto-archive) that the exit cuts off.
        guard !dialogs.stoppedForQuit else { return }
        // Refresh the narrow settings context so the captured rootIDs match
        // live settings. A stale capture (e.g. from init before songs were
        // assigned) would otherwise abort the poll/dispatch below even though
        // the live roots are correct. This only rebuilds the card map; it
        // never enqueues.
        refreshProjectVaultPresentationContext(notifyWhenChanged: false)
        let key = projectVaultSnapshot(for: song)?.record.id.description
            ?? song.folderPath.standardizedFileURL.resolvingSymlinksInPath().path
        let capturedRootIDs = vaultQueueRootIDs
        let songID = song.id
        let songName = song.effectiveDisplayTitle
        let projectKey = key
        let body = perform
        // Weak capture: the coordinator never retains this controller. The
        // polling tasks below preserve the exact live-phase/restore-progress
        // behavior while the coordinator owns serial dispatch, stop
        // accounting, and footers.
        operations.enqueue(
            songID: songID,
            projectKey: projectKey,
            songName: songName,
            label: label,
            startMessage: startMessage,
            rootIDs: capturedRootIDs,
            trigger: trigger,
            tracksRestoreProgress: tracksRestoreProgress
        ) { [weak self] in
            guard let self else { return false }
            let progressTask = Task { @MainActor [weak self] in
                guard tracksRestoreProgress, let projectID = UUID(uuidString: projectKey) else { return }
                while !Task.isCancelled {
                    let progress = await self?.projectVaultRuntime?.restoreProgress(for: ProjectID(rawValue: projectID))
                    guard !Task.isCancelled,
                          self?.operations.activeOperation?.projectKey == projectKey else { return }
                    self?.dialogs.updateRestoreProgress(progress)
                    self?.refreshVaultTransferJobStatus(songName: songName, progress: progress)
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                }
            }
            // Live archive phases: the engine persists each phase while
            // `perform` blocks, so refresh the already-persisted snapshots on
            // a bounded 750 ms cadence for non-restore operations. Restore
            // keeps its own progress poll above. This task only re-reads
            // snapshots/cache and rebuilds the presentation map when values
            // actually changed, so queued positions, failure text, and page
            // geometry stay stable. A lookup failure is never a transfer
            // failure: the tick is skipped and the last known phases are kept.
            // The task is bound to this operation's identity and roots and is
            // cancelled at the operation boundary below.
            let archivePhaseTask = Task { @MainActor [weak self] in
                guard !tracksRestoreProgress else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                    guard !Task.isCancelled, let self else { return }
                    // Refresh the narrow settings context so root comparisons
                    // use live settings, not a stale capture. Context refresh
                    // only reloads prepared settings; it never enqueues another
                    // automatic generation.
                    self.refreshProjectVaultPresentationContext(notifyWhenChanged: false)
                    guard self.operations.activeOperation?.songID == songID,
                          self.operations.activeOperation?.projectKey == projectKey,
                          capturedRootIDs == self.vaultQueueRootIDs else { return }
                    guard let runtime = self.projectVaultRuntime else { continue }
                    do {
                        let snapshots = try await runtime.snapshots()
                        guard !Task.isCancelled,
                              self.operations.activeOperation?.songID == songID,
                              self.operations.activeOperation?.projectKey == projectKey,
                              capturedRootIDs == self.vaultQueueRootIDs else { return }
                        self.observation.applyPolledSnapshots(snapshots, songs: self.songs)
                    } catch {
                        continue
                    }
                }
            }
            defer { progressTask.cancel(); archivePhaseTask.cancel(); self.dialogs.clearRestoreProgress() }
            return await body(self)
        }
    }

    /// NMH-054: mirror the honest restore fraction into the NMH-011 shell jobs
    /// row so progress stays visible after the restore sheet dismisses.
    /// Called from the 500 ms restore-progress poll; the operation-start publish
    /// in `publishShellJobStatus()` still owns the indeterminate initial row.
    private func refreshVaultTransferJobStatus(songName: String, progress: ProjectVaultRestoreProgress?) {
        guard operations.activeOperation != nil else { return }
        jobStatusCenter.setExtraJob(
            sourceID: ShellJobExtraSourceID.vaultTransfer,
            status: ShellJobStatusCopy.vaultTransferStatus(songName: songName, progress: progress),
            cancel: { [weak self] in
                Task { @MainActor in
                    self?.requestStopActiveProjectVaultTransfer()
                }
            },
            quitCancel: { [weak self] in
                Task { @MainActor in
                    self?.stopProjectVaultWorkForQuit()
                }
            }
        )
    }

    /// Background recovery or another app instance can own the runtime lease.
    /// Wait only for admission; never retry an operation that already started.
    func waitForProjectVaultSlot<Value: Sendable>(
        _ operation: () async throws -> Value
    ) async throws -> Value {
        let rootIDs = operations.activeOperation?.rootIDs
        while true {
            try Task.checkCancellation()
            refreshProjectVaultPresentationContext()
            guard rootIDs == vaultQueueRootIDs else { throw CancellationError() }
            do {
                return try await operation()
            } catch ProjectVaultRuntimeError.mutationInProgress {
                setProjectVaultStatusMessage("Waiting for the current Project Vault operation to finish…")
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    func performProjectVaultPrimaryAction(for song: Song) {
        guard let presentation = projectVaultPresentation(for: song) else {
            try? library?.fileAccess.openLatestCPR(for: song)
            return
        }
        switch presentation.primaryAction {
        case .openInCubase:
            try? library?.fileAccess.openLatestCPR(for: song)
        case .restoreAndOpen:
            restoreAndOpenFromProjectVault(song)
        case .retry:
            retryProjectVaultTransfer(song)
        case .freeUpSpace:
            // "Ready to free space" is never pre-authorized: route through the
            // existing bound manual archive capture for an explicit fresh
            // confirmation that rechecks every live gate.
            requestArchiveNow(for: song)
        case .review:
            if presentation.retryRestoreID != nil, presentation.reviewAction == nil {
                retryReviewedProjectVaultRestore(for: song)
            } else if case .makeAvailableOfflineInFinder(let generationURL) = presentation.reviewAction {
                setProjectVaultStatusMessage(
                    "Make this Vault copy available offline in Finder, then choose Retry Restore."
                )
                revealProjectVaultGenerationInFinder(generationURL, for: song)
            } else {
                setProjectVaultStatusMessage(presentation.explanation)
            }
        }
    }

    private func retryProjectVaultTransfer(_ song: Song) {
        guard let runtime = projectVaultRuntime, let snapshot = projectVaultSnapshot(for: song) else {
            setProjectVaultStatusMessage("Retry is unavailable because no recoverable Project Vault transfer was found.")
            return
        }
        guard !operations.busySongIDs.contains(song.id) else { return }
        enqueueProjectVaultOperation(for: song, label: "Retry backup", startMessage: "Retrying the preserved Project Vault transfer…") { model in
            do {
                let updated = try await model.waitForProjectVaultSlot {
                    try await runtime.retry(snapshot: model.projectVaultSnapshot(for: song) ?? snapshot)
                }
                model.cacheProjectVaultSnapshot(updated)
                model.rebuildProjectVaultPresentationCache()
                if await model.refreshProjectVaultSnapshots() {
                    model.setProjectVaultStatusMessage(updated.transfer?.isWaitingForProviderUpload == true
                        ? ProjectVaultActivityExplanation.transfer(.awaitingProviderDurability)
                        : "Backup copy verified. Choose Archive Now to remove the Active copy after its safety checks.")
                } else {
                    model.setProjectVaultStatusMessage("Project Vault retry completed, but the current Vault state could not be refreshed. Review before taking another action.")
                }
                return true
            } catch is CancellationError {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch is VaultTransferInterruption {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage("Project Vault retry stopped safely: \(error.localizedDescription). Existing copies were kept.")
                model.diagnostics.log(.error, "Project Vault manual retry failed: \(error)")
                return false
            }
        }
    }

    private func revealProjectVaultGenerationInFinder(_ generationURL: URL, for song: Song) {
        do {
            let settings = try settingsStore.loadSettings()
            guard let restore = projectVaultSnapshot(for: song)?.restore,
                  let transferID = restore.archiveTransferID else {
                throw MusicItemOpenerError.pathOutsideAllowedRoots(
                    generationURL.standardizedFileURL
                )
            }
            guard let resolver = ProjectVaultGenerationReviewResolver(settings: settings),
                  let resolved = resolver.resolveGeneration(
                    generationURL,
                    projectID: restore.projectID,
                    transferID: transferID
                  ) else {
                throw MusicItemOpenerError.pathOutsideAllowedRoots(
                    generationURL.standardizedFileURL
                )
            }
            fileActions.revealInFinder(resolved)
        } catch let error as MusicItemOpenerError {
            setProjectVaultStatusMessage(ArchiveFileAccessModel.statusMessage(for: error))
            diagnostics.log(.warning, "Project Vault generation reveal refused: \(error)")
        } catch {
            setProjectVaultStatusMessage(
                "The Vault copy can’t be shown in Finder: \(error.localizedDescription)"
            )
            diagnostics.log(.warning, "Project Vault generation reveal failed: \(error)")
        }
    }

    // MARK: - Restore

    func confirmProjectVaultRestore(selectedPath: String? = nil, destinationRelativePath: String? = nil) {
        guard let request = dialogs.projectVaultRestoreRequest else { return }
        let destination = destinationRelativePath ?? request.options.destinationRelativePath
        guard request.options.destinationIssue(for: destination) == nil,
              selectedPath == nil || request.options.versions.contains(where: { $0.relativePath == selectedPath }) else { return }
        dialogs.closeRestore()
        enqueueProjectVaultRestore(request.song, selectedPath: selectedPath, destinationRelativePath: destination)
    }

    func retryReviewedProjectVaultRestore(for song: Song) {
        guard let runtime = projectVaultRuntime,
              let restoreID = projectVaultPresentation(for: song)?.retryRestoreID else {
            setProjectVaultStatusMessage(
                "Restore retry is unavailable because no preserved Project Vault restore was found."
            )
            return
        }
        guard !operations.busySongIDs.contains(song.id) else { return }
        enqueueProjectVaultOperation(for: song, label: "Retry restore", startMessage: "Retrying this preserved Project Vault restore…", tracksRestoreProgress: true) { model in
            do {
                let completed = try await model.waitForProjectVaultSlot {
                    try await runtime.retryRestore(id: restoreID)
                }
                guard completed.id == restoreID,
                      completed.completedAt != nil,
                      completed.failureReason == nil else {
                    throw ProjectVaultRuntimeError.unavailable
                }
                model.clearRestoreDestinationMessage(completed)
                if await model.refreshProjectVaultSnapshots() {
                    await model.library?.scan()
                    model.setProjectVaultStatusMessage(
                        "Project Vault restore retry completed and verified."
                    )
                } else {
                    model.setProjectVaultStatusMessage(
                        "Project Vault restore retry completed, but the current Vault state could not be refreshed. Review before taking another action."
                    )
                }
                return true
            } catch is CancellationError {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch is VaultTransferInterruption {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(
                    "Project Vault restore retry stopped safely: \(error.localizedDescription). Existing copies were kept."
                )
                model.diagnostics.log(.error, "Project Vault restore retry failed: \(error)")
                return false
            }
        }
    }

    /// Explicit "Resume work" affordance for a restored Active copy. Moves the
    /// workflow status to Prod (the in-progress production stage; the status
    /// enum has no literal inProgress case) through the existing metadata API,
    /// with undo. The default Restore & Open path never changes workflow
    /// status — only this explicit action does. Offered only for locally
    /// actionable restored copies currently marked Done.
    func canResumeRestoredWork(for song: Song) -> Bool {
        guard let presentation = projectVaultPresentation(for: song) else { return false }
        guard presentation.state == .active || presentation.state == .keepLocal else { return false }
        guard canMutateWorkflowStatus(for: song) else { return false }
        return song.workflowStatus == .done
    }

    func resumeRestoredWork(for song: Song) {
        guard canResumeRestoredWork(for: song) else { return }
        metadata?.updateWorkflowStatus(for: song, status: .prod)
    }

    func restoreAndOpenFromProjectVault(_ song: Song) {
        guard let runtime = projectVaultRuntime, let snapshot = projectVaultSnapshot(for: song),
              !operations.busySongIDs.contains(song.id), dialogs.beginRestoreOptionsLoad() else { return }
        Task { [weak self] in
            defer { self?.dialogs.endRestoreOptionsLoad() }
            do {
                let options = try await runtime.restoreOptions(snapshot: snapshot)
                guard let self else { return }
                if let options {
                    self.dialogs.presentRestore(ProjectVaultRestoreRequest(song: song, options: options))
                } else {
                    self.enqueueProjectVaultRestore(song)
                }
            } catch {
                self?.diagnostics.scoped(to: .vault).log(.error, "Restore options load failed: \(error.localizedDescription)")
                self?.setProjectVaultStatusMessage("Restore options could not be loaded: \(error.localizedDescription)")
            }
        }
    }

    private func enqueueProjectVaultRestore(_ song: Song, selectedPath: String? = nil, destinationRelativePath: String? = nil) {
        guard let runtime = projectVaultRuntime, let snapshot = projectVaultSnapshot(for: song) else {
            setProjectVaultStatusMessage("There’s no verified Vault copy to restore yet.")
            return
        }
        guard !operations.busySongIDs.contains(song.id) else { return }
        // Default restore preserves workflow metadata: it never commits a
        // workflow-status change. Returning to active work is an explicit
        // "Resume work" action (`resumeRestoredWork`). Keep Local pinning for
        // the restored copy happens in the runtime, not here.
        enqueueProjectVaultOperation(
            for: song,
            label: "Restore",
            startMessage: "Restoring the verified project into Active Projects…",
            tracksRestoreProgress: true
        ) { model in
            do {
                let restored = try await model.waitForProjectVaultSlot {
                    try await runtime.restoreAndOpen(snapshot: model.projectVaultSnapshot(for: song) ?? snapshot, selectedProjectRelativePath: selectedPath, destinationRelativePath: destinationRelativePath)
                }
                model.clearRestoreDestinationMessage(restored)
                await model.refreshProjectVaultSnapshots()
                await model.library?.scan()
                model.setProjectVaultStatusMessage(Self.restoreCompletedMessage(dryRunOpen: model.runtime.dryRunOpen))
                return true
            } catch is CancellationError {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch is VaultTransferInterruption {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage("Restore stopped safely: \(error.localizedDescription). The archive copy was kept.")
                model.diagnostics.log(.error, "Project Vault restore failed: \(error)")
                return false
            }
        }
    }

    /// Status after a verified restore. Dry-run opening (test mode,
    /// `NIKO_MUSIC_HUB_DRY_RUN_OPEN=1`) hands the project to no DAW, so the
    /// message must not claim it did.
    static func restoreCompletedMessage(dryRunOpen: Bool) -> String {
        dryRunOpen
            ? "Restored and verified in Active Projects. Dry run: not sent to a DAW."
            : "Restored and verified in Active Projects. Sent to its DAW to open; check any project or plug-in prompts there."
    }

    private func clearRestoreDestinationMessage(_ restore: VaultRestoreRecord) {
        let destination = Self.vaultCanonicalPath(restore.destinationURL)
        for key in Array(operations.operationMessages.keys)
            where Self.vaultCanonicalPath(URL(fileURLWithPath: key)) == destination {
            operations.removeOperationMessage(forKey: key)
        }
    }

    // MARK: - Recovering an interrupted archive

    func canRecoverInterruptedProject(_ song: Song) -> Bool {
        guard let transfer = projectVaultSnapshot(for: song)?.transfer,
              transfer.state == .recoveryRequired, let origin = transfer.error?.origin else { return false }
        return [.removingActiveCopy, .evictingProviderCache].contains(origin)
    }

    func recoverInterruptedProject(_ song: Song) {
        guard canRecoverInterruptedProject(song), let runtime = projectVaultRuntime,
              let snapshot = projectVaultSnapshot(for: song) else { return }
        enqueueProjectVaultOperation(for: song, label: "Recover", startMessage: "Verifying the archive and preserving existing Active files…") { model in
            do {
                _ = try await model.waitForProjectVaultSlot {
                    try await runtime.recoverInterruptedArchive(snapshot: snapshot)
                }
                await model.refreshProjectVaultSnapshots()
                await model.library?.scan()
                model.setProjectVaultStatusMessage("Recovered and verified in Active Projects. Any previous Active folder was preserved; use Reveal Preserved Files in song details.")
                return true
            } catch {
                await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage("Recovery stopped safely: \(error.localizedDescription) Existing copies were kept.")
                return false
            }
        }
    }

    func preservedProjectVaultCopy(for song: Song) -> URL? {
        guard let transfer = projectVaultSnapshot(for: song)?.transfer,
              let active = observation.context?.activeRoot,
              let root = try? active.resolvedURL(using: FoundationSecurityScopedBookmarks()) else { return nil }
        let recoveryRoot = VaultFolders.recovery(in: root, transferID: transfer.id)
        let safety = PathSafety()
        guard safety.isResolvedContainedWithoutNestedSymlinks(recoveryRoot, in: root) else { return nil }
        return transfer.preservedActiveCopies?.reversed().first {
            safety.isResolvedContainedWithoutNestedSymlinks($0, in: recoveryRoot)
                && $0 != recoveryRoot && FileManager.default.fileExists(atPath: $0.path)
        }
    }

    func revealPreservedProjectVaultCopy(for song: Song) {
        guard let url = preservedProjectVaultCopy(for: song) else { return }
        fileActions.revealInFinder(url)
    }

    /// Persisted reviews carry no authorization. They resolve stable catalog
    /// identity/locations only and never invent a confirmation or queued archive.
    /// `trigger` stays nil here; only a current initiating song (see
    /// `beginIdentityReview`) may earn a fresh confirmation after stable re-resolution.
    func presentPendingIdentityReviewsIfNeeded() {
        guard dialogs.identityReviewPresentation == nil else { return }
        identityReviewViewModel.reloadFromStore()
        guard let review = identityReviewViewModel.pendingReviews.first else { return }
        dialogs.presentIdentityReview(ProjectIdentityReviewPresentation(
            review: review,
            title: titleForIdentityReview(review),
            song: stableSongForIdentityReview(review),
            trigger: nil
        ))
    }

    func beginIdentityReview(
        for song: Song,
        title: String,
        reason: String,
        trigger: ProjectVaultArchiveTrigger
    ) async {
        let review: ProjectIdentityReview
        if let pending = await projectVaultRuntime?.consumePendingIdentityReview() {
            review = pending
        } else {
            review = ProjectIdentityReview(
                existingProjectID: ProjectID(),
                candidateProjectID: ProjectID(),
                reason: reason
            )
        }
        identityReviewViewModel.adopt(review)
        dialogs.presentIdentityReview(ProjectIdentityReviewPresentation(
            review: review,
            title: title,
            song: song,
            trigger: trigger
        ))
    }

    /// Safety invariant: identity resolution itself NEVER initiates archival.
    /// A persisted review (trigger == nil) only resolves identity. A current
    /// initiating song that still resolves by stable location/id evidence earns
    /// a fresh explicit confirmation. Persistence failure keeps the sheet visible
    /// and retryable; anything else that fails to resolve queues/confirms nothing.
    func resolvePresentedIdentityReview(as resolution: ProjectIdentityReviewResolution) {
        guard let presentation = dialogs.identityReviewPresentation else { return }
        guard identityReviewViewModel.resolve(presentation.review.id, as: resolution) else { return }
        dialogs.closeIdentityReview()
        let stableInitiating: Song?
        do {
            stableInitiating = try stableInitiatingSong(of: presentation)
        } catch {
            setProjectVaultStatusMessage(Self.identityChoiceSavedSettingsUnreadableMessage)
            return
        }
        guard let trigger = presentation.trigger, let current = stableInitiating else {
            setProjectVaultStatusMessage("Identity choice saved, but the project changed or is unavailable. Refresh and retry when the project is available. Nothing was archived.")
            return
        }
        switch trigger {
        case .workflowDone:
            requestWorkflowDoneReconfirmation(for: current)
        case .manual:
            requestArchiveNow(for: current)
        case .backupCopy:
            setProjectVaultStatusMessage("Identity resolved. Use Create Backup Copy to verify a Vault copy; the Active project stays in place.")
        @unknown default:
            return
        }
    }

    static let identityChoiceSavedSettingsUnreadableMessage =
        "Identity choice saved, but settings couldn't be read, so nothing was archived. Repair them in Settings, then try again."

    /// The initiating song of a current (triggered) review when it still
    /// resolves by stable location; nil for a persisted review or a failed
    /// resolution. Throws when settings cannot be read.
    private func stableInitiatingSong(of presentation: ProjectIdentityReviewPresentation) throws -> Song? {
        guard presentation.trigger != nil,
              let initiating = presentation.song,
              let current = songs.first(where: { $0.id == initiating.id }),
              try initiatingSongResolvesStably(current, for: presentation.review)
        else { return nil }
        return current
    }

    func cancelPresentedIdentityReview() {
        dialogs.closeIdentityReview()
    }

    /// Stable title by catalog ProjectID only. Never falls back to a
    /// title-matched song: an unknown ID renders as "this project".
    private func titleForIdentityReview(_ review: ProjectIdentityReview) -> String {
        guard let store = projectCatalogStore,
              let entry = (try? store.loadEntries())?.first(where: {
                  $0.record.id == review.existingProjectID
              })
        else { return "this project" }
        return entry.record.canonicalTitle
    }

    /// Stable song by catalog (rootID, relativePath) location matching the
    /// review's ProjectIDs. Never matches by title or folder-name alone, so an
    /// unrelated same-title project is never bound. Returns the single matching
    /// song, or nil when there is no match or the match is ambiguous (failed
    /// resolution). Callers must not archive on nil.
    private func stableSongForIdentityReview(_ review: ProjectIdentityReview) -> Song? {
        // Display binding for a persisted review, which never archives.
        let matches = stableSongs(matching: review, musicRoots: appSettings.settings.musicRoots)
        guard matches.count == 1 else { return nil }
        return matches.first
    }

    /// The initiating song still earns fresh confirmation only when its current
    /// catalog path resolves to one of the review's stable ProjectIDs via
    /// location. Anything else (missing song, moved folder, unknown IDs, no
    /// locations) is a failed resolution and must not trigger a new archive.
    private func initiatingSongResolvesStably(_ song: Song, for review: ProjectIdentityReview) throws -> Bool {
        guard FileManager.default.fileExists(atPath: song.folderPath.path) else { return false }
        let roots = try loadSettingsForWrite().musicRoots
        return stableSongs(matching: review, musicRoots: roots).contains(where: { $0.id == song.id })
    }

    private func stableSongs(matching review: ProjectIdentityReview, musicRoots roots: [StoredMusicRoot]) -> [Song] {
        guard let store = projectCatalogStore,
              let entries = try? store.loadEntries()
        else { return [] }
        let wanted: Set<ProjectID> = [review.existingProjectID, review.candidateProjectID]
        let relevant = entries.filter { wanted.contains($0.record.id) }
        guard !relevant.isEmpty else { return [] }
        let activeLocations = relevant.flatMap { entry in
            entry.record.locations.filter { $0.kind == .active }
        }
        guard !activeLocations.isEmpty else { return [] }
        let bookmarkResolver = FoundationSecurityScopedBookmarks()
        func absoluteURL(for location: ProjectLocation) -> URL? {
            guard let root = roots.first(where: { $0.id == location.rootID }),
                  let resolved = try? root.resolvedURL(using: bookmarkResolver),
                  !location.relativePath.isEmpty,
                  !location.relativePath.hasPrefix("/")
            else { return nil }
            return resolved.appendingPathComponent(location.relativePath)
        }
        let locationPaths = Set(activeLocations.compactMap { location in
            absoluteURL(for: location).map(Self.vaultCanonicalPath)
        })
        guard !locationPaths.isEmpty else { return [] }
        return songs.filter { song in
            locationPaths.contains(Self.vaultCanonicalPath(song.folderPath))
        }
    }

    /// Cancels a bounded Done retry without reusing its approval. Also releases
    /// any recorded capacity postponement so a fresh explicit Done (or undo +
    /// re-Done) resumes normal automatic behavior; a still-full destination
    /// simply records it again on the next rejection. Owned by
    /// `ProjectVaultOperationCoordinator`.
    func cancelDoneArchiveRetry(for songID: String) {
        operations.cancelDoneRetry(for: songID)
    }
    // MARK: - Bound authorization (final contract)
    //
    // Every explicit confirmation captures its authorization BEFORE the dialog
    // is presented. The exact captured token travels
    // pendingArchiveConfirmation -> confirmPendingArchive ->
    // archiveInProjectVault(authorization:) -> queue closure -> bounded Done
    // retries. It is never re-captured or strengthened at execution: a
    // copy-only token stays copy-only even when live settings later become
    // permissive, and any source/root/identity drift fails closed in the
    // runtime. The compatibility `archive(song:trigger:)` overload (nil
    // authorization, including automatic Done without confirmation) is always
    // copy-only: a new destructive action always needs a fresh confirmation.
    // Undo or a status change away from Done revokes the matching capture,
    // dialog, queued Done operation, retry budget, and inflight Done task; a
    // revoked approval is never reused by a later retry or relaunch. A delayed
    // automatic retry reuses the same bound token downgraded to copy-only —
    // never the destructive approval, and never a freshly minted one.

    func requestArchiveNow(for song: Song) {
        guard canArchiveInProjectVault(song) else { return }
        startBoundArchiveCapture(for: song, trigger: .manual)
    }

    func requestWorkflowDoneArchive(for song: Song) {
        guard canMutateWorkflowStatus(for: song), song.workflowStatus != .done else { return }
        guard canArchiveInProjectVault(song) else {
            metadata?.applyWorkflowStatus(.done, for: song)
            return
        }
        startBoundArchiveCapture(for: song, trigger: .workflowDone)
    }

    /// Fresh bounded Done confirmation after identity review.
    /// The user already committed `.done` via `confirmPendingArchive` before the runtime
    /// raised identity ambiguity, so `requestWorkflowDoneArchive` would reject the
    /// already-done song and strand the operation. This re-issues the same explicit
    /// Done confirmation without mutating workflow status or inventing undo.
    func requestWorkflowDoneReconfirmation(for song: Song) {
        guard canArchiveInProjectVault(song),
              songs.first(where: { $0.id == song.id }) != nil else { return }
        startBoundArchiveCapture(for: song, trigger: .workflowDone)
    }

    /// Asynchronously captures the bound authorization before presenting the
    /// dialog. Manual intent requests removal; Done intent requests the
    /// current settings ceiling. A removal request that is already gated falls
    /// back to a copy-only capture so the dialog agrees the token; only a
    /// capture that cannot even copy surfaces an actionable message with no
    /// queued destruction. A missing current song never falls back to a wrong
    /// source: the capture aborts and the runtime rechecks the binding.
    private func startBoundArchiveCapture(for song: Song, trigger: ProjectVaultArchiveTrigger) {
        let songID = song.id
        dialogs.beginCapture(songID: songID) { generation in
            Task { @MainActor [weak self] in
                await self?.captureArchiveAuthorization(songID: songID, trigger: trigger, generation: generation)
            }
        }
    }

    /// The body of one capture. Every await is followed by a check that the
    /// capture is still current (`isCurrentCapture`) and not cancelled, so a
    /// superseded capture presents nothing.
    private func captureArchiveAuthorization(
        songID: String,
        trigger: ProjectVaultArchiveTrigger,
        generation: UInt64
    ) async {
        if let probe = dialogs.captureProbe {
            await probe()
        }
        guard !Task.isCancelled, dialogs.isCurrentCapture(generation) else { return }
        guard let runtime = projectVaultRuntime else {
            dialogs.endCurrentCapture(songID: songID, generation: generation)
            return
        }
        guard let current = songs.first(where: { $0.id == songID }) else {
            dialogs.endCurrentCapture(songID: songID, generation: generation)
            return
        }
        let catalogID = projectVaultSnapshot(for: current)?.record.id
        // Settings decide whether removal is requested; unreadable settings
        // refuse the capture instead of reading as "no review pending".
        let settings: AppSettings
        do {
            settings = try loadSettingsForWrite()
        } catch {
            dialogs.endCapture(songID: songID)
            setProjectVaultStatusMessage(error.localizedDescription)
            return
        }
        // A pending Keep Local review never presents the removal prompt:
        // Archive Now points at the review and captures copy-only, so an
        // explicit Archive Copy may still proceed. Done derives its
        // ceiling from `permitsUserInitiatedRemoval`, which is already
        // false while review is pending.
        let keepLocalReviewRequired = settings.vault.keepLocalReviewRequired
        if trigger == .manual, keepLocalReviewRequired {
            setProjectVaultStatusMessage(
                ProjectVaultConfirmationCopy.keepLocalReviewRequiredArchiveNowMessage
            )
        }
        let requestedRemoving: Bool
        switch trigger {
        case .manual:
            requestedRemoving = !keepLocalReviewRequired
        case .workflowDone:
            // User-initiated Done honors the explicit free-space intent
            // plus the backup acknowledgement (and master enablement,
            // pause, Keep Local, and activity gates at capture/execution).
            requestedRemoving = ProjectVaultRolloutPolicy.permitsUserInitiatedRemoval(settings.vault)
        case .backupCopy:
            requestedRemoving = false
        @unknown default:
            requestedRemoving = false
        }
        let authorization: ProjectVaultArchiveAuthorization
        if requestedRemoving {
            do {
                authorization = try await runtime.captureArchiveAuthorization(
                    for: current,
                    trigger: trigger,
                    removingActiveCopy: true,
                    catalogProjectID: catalogID
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, dialogs.isCurrentCapture(generation) else { return }
                guard let retryCurrent = songs.first(where: { $0.id == songID }) else { return }
                let retryCatalog = projectVaultSnapshot(for: retryCurrent)?.record.id
                do {
                    authorization = try await runtime.captureArchiveAuthorization(
                        for: retryCurrent,
                        trigger: trigger,
                        removingActiveCopy: false,
                        catalogProjectID: retryCatalog
                    )
                } catch is CancellationError {
                    return
                } catch let copyError {
                    guard !Task.isCancelled, dialogs.isCurrentCapture(generation) else { return }
                    dialogs.endCapture(songID: songID)
                    setProjectVaultStatusMessage("\(copyError.localizedDescription)")
                    diagnostics.log(.warning, "Archive authorization capture failed: \(copyError)")
                    return
                }
            }
        } else {
            do {
                authorization = try await runtime.captureArchiveAuthorization(
                    for: current,
                    trigger: trigger,
                    removingActiveCopy: false,
                    catalogProjectID: catalogID
                )
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, dialogs.isCurrentCapture(generation) else { return }
                dialogs.endCapture(songID: songID)
                setProjectVaultStatusMessage("\(error.localizedDescription)")
                diagnostics.log(.warning, "Archive authorization capture failed: \(error)")
                return
            }
        }
        guard !Task.isCancelled, dialogs.isCurrentCapture(generation) else { return }
        guard let live = songs.first(where: { $0.id == songID }),
              live.id == authorization.songID,
              authorization.trigger == trigger else {
            dialogs.endCurrentCapture(songID: songID, generation: generation)
            return
        }
        // The dialog must agree the captured token; a copy-only token can
        // never escalate, however permissive live settings become.
        let willRemove = authorization.permitsRemoval
        let liveSettings: AppSettings
        do {
            liveSettings = try loadSettingsForWrite()
        } catch {
            dialogs.endCapture(songID: songID)
            setProjectVaultStatusMessage(error.localizedDescription)
            return
        }
        // Done backs up without asking. Only a removal opens the dialog: it
        // deletes the folder on this Mac, so it keeps its explicit choice.
        // A copy capture passes Emergency Stop, but the Done copy then refuses
        // it (`validateAutomaticArchivingEligibility`), so that refusal is read
        // here and named instead of queuing a copy that cannot run.
        if trigger == .workflowDone, !willRemove {
            dialogs.endCurrentCapture(songID: songID, generation: generation)
            markDoneAndBackUp(
                live,
                authorization: authorization,
                backupPausedReason: ProjectVaultRolloutPolicy.userInitiatedRefusal(liveSettings.vault, removing: false)
            )
            return
        }
        let vaultFolderName = liveSettings.musicRoots
            .first { $0.id == liveSettings.vault.archiveRootID }?.displayName
        // Bind the dialog title to the live song; the authorization itself
        // carries no title and the runtime revalidates the bound source.
        dialogs.presentConfirmation(
            ProjectVaultArchiveConfirmation(
                songID: live.id,
                songTitle: live.effectiveDisplayTitle,
                trigger: trigger,
                willRemoveActiveCopy: willRemove,
                independentBackupConfirmed: liveSettings.vault.independentBackupConfirmed,
                authorization: authorization,
                vaultFolderName: vaultFolderName
            ),
            generation: generation
        )
    }

    func confirmPendingArchive() {
        guard let pending = dialogs.pendingArchiveConfirmation,
              let song = songs.first(where: { $0.id == pending.songID }) else { return }
        // Fail closed on a dialog/token disagreement: a copy-only token can
        // never authorize removal, and a mismatched song/trigger queues nothing.
        if let authorization = pending.authorization {
            guard authorization.songID == song.id,
                  authorization.trigger == pending.trigger,
                  pending.willRemoveActiveCopy == authorization.permitsRemoval else { return }
        } else if pending.willRemoveActiveCopy {
            return
        }
        dialogs.closeConfirmation()
        // An explicit user confirmation restarts the bounded Done-retry budget and
        // supersedes any timer-driven retry that is still waiting for this song.
        operations.cancelPendingRetry(for: song.id)
        if pending.trigger == .workflowDone {
            guard commitWorkflowDoneForConfirmation(song) else { return }
            let updated = songs.first(where: { $0.id == song.id }) ?? song
            archiveInProjectVault(updated, trigger: .workflowDone, authorization: pending.authorization)
            return
        }
        archiveInProjectVault(song, trigger: pending.trigger, authorization: pending.authorization)
    }

    /// The one "commit Done, register Undo, continue" recipe shared by every Done
    /// confirmation. Returns true only when the caller may go on to queue the
    /// archive (or write Keep Local). A refused commit changed nothing, so it
    /// registers no Undo and stops; the gate that refused already reported its
    /// warning. A commit that stayed visible but was not durably saved keeps its
    /// Undo (the visible change happened) yet must not start a transfer for a Done
    /// that would be lost on the next launch.
    private func commitWorkflowDoneForConfirmation(_ song: Song) -> Bool {
        let previous = song.workflowStatus
        let outcome: MetadataCommitOutcome = previous == .done
            ? .saved
            : metadata?.commitWorkflowStatus(.done, for: song) ?? .refused
        if outcome == .refused { return false }
        metadata?.registerWorkflowStatusUndo(
            songID: song.id,
            previousStatus: previous,
            previousPosition: song.boardPosition,
            actionName: "Mark Done"
        )
        if outcome == .savedWithWarning {
            setProjectVaultStatusMessage("Done couldn't be saved, so nothing was archived. No project files were changed.")
            return false
        }
        return true
    }

    func cancelPendingArchive() {
        dialogs.cancelCapture()
    }

    /// Done choice: Back Up and Remove from Mac. Offered only when the bound
    /// removal token allows it. Commits Done, then queues the exact captured
    /// removal token. Validates pending song/trigger/token and clears
    /// pending/retry state; registers a meaningful Undo.
    func confirmWorkflowDoneFreeSpace() {
        guard let pending = dialogs.pendingArchiveConfirmation,
              pending.trigger == .workflowDone,
              let song = songs.first(where: { $0.id == pending.songID }),
              let authorization = pending.authorization,
              authorization.songID == song.id,
              authorization.trigger == .workflowDone,
              pending.willRemoveActiveCopy == authorization.permitsRemoval,
              authorization.permitsRemoval else { return }
        dialogs.closeConfirmation()
        operations.cancelPendingRetry(for: song.id)
        guard commitWorkflowDoneForConfirmation(song) else { return }
        let updated = songs.first(where: { $0.id == song.id }) ?? song
        archiveInProjectVault(updated, trigger: .workflowDone, authorization: authorization)
    }

    /// Done choice: Mark Done and Back Up, in the dialog that also offers a
    /// removal. Queues the same bound token downgraded to copy-only. Never
    /// recaptures removal. Validates pending song/trigger/token and clears
    /// pending/retry state; registers a meaningful Undo.
    func confirmWorkflowDoneKeepCopy() {
        guard let pending = dialogs.pendingArchiveConfirmation,
              pending.trigger == .workflowDone,
              let song = songs.first(where: { $0.id == pending.songID }) else { return }
        if let authorization = pending.authorization {
            guard authorization.songID == song.id,
                  authorization.trigger == pending.trigger,
                  pending.willRemoveActiveCopy == authorization.permitsRemoval else { return }
            dialogs.closeConfirmation()
            markDoneAndBackUp(song, authorization: authorization.downgradedToCopyOnly())
            return
        }
        // No bound token (copy-only path): still commit Done and queue a
        // verified copy without removal. A removal request without a token
        // never proceeds.
        guard !pending.willRemoveActiveCopy else { return }
        dialogs.closeConfirmation()
        markDoneAndBackUp(song, authorization: nil)
    }

    /// Marks Done (with Undo) and queues a copy-only backup; the folder stays
    /// on this Mac. A Done drop without a removal choice comes here at once.
    /// While the settings refuse a copy, or Keep Local pins the song, it only
    /// marks Done and says why; the automatic Done copy makes the backup once
    /// the refusal ends.
    private func markDoneAndBackUp(
        _ song: Song,
        authorization: ProjectVaultArchiveAuthorization?,
        backupPausedReason: ProjectVaultRuntimeError? = nil
    ) {
        operations.cancelPendingRetry(for: song.id)
        guard commitWorkflowDoneForConfirmation(song) else { return }
        if let backupPausedReason {
            setProjectVaultStatusMessage("Marked Done. \(ProjectVaultConfirmationCopy.backupPausedMessage(for: backupPausedReason))")
            return
        }
        if observation.isIntentionalKeepLocalSkip(for: song) {
            setProjectVaultStatusMessage(ProjectVaultConfirmationCopy.doneKeepLocalMessage)
            return
        }
        let updated = songs.first(where: { $0.id == song.id }) ?? song
        archiveInProjectVault(updated, trigger: .workflowDone, authorization: authorization)
    }

    /// Done choice: Mark Done Without Backup. Commits Done, persists Keep Local, and
    /// queues no transfer. Validates pending song/trigger/token and clears
    /// pending/retry state; registers a meaningful Undo. A Keep Local setting
    /// failure never silently triggers an archive.
    func confirmWorkflowDoneKeepLocal() {
        guard let pending = dialogs.pendingArchiveConfirmation,
              pending.trigger == .workflowDone,
              let song = songs.first(where: { $0.id == pending.songID }) else { return }
        if let authorization = pending.authorization {
            guard authorization.songID == song.id,
                  authorization.trigger == pending.trigger,
                  pending.willRemoveActiveCopy == authorization.permitsRemoval else { return }
        } else if pending.willRemoveActiveCopy {
            return
        }
        dialogs.closeConfirmation()
        operations.cancelPendingRetry(for: song.id)
        guard commitWorkflowDoneForConfirmation(song) else { return }
        do {
            let project = observation.keepLocalProject(for: song)
            try settingsStore.updateSettings { settings in
                settings.vault.keepLocalPins.pin(project)
            }
            refreshProjectVaultPresentationContext()
        } catch {
            diagnostics.log(.error, "Project Vault Keep Local setting failed: \(error)")
            setProjectVaultStatusMessage("Keep Local could not be saved. No project files were changed.")
        }
    }

    func archiveInProjectVault(_ song: Song, trigger: ProjectVaultArchiveTrigger = .manual, authorization: ProjectVaultArchiveAuthorization? = nil) {
        guard let projectVaultRuntime,
              canArchiveInProjectVault(song),
              !operations.busySongIDs.contains(song.id) else { return }
        // Fail closed before queueing: a token bound to another song/trigger
        // (or a removal token on a backup copy) never queues destruction; the
        // runtime rechecks the same binding after its awaits.
        if let authorization {
            guard authorization.songID == song.id,
                  authorization.trigger == trigger else {
                setProjectVaultStatusMessage(ProjectVaultAuthorizationError.songMismatch.localizedDescription)
                return
            }
            if trigger == .backupCopy, authorization.permitsRemoval {
                setProjectVaultStatusMessage(ProjectVaultAuthorizationError.backupCopyRemovalForbidden.localizedDescription)
                return
            }
        }
        let capturedAuthorization = authorization
        enqueueProjectVaultOperation(
            for: song, label: trigger == .backupCopy ? "Backup" : "Archive",
            startMessage: trigger == .workflowDone ? "Done — checking Project Vault safety…" : "Archiving and verifying a Project Vault copy…",
            trigger: trigger
        ) { model in
            do {
                // Never fall back to a stale source: a missing current song
                // queues nothing and the runtime revalidates the bound source.
                guard let currentSong = model.songs.first(where: { $0.id == song.id }) else {
                    model.setProjectVaultStatusMessage("The project is no longer available. Nothing was archived.")
                    return false
                }
                if let capturedAuthorization {
                    guard capturedAuthorization.songID == currentSong.id else {
                        model.setProjectVaultStatusMessage(ProjectVaultAuthorizationError.songMismatch.localizedDescription)
                        return false
                    }
                }
                let snapshot: ProjectVaultRuntimeSnapshot
                if let capturedAuthorization {
                    snapshot = try await model.waitForProjectVaultSlot {
                        try await projectVaultRuntime.archive(song: currentSong, trigger: trigger, authorization: capturedAuthorization)
                    }
                } else {
                    snapshot = try await model.waitForProjectVaultSlot {
                        try await projectVaultRuntime.archive(song: currentSong, trigger: trigger)
                    }
                }
                model.operations.noteSuccessfulTransfer(for: song.id)
                model.cacheProjectVaultSnapshot(snapshot)
                model.rebuildProjectVaultPresentationCache()
                await model.refreshProjectVaultSnapshots()
                if snapshot.transfer?.isWaitingForProviderUpload == true {
                    model.setProjectVaultStatusMessage(ProjectVaultActivityExplanation.transfer(.awaitingProviderDurability))
                    return true
                }
                let livePath = model.songs.first(where: { $0.id == song.id })?.folderPath ?? song.folderPath
                let activeRetained = FileManager.default.fileExists(atPath: livePath.path)
                model.setProjectVaultStatusMessage(activeRetained
                    ? "Backup copy verified. The project remains in Active Projects."
                    : "Archived and verified. Find this song in Show archived songs to restore it.")
                return true
            } catch is CancellationError {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch is VaultTransferInterruption {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage(CancelCopy.transferStopped)
                return false
            } catch let error as ProjectVaultRuntimeError {
                if case .identityAmbiguous(let title, let reason) = error {
                    guard let liveSong = model.songs.first(where: { $0.id == song.id }) else {
                        model.setProjectVaultStatusMessage("The project is no longer available. Nothing was archived.")
                        return false
                    }
                    await model.beginIdentityReview(
                        for: liveSong,
                        title: title,
                        reason: reason,
                        trigger: trigger
                    )
                    return false
                }
                _ = await model.refreshProjectVaultSnapshots()
                if trigger == .workflowDone {
                    model.setProjectVaultStatusMessage("Marked Done. \(error.localizedDescription)")
                    model.diagnostics.log(.warning, "Done auto-archive postponed: \(error)")
                    if case .activityPostponed(let reason) = error {
                        if reason.permitsBoundedAutomaticRetry {
                            model.scheduleDoneArchiveRetry(for: song, authorization: capturedAuthorization)
                        } else if reason == .insufficientArchiveCapacity || reason == .archiveCapacityUnavailable {
                            // Non-retryable capacity: remember it so later automatic
                            // refreshes (launch recovery, settings changes, the
                            // recovery timer) do not immediately re-attempt a
                            // destination known to be full. Deliberate manual
                            // attempts bypass that gate and re-record on failure.
                            model.operations.noteCapacityPostponed(songID: song.id)
                        }
                    }
                    return false
                }
                model.setProjectVaultStatusMessage("Archive did not complete: \(error.localizedDescription)")
                model.diagnostics.log(.error, "Project Vault archive failed: \(error)")
                return false
            } catch let error as ProjectVaultAuthorizationError {
                _ = await model.refreshProjectVaultSnapshots()
                if trigger == .workflowDone {
                    model.setProjectVaultStatusMessage("Marked Done. \(error.localizedDescription)")
                    model.diagnostics.log(.warning, "Done auto-archive postponed: \(error)")
                    return false
                }
                model.setProjectVaultStatusMessage("Archive did not complete: \(error.localizedDescription)")
                model.diagnostics.log(.error, "Project Vault archive failed: \(error)")
                return false
            } catch {
                _ = await model.refreshProjectVaultSnapshots()
                model.setProjectVaultStatusMessage("Archive did not complete: \(error.localizedDescription)")
                model.diagnostics.log(.error, "Project Vault archive failed: \(error)")
                return false
            }
        }
    }

    private func scheduleDoneArchiveRetry(for song: Song, authorization: ProjectVaultArchiveAuthorization? = nil) {
        // Bounded retries retain the same confirmation-time token but NEVER
        // reuse a destructive approval: the same bound value is downgraded to
        // copy-only (every binding field preserved, no new removal token
        // minted), so a delayed retry can only ever produce a verified copy
        // even when live settings later become permissive. A nil authorization
        // stays on the copy-only path. Task/attempt bookkeeping is owned by
        // `ProjectVaultOperationCoordinator`.
        let retryAuthorization = authorization?.downgradedToCopyOnly()
        let songID = song.id
        operations.scheduleRetry(for: songID) { [weak self] in
            guard let self,
                  let current = self.songs.first(where: { $0.id == songID }),
                  current.workflowStatus == .done else { return }
            self.archiveInProjectVault(current, trigger: .workflowDone, authorization: retryAuthorization)
        }
    }
}

extension ArchiveVaultController: ArchiveMetadataVaultGates {}
