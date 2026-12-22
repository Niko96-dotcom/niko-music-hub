import Combine
import Foundation
import NikoMusicCore

/// The archive's library and its entry point: the stored scan list and the
/// folders it loads, their access and the first-run state, scanning and the
/// incremental updates, the song catalog and its one writer, the browse and
/// selection state, the footer and the root reset.
///
/// It builds and holds the archive's other owners and wires them in one place
/// (the initializer and the "State owners" section): `metadata`
/// (`ArchiveMetadataController`), `previewSession` (`ArchivePreviewSession`) and
/// `vault` (`ArchiveVaultController`). They reach it back through weak
/// references. Nothing is forwarded: a view observes each owner it reads
/// (this store, `page`, `browse`, `songAnalysis`, `addressBook`, `fileAccess`,
/// `metadata`, the Vault's parts and the preview session).
///
/// Rules it owns for the roots and the scan:
///
/// - Roots come only from the stored settings (`ArchiveScanList.scannedRoots`),
///   resolved through bookmarks; a fixture root pins them for tests and smoke
///   runs. A change of roots bumps `rootGeneration`, ends the scanning flag and
///   tells the scan orchestrator, so a late result for the old roots is dropped.
/// - The archive follows the store, whoever wrote it: `noteStoredSettings()`
///   compares what it last loaded (`ArchiveFollowedSettings`) and answers what the
///   change means; `followStoredSettings()` acts on the answer.
/// - A write or a Vault decision reads settings with `loadSettingsForWrite()`, which
///   refuses instead of reading defaults; New Song stays out of
///   `writeProtectedRoots()` (the roots plus the Vault archive root).
/// - First run shows only for a new user: never with roots, an access failure,
///   unreadable settings or a development bootstrap root.
@MainActor
public final class ArchiveLibraryStore: ObservableObject {

    // MARK: - Dependencies

    let settingsStore: SettingsStore
    /// Display-only settings. Writes and Vault decisions use `loadSettingsForWrite()`.
    let appSettings: AppSettingsObserver
    /// Settings-pane deep links (Vault status row → Settings → Vault).
    let router: QuickAccessRouter
    let diagnostics: Diagnostics
    let fileActions: any FileActions
    let jobStatusCenter: ShellJobStatusCenter
    let collaboratorStore: (any CollaboratorStoring)?
    let archiveRootWatcher: (any ArchiveRootWatching)?
    let runtime: MusicHubRuntimeEnvironment
    let scanOverride: (([URL]) async throws -> ScanResult)?
    /// Test seam: awaited after an incremental rescan has claimed `isScanning` and
    /// before it reads the filesystem, so a test can hold the scan in flight.
    let incrementalRescanHold: (() async -> Void)?
    let bookmarkProvider: any SecurityScopedBookmarkProviding
    private let projectVaultRuntime: (any ProjectVaultOperating)?
    private let projectCatalogStore: SQLiteProjectCatalogStore?
    private let processRunner: any StreamingExternalProcessRunning
    private let opener: MusicItemOpener
    private let browseRefreshDriver: ArchiveBrowseRefreshDriver
    public var requestConverterHandoff: ((URL) -> Void)?

    // MARK: - Roots and scan state

    /// The loaded roots. The loader writes them; tests set them to stand in for
    /// a stored root. Any writer gets the root-change rule.
    @Published var roots: [URL] = [] {
        didSet {
            guard oldValue.standardizedArchivePaths != roots.standardizedArchivePaths else { return }
            rootGeneration &+= 1
            isScanning = false
            scanOrchestrator.invalidateForRootChange()
        }
    }
    /// Bumped on every root change; a scan or cache result of an older generation is dropped.
    private(set) var rootGeneration: UInt64 = 0
    /// Set by the scan orchestrator while a scan runs.
    @Published var isScanning = false {
        didSet {
            // NMH-049: a new scan dismisses the nearby scan error.
            // Guarded so an already-clear error adds no extra publish.
            if isScanning, scanError != nil {
                scanError = nil
            }
            publishShellJobStatus()
        }
    }
    /// NMH-049: nearby scan failure body (footer keeps `Scan failed: …`).
    @Published private(set) var scanError: String?
    @Published private(set) var scanDiagnostics: ArchiveScanDiagnostics?
    @Published private(set) var needsFirstRunOnboarding = false {
        didSet {
            // NMH-042: first-run overlay appear/dismiss changes layout.
            if oldValue != needsFirstRunOnboarding {
                HubAccessibilityAnnouncer.layoutChanged()
            }
        }
    }
    /// The first stored root that failed to resolve, in persisted order.
    @Published private(set) var archiveAccessFailure: ArchiveAccessFailure?
    /// Keeps security-scoped access alive for bookmarked roots while the store lives.
    private var securityScopedRootAccesses: [SecurityScopedRootAccess] = []
    /// The stored roots and Vault settings last loaded; nil while settings are unreadable.
    private(set) var followedSettings: ArchiveFollowedSettings?

    // MARK: - State owners

    /// Runs full and incremental scans off the main actor; this store is its host.
    lazy var scanOrchestrator = ArchiveScanOrchestrator(host: self)
    /// Scan reconciliation with stored metadata, the index snapshot and per-song integrity.
    let catalog: ArchiveCatalogCoordinator
    /// Browse inputs (search text, shelf, collaborator, filters, sort, hidden
    /// songs), the list they produce and the reusable search index. It reads the
    /// visible catalog and the scan's skipped entries; applied results reconcile
    /// the selection.
    private(set) lazy var browse = ArchiveBrowseModel(
        refreshDriver: browseRefreshDriver,
        library: self
    )
    /// The page (board, detail, list), the selected song and the detail's
    /// disclosures. Every write of the selection
    /// reaches `selectionDidChange(previousSongID:)`.
    private(set) lazy var page = ArchivePageModel(selectionDidChange: { [weak self] previousSongID in
        self?.selectionDidChange(previousSongID: previousSongID)
    })
    /// The archive's playback owner. Every write of the selection reaches it, and every
    /// view that shows playback gets it from here. It pauses on the context's recording signal.
    let previewSession: ArchivePreviewSession
    /// BPM/key of the main preview and the project's plug-ins, with the rules
    /// that keep those caches true to the catalog. Reads only the selection.
    private(set) lazy var songAnalysis = ArchiveSongAnalysisModel(
        processRunner: processRunner,
        selectedSong: { [weak self] in self?.page.selectedSong }
    )
    /// The collaborator address book and a removal waiting for confirmation.
    private(set) lazy var addressBook = ArchiveAddressBookModel(
        store: collaboratorStore,
        diagnostics: diagnostics,
        reportWarning: { [weak self] warning in self?.recordPersistenceWarning(warning) }
    )
    /// Opening a project or preview and revealing files, inside the archive's
    /// allowed roots and the Vault block; the nearby open error and the dry-run path.
    private(set) lazy var fileAccess = ArchiveFileAccessModel(
        opener: opener,
        fileActions: fileActions,
        diagnostics: diagnostics,
        dryRunOpen: runtime.dryRunOpen,
        library: self
    )
    /// Metadata edits: mutation, gate and persistence ordering, notes/status undo,
    /// repair IDs and delayed index persistence. It holds this store and the
    /// Vault weakly as its peers and fails closed when they are gone.
    private(set) lazy var metadata = ArchiveMetadataController(catalog: catalog, library: self, vault: vault)
    /// The Project Vault: its observation, queue and dialogs, and the archive,
    /// restore and Done intents. It holds this store weakly as its library.
    private(set) lazy var vault = ArchiveVaultController(
        projectVaultRuntime: projectVaultRuntime,
        projectCatalogStore: projectCatalogStore,
        settingsStore: settingsStore,
        appSettings: appSettings,
        diagnostics: diagnostics,
        fileActions: fileActions,
        jobStatusCenter: jobStatusCenter,
        runtime: runtime,
        library: self
    )

    var storedSettingsCancellable: AnyCancellable?

    // MARK: - Song catalog

    /// The songs this browser holds: the scan baseline and the visible list,
    /// with an id index. `applyCatalogEdit(_:)` is its only writer: the setter
    /// is private to this file, so another writer does not compile.
    private(set) var songCatalog = SongCatalog()

    /// The visible list: the scan baseline plus archive-only Vault projections
    /// when they are shown. Views read it.
    var songs: [Song] { songCatalog.visible }

    /// Songs discovered by the configured active/scan roots. Project Vault archive
    /// generations are projected into `songs` only when the user opts into them, so
    /// toggling that view never loses the clean scan baseline.
    var scannedSongs: [Song] { songCatalog.scanned }

    func liveSong(id: String, fallback: Song) -> Song {
        songCatalog.song(id: id) ?? fallback
    }

    /// The catalog's song with this id, or nil when the catalog has none.
    func heldSong(id: String) -> Song? {
        songCatalog.song(id: id)
    }

    /// The songs of `incoming` that the catalog does not hold as they are (new or different).
    func changedSongs(in incoming: [Song]) -> [Song] {
        songCatalog.changedSongs(in: incoming)
    }

    /// The ways the catalog changes. `applyCatalogEdit(_:)` applies them.
    enum SongCatalogEdit {
        /// The cached index at launch.
        case load([Song])
        /// A scan result: unique by id and sharing the held values, then projected.
        case rescan([Song])
        /// The baseline again through the projection: Vault snapshots, "Show
        /// archived", Vault settings or roots changed.
        case reproject
        /// New Song: added to the baseline by title, then projected.
        case add(Song)
        /// Metadata edits and collaborator removal: songs replaced by id, in one
        /// batch, without a projection.
        case replace([Song])
        /// A root change: both lists empty.
        case clear
    }

    /// The catalog's writer. Projects the edit through the Vault observation,
    /// writes `songCatalog` and runs the follow-up work in one place:
    ///
    /// - a new visible list rebuilds the Vault card cache, then publishes
    ///   (`.replace` rebuilds only the replaced songs' cards);
    /// - any change recomputes the browse results (an edit of one song goes into
    ///   them in place where it can; they reconcile the selection), and lets the
    ///   song analysis follow it (`ArchiveSongAnalysisModel.follow`);
    /// - `.load`, `.rescan` and `.add` sync the repair state;
    /// - `.rescan` and `.add` persist the index (a rescan even when the songs are
    ///   equal, because the index carries the scan date), `.reproject` when the
    ///   baseline changed (the index persist writes the baseline).
    ///
    /// Returns the change, so a writer can do the work only it knows about.
    @discardableResult
    func applyCatalogEdit(_ edit: SongCatalogEdit) -> SongCatalogChange {
        var next = songCatalog
        func project(_ baseline: [Song]) -> SongCatalogChange {
            let projected = vault.projectVaultCatalog(from: baseline)
            return next.replaceAll(scanned: projected.scannedSongs, visible: projected.visibleSongs)
        }
        switch edit {
        case .load, .rescan, .add, .clear:
            // The disk may have changed since the cards last resolved the song folders.
            vault.observation.forgetCardFolders()
        case .reproject, .replace:
            break
        }
        let change: SongCatalogChange
        switch edit {
        case .load(let songs):
            change = project(songs)
        case .rescan(let songs):
            // Share before projecting, so the visible list shares the held values too.
            change = project(next.sharingHeldValues(songs))
        case .reproject:
            change = project(next.scanned)
        case .add(let song):
            change = project(next.scannedAdding(song))
        case .replace(let songs):
            // An archive-only projection is replaced in the visible list but never joins the baseline.
            change = next.replace(songs, isArchiveOnly: vault.isArchivedProject)
        case .clear:
            change = next.removeAll()
        }
        if !change.isEmpty {
            if change.visibleChanged {
                // Cards ask for their Project Vault state while SwiftUI reconciles a
                // selection change: the lookup is built before the publish.
                if case .replace = edit {
                    vault.observation.rebuildCards(
                        replacing: change.changed.map(\.after), in: songCatalog.visible, with: next.visible
                    )
                } else {
                    vault.rebuildProjectVaultPresentationCache(for: next.visible, notifyWhenChanged: false)
                }
                objectWillChange.send()
            }
            let previousSongs = songCatalog.visible
            songCatalog = next
            if case .replace = edit, change.visibleChanged, change.changed.count == 1, songCatalog.visibleIDsAreUnique {
                browse.recompute(replacing: change.changed[0], in: previousSongs)
            } else {
                refreshAfterCatalogChange()
            }
            songAnalysis.follow(
                change,
                remainingSongIDs: { Set(songs.map(\.id)) },
                pluginsSectionExpanded: page.pluginsSectionExpanded
            )
        }
        switch edit {
        case .load:
            metadata.syncRepairState()
        case .rescan, .add:
            metadata.syncRepairState()
            metadata.scheduleIndexPersist(afterNanoseconds: 0)
        case .reproject:
            if change.scannedChanged {
                metadata.scheduleIndexPersist(afterNanoseconds: 0)
            }
        case .replace:
            // `ArchiveMetadataController` owns the delayed index persist of edits.
            break
        case .clear:
            // The root reset cancels pending persists and clears the repair state itself.
            break
        }
        return change
    }

    /// The browse follow-up of a catalog change (and of new scan diagnostics,
    /// whose skipped entries the browse list shows): recompute the browse results
    /// (they reconcile the selection).
    func refreshAfterCatalogChange() {
        browse.recompute()
    }

    // MARK: - Root reset

    /// A root change (or Clear Scan Results): every owner drops what it holds for
    /// the old roots, in this order:
    ///
    /// 1. Vault work and dialogs stop first, so nothing queued for the old roots
    ///    runs while the rest resets.
    /// 2. The owners reset their own state; the order among them does not matter.
    /// 3. `applyCatalogEdit(.clear)` comes last: its browse recompute must see the
    ///    reset browse inputs and the cleared scan diagnostics, and its per-song
    ///    step drops every BPM/key result and plug-in summary.
    /// 4. The status line, after the edit, so it is the one that shows.
    func clearRootBoundArchiveState(statusMessage nextStatusMessage: String?) {
        vault.cancelPendingProjectVaultOperations()
        vault.operations.clearAllOperationMessages()
        metadata.clearForRootChange()
        songAnalysis.clearForRootChange()
        clearFooterWarning()
        scanOrchestrator.clearPendingPaths()
        previewSession.clear()
        ArchivePreviewPlayer.clearMetadataCaches()
        browse.clearForRootChange()
        page.clearForRootChange()
        vault.observation.clearForRootChange(notifyWhenChanged: false)
        scanDiagnostics = nil
        applyCatalogEdit(.clear)
        setStatusMessage(nextStatusMessage)
    }

    // MARK: - Footer

    /// What the archive footer shows. `ArchiveFooterStatus` owns the rules; the
    /// footer methods below are the only writers, and `updateFooter` announces
    /// each change through `objectWillChange`.
    private(set) var footer = ArchiveFooterStatus()
    var statusMessage: String? { footer.text }
    var statusBaseMessage: String? { footer.message }
    var persistenceWarningMessage: String? { footer.warning?.text }

    // MARK: - Read-only peers of the owners

    /// The address book's list: the projections, the scan and the metadata
    /// edits resolve collaborator names against it.
    var collaborators: [Collaborator] { addressBook.collaborators }
    var showsSidebarMorePanel: Bool {
        !roots.isEmpty
    }

    // MARK: - Init

    public convenience init(
        context: ToolContext,
        archiveIndexStore: (any ArchiveIndexStoring)? = nil,
        songMetadataStore: (any SongUserMetadataStoring)? = nil,
        songMetadataStorageUnavailable: Bool = false,
        archiveRootWatcher: (any ArchiveRootWatching)? = nil,
        collaboratorStore: (any CollaboratorStoring)? = nil,
        browseSearchDebounceNanoseconds: UInt64 = 200_000_000,
        runtime: MusicHubRuntimeEnvironment = .current
    ) {
        self.init(
            context: context,
            archiveIndexStore: archiveIndexStore,
            songMetadataStore: songMetadataStore,
            songMetadataStorageUnavailable: songMetadataStorageUnavailable,
            archiveRootWatcher: archiveRootWatcher,
            collaboratorStore: collaboratorStore,
            projectVaultRuntime: nil,
            browseSearchDebounceNanoseconds: browseSearchDebounceNanoseconds,
            runtime: runtime,
            scanOverride: nil
        )
    }

    public convenience init(
        context: ToolContext,
        archiveIndexStore: (any ArchiveIndexStoring)? = nil,
        folderFingerprintStore: SQLiteFolderFingerprintStore? = nil,
        songMetadataStore: (any SongUserMetadataStoring)? = nil,
        songMetadataStorageUnavailable: Bool = false,
        archiveRootWatcher: (any ArchiveRootWatching)? = nil,
        collaboratorStore: (any CollaboratorStoring)? = nil,
        projectVaultRuntime: (any ProjectVaultOperating)?,
        projectCatalogStore: SQLiteProjectCatalogStore? = nil,
        browseSearchDebounceNanoseconds: UInt64 = 200_000_000,
        runtime: MusicHubRuntimeEnvironment = .current
    ) {
        self.init(
            context: context,
            archiveIndexStore: archiveIndexStore,
            folderFingerprintStore: folderFingerprintStore,
            songMetadataStore: songMetadataStore,
            songMetadataStorageUnavailable: songMetadataStorageUnavailable,
            archiveRootWatcher: archiveRootWatcher,
            collaboratorStore: collaboratorStore,
            projectVaultRuntime: projectVaultRuntime,
            projectCatalogStore: projectCatalogStore,
            browseSearchDebounceNanoseconds: browseSearchDebounceNanoseconds,
            runtime: runtime,
            scanOverride: nil
        )
    }

    init(
        context: ToolContext,
        archiveIndexStore: (any ArchiveIndexStoring)? = nil,
        folderFingerprintStore: SQLiteFolderFingerprintStore? = nil,
        songMetadataStore: (any SongUserMetadataStoring)? = nil,
        songMetadataStorageUnavailable: Bool = false,
        archiveRootWatcher: (any ArchiveRootWatching)? = nil,
        collaboratorStore: (any CollaboratorStoring)? = nil,
        projectVaultRuntime: (any ProjectVaultOperating)? = nil,
        projectCatalogStore: SQLiteProjectCatalogStore? = nil,
        browseSearchDebounceNanoseconds: UInt64 = 200_000_000,
        runtime: MusicHubRuntimeEnvironment = .current,
        bookmarkProvider: any SecurityScopedBookmarkProviding = FoundationSecurityScopedBookmarks(),
        scanOverride: (([URL]) async throws -> ScanResult)?,
        incrementalRescanHold: (() async -> Void)? = nil,
        incrementalOperationHold: (() async -> Void)? = nil,
        workspaceOpener: (any WorkspaceOpening)? = nil
    ) {
        self.settingsStore = context.settingsStore
        self.appSettings = context.appSettings
        self.router = context.router
        self.diagnostics = context.diagnostics
        self.fileActions = context.fileActions
        self.jobStatusCenter = context.jobStatusCenter
        self.previewSession = ArchivePreviewSession(capture: context.audioCaptureActivity)
        previewSession.openOutputConnection()
        self.processRunner = context.processRunner
        self.collaboratorStore = collaboratorStore
        self.archiveRootWatcher = archiveRootWatcher
        self.runtime = runtime
        self.projectVaultRuntime = projectVaultRuntime
        self.projectCatalogStore = projectCatalogStore
        self.scanOverride = scanOverride
        self.incrementalRescanHold = incrementalRescanHold
        self.bookmarkProvider = bookmarkProvider
        self.catalog = ArchiveCatalogCoordinator(
            archiveIndexStore: archiveIndexStore,
            folderFingerprintStore: folderFingerprintStore,
            songMetadataStore: songMetadataStore,
            songMetadataStorageUnavailable: songMetadataStorageUnavailable,
            collaboratorStore: collaboratorStore,
            diagnostics: context.diagnostics,
            settingsStore: context.settingsStore,
            beforeIncrementalScan: incrementalOperationHold
        )
        self.browseRefreshDriver = ArchiveBrowseRefreshDriver(debounceNanoseconds: browseSearchDebounceNanoseconds)
        let dryRunOnly = runtime.dryRunOpen
        self.opener = MusicItemOpener(
            workspace: dryRunOnly ? nil : (workspaceOpener ?? AppKitWorkspaceOpener()),
            log: { [diagnostics] message in
                diagnostics.log(.info, message)
            }
        )
        vault.attach(metadata: metadata)
        loadRootsFromSettings()
        followStoredSettingsChanges()
        page.attach(context.navigationHistory) { [weak self] route in
            self?.restoreNavigationRoute(route)
        }
        vault.refreshProjectVaultPresentationContext(notifyWhenChanged: false)
        addressBook.load()
        refreshFirstRunState()
        restartArchiveRootWatching()
        let cachedIndex = loadCachedIndexIfAvailable()
        Task {
            await self.vault.recoverProjectVaultAndRefresh()
        }
        if archiveRootWatcher != nil, !roots.isEmpty, !runtime.usesFixtureRoot {
            setStatusMessage("Scanning archive...")
            Task { await scanOrchestrator.scanAfterLaunch(cachedIndex: cachedIndex) }
        }
    }

    /// Every settings save publishes through `appSettings` on the main queue,
    /// after the store holds it; the archive follows each one, whoever wrote it.
    /// `@Published` emits before the observer stores the value, so the reaction
    /// waits one main-queue turn: by then `appSettings.settings` is current too.
    private func followStoredSettingsChanges() {
        storedSettingsCancellable = appSettings.$settings
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.followStoredSettings() }
            }
    }

    deinit {
        // Each owner cancels its own work when it is released with this
        // store: the Vault (`ArchiveVaultController` and its parts) and the
        // delayed index persist (`ArchiveMetadataController`).
    }

    // MARK: - Intents across owners

    /// The By Collaborator shelf starts on the address book's first collaborator.
    func selectShelf(_ shelf: ArchiveSmartShelf) {
        browse.selectShelf(shelf, defaultCollaboratorID: collaborators.first?.id)
    }

    /// Mirrors scan activity into the shell job status center; driven by the
    /// `isScanning` observer. The Vault owner mirrors its transfer.
    func publishShellJobStatus() {
        if isScanning {
            jobStatusCenter.setExtraJob(
                sourceID: ShellJobExtraSourceID.archiveScan,
                status: ShellJobStatusCopy.archiveScanStatus,
                cancel: { [weak self] in
                    Task { @MainActor in
                        self?.cancelScan()
                    }
                }
            )
        } else {
            jobStatusCenter.setExtraJob(sourceID: ShellJobExtraSourceID.archiveScan, status: nil)
        }
    }

    func convertMainPreview(for song: Song) {
        guard let id = song.mainPreviewCandidateID,
              let url = song.previewCandidates.first(where: { $0.id == id })?.filePath else {
            return
        }
        requestConverterHandoff?(url)
    }

    func chooseTemplateFolder() -> URL? {
        fileActions.chooseDirectory(prompt: "Choose Template Folder")
    }
}

// MARK: - Footer status

/// The only writers of `footer`. Each publishes only when the footer changes,
/// so a background message that a Project Vault hold ignores costs no render.
extension ArchiveLibraryStore {
    func setStatusMessage(_ message: String?) {
        updateFooter { $0.show(message, from: .action) }
    }

    func setProjectVaultStatusMessage(_ message: String?) {
        updateFooter { $0.show(message, from: .projectVault) }
    }

    func setBackgroundStatusMessage(_ message: String?) {
        updateFooter { $0.show(message, from: .background) }
    }

    func recordPersistenceWarning(_ warning: String) {
        recordPersistenceWarning(ArchiveFooterStatus.Warning(warning))
    }

    func recordPersistenceWarning(_ warning: ArchiveFooterStatus.Warning) {
        updateFooter { $0.raise(warning) }
    }

    func resolveFooterWarning(_ kind: ArchiveFooterStatus.Warning.Kind) {
        updateFooter { $0.resolve(kind) }
    }

    /// Root change: no warning about the previous roots stays.
    func clearFooterWarning() {
        updateFooter { $0.clearWarning() }
    }

    /// After a song-details repair: only a song-details warning is replaced,
    /// by the catalog's current one, or cleared when the catalog has none.
    func refreshSongDetailsWarning(_ warning: String?) {
        guard footer.warning?.kind == .songDetails else { return }
        if let warning {
            recordPersistenceWarning(warning)
        } else {
            resolveFooterWarning(.songDetails)
        }
    }

    /// Clears a Project Vault message once its condition is over, only while
    /// the footer still shows it.
    func withdrawFooterMessage(_ message: String) {
        updateFooter { $0.withdraw(message) }
    }

    private func updateFooter(_ change: (inout ArchiveFooterStatus) -> Void) {
        var next = footer
        change(&next)
        guard next != footer else { return }
        // `footer` is not `@Published`: it announces its own change.
        objectWillChange.send()
        footer = next
    }
}

// MARK: - Roots, settings and first run

extension ArchiveLibraryStore {
    var showsArchiveAccessRecovery: Bool {
        roots.isEmpty && archiveAccessFailure != nil
    }

    /// Populated library keeps its lanes visible; remaining bookmark failures
    /// surface as a compact actionable strip instead of the empty recovery
    /// overlay. Uses the same `archiveAccessFailure` (first unresolved root).
    var showsInlineArchiveAccessRecovery: Bool {
        !roots.isEmpty && archiveAccessFailure != nil
    }

    /// Resolves persisted bookmarks with the injected provider when it can, so a
    /// test double sees the resolve path too; Foundation is the fallback.
    private var bookmarkResolver: any SecurityScopedBookmarkResolving {
        (bookmarkProvider as? any SecurityScopedBookmarkResolving) ?? FoundationSecurityScopedBookmarks()
    }

    // MARK: - Settings

    /// Settings for a write or a Project Vault decision. Unreadable settings
    /// refuse the action with `ArchiveWriteGuardError.settingsUnreadable`
    /// instead of reading as defaults.
    func loadSettingsForWrite() throws -> AppSettings {
        do {
            return try settingsStore.loadSettings()
        } catch {
            diagnostics.log(.error, "Write guard could not read settings: \(error)")
            throw ArchiveWriteGuardError.settingsUnreadable
        }
    }

    /// Unreadable settings refuse the draft instead of using the default output folder.
    func newSongDraftRoot() throws -> URL {
        try loadSettingsForWrite().outputFolder.url
            .appendingPathComponent("New Song Drafts", isDirectory: true)
    }

    /// Folders a New Song must stay out of: the
    /// browsed roots plus the configured Vault archive root, which `roots` leaves out
    /// (ENG-10). It stays protected whether or not Vault is switched on: turning the
    /// switch off drops the archive from browsing but does not make its retained
    /// generations writable. The Active root is not added, so a New Song can still
    /// be created there. Both the archive's stored path and its bookmarked location,
    /// stale or not, are protected, so a moved archive folder stays covered.
    /// Unreadable settings refuse the write: without them the archive root is
    /// unknown, and `roots` alone leaves it writable while Vault is off.
    func writeProtectedRoots() throws -> [URL] {
        let settings = try loadSettingsForWrite()
        guard let archiveRoot = settings.musicRoots.first(where: { $0.id == settings.vault.archiveRootID })
        else { return roots }
        var protected = roots + [archiveRoot.fallbackURL]
        if let bookmark = archiveRoot.securityScopedBookmark,
           let current = bookmarkResolver.currentLocation(ofBookmark: bookmark) {
            protected.append(current)
        }
        return protected
    }

    /// What a change of the stored settings means. It reads the store, not a
    /// published value, so a late publish never rolls it back, and a publish of
    /// what it already follows answers `.none`. Only `.vaultChoices` and `.none`
    /// update what it follows; `.roots` waits for `loadRootsFromSettings()`.
    func noteStoredSettings() -> ArchiveStoredSettingsChange {
        let settings: AppSettings
        do {
            settings = try settingsStore.loadSettings()
        } catch {
            // Unreadable settings: the repair notice explains; keep what shows.
            return .none
        }
        let next = ArchiveFollowedSettings(settings)
        if let previous = followedSettings, !next.rootsDiffer(from: previous) {
            followedSettings = next
            return next.vault != previous.vault ? .vaultChoices : .none
        }
        // Nothing followed yet (settings were unreadable): load the roots, no Vault follow-up.
        let bindingChanged = followedSettings.map { next.vaultBindingDiffers(from: $0) } ?? false
        return .roots(vaultBindingChanged: bindingChanged)
    }

    // MARK: - Roots

    func loadRootsFromSettings() {
        if let fixtureRoot = runtime.fixtureRootURL {
            roots = [fixtureRoot]
            archiveAccessFailure = nil
            // The hook pins the roots; the stored Vault binding is still followed.
            do {
                followedSettings = ArchiveFollowedSettings(try settingsStore.loadSettings())
            } catch {
                followedSettings = nil
            }
            return
        }
        archiveAccessFailure = nil
        do {
            let settings = try settingsStore.loadSettings()
            followedSettings = ArchiveFollowedSettings(settings)
            let resolver = bookmarkResolver
            securityScopedRootAccesses.removeAll()
            let loadedRoots = ArchiveScanList.scannedRoots(in: settings)
                .compactMap { root -> URL? in
                do {
                    let resolved = try root.resolvedURL(using: resolver)
                    if root.securityScopedBookmark != nil {
                        securityScopedRootAccesses.append(SecurityScopedRootAccess(url: resolved))
                    }
                    return resolved
                } catch {
                    if archiveAccessFailure == nil {
                        archiveAccessFailure = ArchiveAccessFailure(
                            displayName: root.displayName,
                            reason: Self.userFacingArchiveAccessReason(from: error),
                            storedRootID: root.id
                        )
                        recordPersistenceWarning(.rootAccess(rootName: root.displayName))
                    }
                    diagnostics.log(.error, "Archive root bookmark resolution failed: \(error)")
                    return nil
                }
                }
            roots = ArchiveRootDisplayPolicy.storedRoots(from: loadedRoots)
        } catch {
            followedSettings = nil
            diagnostics.log(.error, "Archive settings load failed: \(error)")
            // Settings that no longer decode: the settings-repair notice explains
            // the empty archive and offers the fix, so nothing is added here.
            if !(error is DecodingError) {
                recordPersistenceWarning(.settingsLoadFailed(error))
            }
        }
        applyBootstrapRootWhenEmpty()
        refreshFirstRunState()
    }

    private func applyBootstrapRootWhenEmpty() {
        if runtime.usesIsolatedSettingsSuite {
            return
        }
        guard roots.isEmpty, let bootstrap = ArchiveDefaultRootPolicy.bootstrapRoot(runtime: runtime) else { return }
        roots = [bootstrap]
    }

    func refreshFirstRunState() {
        if runtime.usesFixtureRoot {
            needsFirstRunOnboarding = false
            return
        }
        if !roots.isEmpty {
            needsFirstRunOnboarding = false
            return
        }
        if archiveAccessFailure != nil {
            needsFirstRunOnboarding = false
            return
        }
        // Unreadable settings belong to a returning user: the settings-repair
        // notice explains the empty archive; never show the new-user sheet.
        guard let settings = try? settingsStore.loadSettings() else {
            needsFirstRunOnboarding = false
            return
        }
        let completed = settings.archiveOnboardingCompleted
        let hasDevBootstrap =
            runtime.usesIsolatedSettingsSuite
            ? false
            : ArchiveDefaultRootPolicy.bootstrapRoot(runtime: runtime) != nil
        needsFirstRunOnboarding = !completed && !hasDevBootstrap
    }

    public func completeArchiveOnboarding() {
        do {
            try settingsStore.updateSettings { settings in
                settings.archiveOnboardingCompleted = true
            }
        } catch {
            recordSettingsSaveFailure(error, context: "Archive onboarding save failed")
        }
        needsFirstRunOnboarding = false
    }

    /// A settings save the person asked for (archive roots, onboarding) failed.
    /// The decoding error of settings that no longer decode goes to
    /// diagnostics only.
    private func recordSettingsSaveFailure(_ error: any Error, context: String) {
        diagnostics.log(.error, "\(context): \(error)")
        recordPersistenceWarning(.settingsSaveFailed(error))
    }

    /// Adds folders to the stored scan list. False when there was nothing to add
    /// or the save failed (which changes nothing and shows a footer warning);
    /// `addRoots` then follows the store.
    private func saveAddedRoots(_ urls: [URL], bookmarksByURL: [URL: Data]) -> Bool {
        guard !urls.isEmpty else { return false }
        let additions = urls.map { url in
            (folder: url, bookmark: bookmarkData(for: url, provided: bookmarksByURL))
        }
        let scanList = ArchiveScanList(bookmarks: bookmarkResolver)
        do {
            try settingsStore.updateSettings { settings in
                for addition in additions {
                    settings = scanList.adding(addition.folder, bookmark: addition.bookmark, to: settings)
                }
            }
        } catch {
            recordSettingsSaveFailure(error, context: "Archive roots save failed")
            return false
        }
        return true
    }

    private func bookmarkData(for url: URL, provided: [URL: Data]) -> Data? {
        let standardized = url.standardizedFileURL
        if let bookmark = provided[url] ?? provided[standardized] {
            return bookmark
        }
        do {
            return try bookmarkProvider.makeBookmark(for: standardized)
        } catch {
            recordPersistenceWarning(ArchiveFooterStatus.Warning(
                "Archive root bookmark could not be saved for \(standardized.lastPathComponent). The folder may need to be chosen again after quit."
            ))
            diagnostics.log(.error, "Archive root bookmark save failed: \(error)")
            return nil
        }
    }

    /// Resolves the failed root again. True when it resolved and joined the
    /// roots; `retryStoredArchiveAccess` then scans.
    private func resolveFailedRootAgain() -> Bool {
        guard let failure = archiveAccessFailure else { return false }
        do {
            let settings = try settingsStore.loadSettings()
            guard let root = ArchiveScanList.scannedRoots(in: settings).first(where: { $0.id == failure.storedRootID }) else {
                return false
            }
            let resolved = try root.resolvedURL(using: bookmarkResolver)
            if root.securityScopedBookmark != nil {
                securityScopedRootAccesses.append(SecurityScopedRootAccess(url: resolved))
            }
            // Other stored roots resolved fine at load; keep them alongside the recovered one.
            roots = ArchiveRootDisplayPolicy.storedRoots(from: roots + [resolved])
            if let remaining = nextUnresolvedArchiveFailure() {
                archiveAccessFailure = remaining
                recordPersistenceWarning(.rootAccess(rootName: remaining.displayName))
            } else {
                archiveAccessFailure = nil
                resolveFooterWarning(.rootAccess)
            }
            refreshFirstRunState()
            return true
        } catch {
            archiveAccessFailure = ArchiveAccessFailure(
                displayName: failure.displayName,
                reason: Self.userFacingArchiveAccessReason(from: error),
                storedRootID: failure.storedRootID
            )
            recordPersistenceWarning(.rootAccess(rootName: failure.displayName))
            diagnostics.log(.error, "Archive root bookmark resolution failed: \(error)")
            return false
        }
    }

    /// First stored root that still fails to resolve, in persisted order.
    private func nextUnresolvedArchiveFailure() -> ArchiveAccessFailure? {
        // Presentation only (runs after a retry, which writes nothing); unreadable settings show no failure.
        guard let settings = try? settingsStore.loadSettings() else { return nil }
        let resolver = bookmarkResolver
        for root in ArchiveScanList.scannedRoots(in: settings) {
            do {
                _ = try root.resolvedURL(using: resolver)
            } catch {
                return ArchiveAccessFailure(
                    displayName: root.displayName,
                    reason: Self.userFacingArchiveAccessReason(from: error),
                    storedRootID: root.id
                )
            }
        }
        return nil
    }

    func storedArchiveAccessDirectory() -> URL? {
        guard let failure = archiveAccessFailure else { return nil }
        let settings = appSettings.settings
        guard let root = ArchiveScanList.scannedRoots(in: settings).first(where: { $0.id == failure.storedRootID }) else {
            return nil
        }
        return root.fallbackURL
    }

    static func userFacingArchiveAccessReason(from error: Error) -> String {
        if let bookmarkError = error as? SecurityScopedBookmarkError {
            switch bookmarkError {
            case .staleBookmark:
                return "Saved folder access is out of date."
            case .missingBookmark:
                return "Saved folder access is missing."
            }
        }
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !description.isEmpty else {
            return "Saved folder access could not be restored."
        }
        return description.hasSuffix(".") ? description : "\(description)."
    }
}

// MARK: - Scan, roots and stored settings
//
// `ArchiveScanOrchestrator` runs scans. These intents connect the roots and the
// scan state to the catalog, the root reset, the Vault and the footer.

extension ArchiveLibraryStore {
    func clearScanResults() {
        clearRootBoundArchiveState(statusMessage: nil)
    }

    func scan() async {
        await scanOrchestrator.scan()
    }

    func scanInBackground() async {
        await scanOrchestrator.scanInBackground()
    }

    func scanSync() {
        scanOrchestrator.scanSync()
    }

    public func cancelScan() {
        scanOrchestrator.cancelActiveScan()
    }

    public var isArchiveScanning: Bool { isScanning }

    func restartArchiveRootWatching() {
        scanOrchestrator.restartArchiveRootWatching()
    }

    /// Launch-time cache bootstrap. The snapshot decode runs off the main actor; the result
    /// is dropped when roots changed while loading or a scan already applied fresher data.
    /// Cache integrity is applied only for a current loaded result, after those freshness
    /// checks, so a late cache read can neither clear a newer corrupt-row gate nor block a
    /// clean newer scan. Empty/failed cache results never touch the gate.
    /// Returns the load's task; the rescan at launch awaits it when it may reuse the cached songs.
    @discardableResult
    func loadCachedIndexIfAvailable() -> Task<Void, Never> {
        let rootsSnapshot = roots
        let generation = rootGeneration
        return Task { @MainActor [weak self] in
            guard let self else { return }
            let report = await self.catalog.loadCachedSongsReportDetached(
                roots: rootsSnapshot,
                collaborators: self.collaborators
            )
            guard self.rootGeneration == generation else { return }
            switch report.result {
            case .failed(let warning):
                self.recordPersistenceWarning(warning)
            case .empty:
                break
            case .loaded(let songs, let scannedAt):
                // A finished scan already applied fresher results; keep them and
                // leave the integrity gate untouched.
                guard self.songs.isEmpty, self.scanDiagnostics == nil else { return }
                // Fail-closed (M1): a degraded cache metadata load must be
                // visible immediately, otherwise an edit before the first full
                // scan could overwrite a corrupt row with defaulted values.
                self.catalog.applyCacheLoadReport(report)
                if let integrityWarning = self.catalog.metadataIntegrityWarning() {
                    self.recordPersistenceWarning(integrityWarning)
                }
                self.applyCatalogEdit(.load(songs))
                // While the launch scan runs, its status line stays in charge.
                if !self.isScanning {
                    let relative = HubRelativeTime.string(for: scannedAt)
                    self.setBackgroundStatusMessage("Loaded \(CountCopy.count(songs.count, "song")) from cache (\(relative)). Scan to refresh.")
                }
            }
        }
    }

    // MARK: - Roots and stored settings

    public func addRoot(_ url: URL) {
        addRoots([url])
    }

    /// Adds folders to the stored scan list and follows the store at once. A
    /// failed save changes nothing and shows a footer warning.
    func addRoots(_ urls: [URL], bookmarksByURL: [URL: Data] = [:]) {
        guard saveAddedRoots(urls, bookmarksByURL: bookmarksByURL) else { return }
        followStoredSettings()
    }

    /// Resolves the failed root again and scans when it joined the roots.
    @discardableResult
    func retryStoredArchiveAccess() -> Bool {
        guard resolveFailedRootAgain() else { return false }
        restartArchiveRootWatching()
        setStatusMessage("Scanning archive...")
        Task { await scanInBackground() }
        return true
    }

    /// Settings were unreadable at launch (fail-closed load) and the user just
    /// repaired them: drop the stale settings warning and follow the repaired
    /// roots. The repair handler calls this at once; the publish comes later.
    public func applyRepairedSettings() {
        resolveFooterWarning(.settings)
        // Vault status read while settings were unreadable failed too; re-read
        // it now so its warning clears without a relaunch.
        Task { await vault.refreshProjectVaultSnapshots() }
        followStoredSettings()
    }

    /// The archive's one answer to a change of stored roots or Vault settings,
    /// from any writer: Settings, Set Up, this board, a repair.
    func followStoredSettings() {
        switch noteStoredSettings() {
        case .none:
            break
        case .vaultChoices:
            vault.refreshProjectVaultPresentationContext()
        case .roots(let vaultBindingChanged):
            reloadStoredRoots(vaultBindingChanged: vaultBindingChanged)
        }
    }

    /// Loads the changed scan list. Added folders keep the catalog and scan; a
    /// removal or a new Vault binding clears the root-bound state and scans
    /// what is left. A footer warning that is not about root access survives.
    private func reloadStoredRoots(vaultBindingChanged: Bool) {
        let previousRoots = Set(roots.standardizedArchivePaths)
        let stashedWarning = footer.warning
        loadRootsFromSettings()
        if archiveAccessFailure == nil {
            resolveFooterWarning(.rootAccess)
        }
        vault.refreshProjectVaultPresentationContext()
        let loadedRoots = Set(roots.standardizedArchivePaths)
        if loadedRoots == previousRoots {
            applyCatalogEdit(.reproject)
        } else if !vaultBindingChanged, previousRoots.isSubset(of: loadedRoots) {
            restartArchiveRootWatching()
            setStatusMessage("Scanning archive...")
            Task { await scanInBackground() }
        } else {
            let failure = archiveAccessFailure
            clearRootBoundArchiveState(statusMessage: rootChangeStatus(vaultBindingChanged: vaultBindingChanged))
            if let failure {
                recordPersistenceWarning(.rootAccess(rootName: failure.displayName))
            } else if let stashedWarning, stashedWarning.kind != .rootAccess {
                recordPersistenceWarning(stashedWarning)
            }
            restartArchiveRootWatching()
            if !roots.isEmpty {
                Task { await scanInBackground() }
            }
        }
        if vaultBindingChanged {
            Task { await vault.recoverProjectVaultAndRefresh() }
        }
    }

    private func rootChangeStatus(vaultBindingChanged: Bool) -> String? {
        switch (vaultBindingChanged, roots.isEmpty) {
        case (true, true): "Project Vault settings updated. Add an Active Projects root to scan."
        case (true, false): "Project Vault settings updated. Scanning Active Projects…"
        case (false, true): nil
        case (false, false): "Scanning archive..."
        }
    }
}

// MARK: - Scan host (results from `ArchiveScanOrchestrator`)

extension ArchiveLibraryStore {
    func applyCatalogScanUpdate(_ update: ArchiveCatalogCoordinator.CatalogScanApplyResult, roots: [URL]) {
        // Skipped entries feed the browse list (skipped search matches), so a scan that
        // changes only them still recomputes it.
        let skippedEntriesUnchanged = update.diagnostics.skippedEntries == (scanDiagnostics?.skippedEntries ?? [])
        scanDiagnostics = update.diagnostics
        setBackgroundStatusMessage(update.statusMessage)
        // P0 data-loss fix: scan applies never write song metadata. Per-song edits
        // persist single rows via commitSongMetadataUpdate/createNewSong; the former
        // whole-catalog scan-time upsert overwrote stored titles/notes/status whenever
        // the metadata load failed, and blocked the main actor on a full-table write.
        // Any load degradation arrives as update.persistenceWarning instead; it is
        // recorded before the repair-state sync, as before.
        if let warning = update.persistenceWarning {
            recordPersistenceWarning(warning)
        }
        // A rescan that finds nothing new keeps the held catalog (no second copy of
        // every song) and an empty change: the browse list is not projected again,
        // unless the skipped entries changed.
        let change = applyCatalogEdit(.rescan(update.songs))
        if change.isEmpty, !skippedEntriesUnchanged {
            refreshAfterCatalogChange()
        }
        // NMH-042: announce only full scans (announceCompletion), not every
        // incremental filesystem apply. Failures stay on statusMessage (NMH-049).
        if update.announceCompletion {
            HubAccessibilityAnnouncer.announce(HubAccessibilityCopy.scanComplete)
        }
        Task { await vault.refreshProjectVaultSnapshots() }
    }

    func applyScanFailure(_ error: Error) {
        // NMH-049: nearby card shows the recovery body; the footer keeps the technical line.
        scanDiagnostics = nil
        scanError = ArchiveOpenErrorCopy.scanBody
        setBackgroundStatusMessage("Scan failed: \(error.localizedDescription)")
        // The catalog stays; the cleared diagnostics change the browse list's skipped entries.
        refreshAfterCatalogChange()
        diagnostics.log(.error, statusMessage ?? "scan failed")
    }
}

// MARK: - Page intents that cross owners
//
// `ArchivePageModel` owns the page, the selection and their rules. These intents
// also reach the song analysis, the preview session, the browse list or the
// catalog, so they live with the composition.

extension ArchiveLibraryStore {
    func selectSong(_ song: Song) {
        applySongSelection(song)
        songAnalysis.refreshMixdown(for: song)
    }

    /// Return / Enter activate: board goes to fullscreen detail; list keeps list mode.
    func openSelectedSongDetail() {
        guard let song = page.selectedSong else { return }
        openSongDetail(song)
    }

    func openSongDetail(_ song: Song) {
        selectSong(song)
        page.openDetail()
    }

    /// Arrow keys move the highlight only. They must not open detail or start preview.
    func moveSongSelection(_ direction: ArchiveSongMoveDirection) {
        guard let next = page.keyboardMoveTarget(direction, in: browse.filteredSongs, isSearching: browse.isSearching),
              next.id != page.selectedSong?.id else { return }
        switch page.viewMode {
        case .list:
            applySongSelection(next)
            songAnalysis.refreshMixdown(for: next)
        case .board:
            selectSongOnBoard(next)
        case .boardDetail:
            break
        }
    }

    /// Board selection arms the paused player without interrupting active audio.
    func selectSongOnBoard(_ song: Song) {
        guard page.selectedSong?.id != song.id else { return }
        applySongSelection(song)
    }

    private func applySongSelection(_ song: Song) {
        // High-signal selection telemetry: shelf is a fixed enum (safe), song
        // identity is a filesystem path (Song.id == folder path) so it is
        // never logged — only the event itself.
        if page.selectedSong?.id != song.id {
            diagnostics.scoped(to: .archive).log(.info, "Archive song selection changed (shelf=\(browse.selectedShelf.rawValue))")
        }
        page.select(song)
    }

    /// Back to the board from its detail, keeping the selection.
    func showBoard() {
        page.showBoard()
    }

    /// Board ⇄ list, keeping the selection.
    func setBrowseLayout(list: Bool) {
        page.setBrowseLayout(list: list)
    }

    /// Keeps the selection in sync with the live catalog and current browse results.
    /// - Clears selection when the song disappeared from the catalog.
    /// - Refreshes the snapshot after scan/metadata so detail never shows stale CPR/previews.
    /// - Clears selection when the song is filtered out of the current browse list.
    func reconcileSelectedSong(requireVisibleInFilteredList: Bool = true) {
        guard let current = page.selectedSong else { return }
        guard let fresh = songs.song(withID: current.id) else {
            clearSelection(stopPlayback: previewSession.songID == current.id)
            return
        }
        if requireVisibleInFilteredList, browse.filteredSongs.index(ofSongWithID: fresh.id) == nil {
            clearSelection(stopPlayback: false)
            return
        }
        page.refreshSelection(to: fresh)
    }

    func clearSelection(stopPlayback: Bool) {
        if stopPlayback {
            previewSession.clear()
        }
        page.clearSelection()
    }

    /// The shell's back/forward put the archive on a recorded route.
    func restoreNavigationRoute(_ route: String?) {
        page.restore(route: route, song: { id in songs.first(where: { $0.id == id }) })
    }

    /// Every write of the selection reaches the preview session; a new song
    /// dismisses the nearby open error (NMH-049), without an extra publish when
    /// there is none.
    func selectionDidChange(previousSongID: String?) {
        synchronizePreviewSelection()
        if previousSongID != page.selectedSong?.id {
            fileAccess.dismissOpenError()
        }
    }
}

// MARK: - Auditioning a song's preview

extension ArchiveLibraryStore {
    func audition(_ song: Song, candidate: PreviewCandidate? = nil) {
        previewSession.audition(song: song, candidate: candidate) { [weak self] in
            guard let self, let current = self.songs.first(where: { $0.id == song.id }) else { return }
            self.selectSong(current)
            self.page.showBoardDetail()
        }
    }
}

// MARK: - Collaborator intents that cross owners
//
// `ArchiveAddressBookModel` owns the address book and a staged removal.
// Confirming a removal also edits song metadata, so it lives with the composition.

extension ArchiveLibraryStore {
    /// NMH-090: unassign the collaborator from every song it can leave, then
    /// delete the address-book row. Song metadata besides the id list is kept.
    /// Music files are untouched.
    ///
    /// The row is deleted only after safe unassignment is confirmed. Every
    /// affected song is preflighted through the real edit gates (Project Vault
    /// transfer blocks via `blocksGenericProjectVaultFileActions`, corrupt /
    /// degraded metadata rows via `catalog.metadataEditBlockWarning`) before
    /// any write: deleting first would leave dangling IDs on songs that
    /// refuse the unassign. Unassigned values are built with the existing
    /// metadata-editor merge semantics and persisted once via
    /// `catalog.persistUserMetadata(for:)`; ANY non-nil persist warning keeps
    /// the row, keeps every affected song's live and stored assignments, and
    /// surfaces the warning. Only a nil persist outcome replaces live songs,
    /// schedules the index, and deletes the row. No stale-metadata rollback
    /// runs, and no warning-string comparison is used as a success signal.
    func confirmRemoveCollaborator() {
        guard let pending = addressBook.pendingCollaboratorRemoval else { return }
        guard addressBook.canWrite else {
            addressBook.cancelRemoval()
            return
        }
        let affected = songs.filter { $0.collaboratorIDs.contains(pending.id) }
        for song in affected {
            if vault.blocksGenericProjectVaultFileActions(for: song) {
                addressBook.cancelRemoval()
                recordPersistenceWarning(
                    vault.projectOpenBlockReason(for: song)
                        ?? "This collaborator could not be removed because a Project Vault transfer owns one of its songs. Nothing was changed."
                )
                return
            }
            if let blockWarning = catalog.metadataEditBlockWarning(for: song.id) {
                addressBook.cancelRemoval()
                recordPersistenceWarning(blockWarning)
                return
            }
        }
        // Authoritative stored-metadata check before ANY write. Live `songs`
        // only cover loaded roots: a stored row for a root that is not in
        // this catalog can still reference the pending ID, and deleting the
        // row first would leave that stored ID dangling (a later scan keeps
        // a dead ID that the next assignment edit writes back). If any
        // stored row references the pending ID outside the preflighted live
        // affected set, retain the row and every assignment with actionable
        // copy. A throwing load or any corrupt/unreadable rows fail closed
        // the same way. No default metadata is invented and no unknown row
        // is rewritten. A nil store keeps the existing ephemeral contract
        // (in-memory only) with no destructive guess.
        if let metadataStore = catalog.songMetadataStore {
            let stored: [String: SongUserMetadata]
            do {
                let report = try metadataStore.loadAllWithReport()
                guard report.corruptSongIDs.isEmpty else {
                    addressBook.cancelRemoval()
                    recordPersistenceWarning(
                        "This collaborator could not be removed because some stored project details could not be read. Nothing was changed."
                    )
                    return
                }
                stored = report.metadata
            } catch {
                addressBook.cancelRemoval()
                recordPersistenceWarning(
                    "This collaborator could not be removed because stored project details could not be read. Nothing was changed."
                )
                return
            }
            let liveAffectedIDs = Set(affected.map(\.id))
            let hasOutsideReference = stored.values.contains {
                $0.collaboratorIDs.contains(pending.id) && !liveAffectedIDs.contains($0.songID)
            }
            if hasOutsideReference {
                addressBook.cancelRemoval()
                recordPersistenceWarning(
                    "This collaborator could not be removed because some projects that use it are not loaded. Load those projects first, then try again. Nothing was changed."
                )
                return
            }
        }
        // Build the confirmed unassigned values without writing yet, using the
        // same merge semantics as ordinary metadata edits so unrelated
        // metadata (titles, notes, status) is preserved.
        var updatedSongs: [Song] = []
        updatedSongs.reserveCapacity(affected.count)
        for song in affected {
            let filtered = song.collaboratorIDs.filter { $0 != pending.id }
            guard let merged = ArchiveSongMetadataEditor.mergedSongAfterEdit(
                for: song,
                in: songs,
                collaborators: collaborators,
                mutate: { metadata, _ in
                    metadata.collaboratorIDs = filtered
                }
            ) else { continue }
            updatedSongs.append(merged)
        }
        // Explicit persistence outcome: a single batch write. ANY non-nil
        // warning (ordinary storage failure, corrupt-row backstop, or a block
        // that appeared after preflight) retains the row and leaves live songs
        // untouched, so repeated identical warnings can never read as success.
        // The batch may be atomic in SQLite; the retained row also protects
        // the address-book store from partial-write divergence.
        if !updatedSongs.isEmpty {
            if let warning = catalog.persistUserMetadata(for: updatedSongs) {
                addressBook.cancelRemoval()
                recordPersistenceWarning(warning)
                metadata.syncRepairState()
                return
            }
        }
        // One edit for all songs: one browse recompute, not one per song.
        applyCatalogEdit(.replace(updatedSongs))
        if !updatedSongs.isEmpty {
            metadata.scheduleDebouncedIndexPersist()
        }
        do {
            try addressBook.deletePendingCollaborator()
        } catch {
            diagnostics.log(.error, "Collaborator remove failed: \(error)")
            // The batch persist already succeeded, so live and stored
            // assignments are removed while the address-book row remains.
            // Surface both facts with a retryable warning: no stale rollback
            // and never a diagnostics-only error.
            recordPersistenceWarning(
                "The collaborator was unassigned from its songs, but the address-book entry could not be deleted: \(error.localizedDescription). You can try deleting it again."
            )
        }
    }
}

// MARK: - Metadata intents that cross owners
//
// `ArchiveMetadataController` owns mutation, gate and persistence ordering,
// notes/status undo, repair IDs and delayed index persistence; callers reach it
// as `metadata`. These intents also reach the song analysis, the preview
// caches, the selection, the catalog or the Vault, so they stay here. This
// store is the controller's library (`ArchiveMetadataLibrary`); the Vault
// owner is its Vault peer.

extension ArchiveLibraryStore: ArchiveMetadataLibrary {
    var lastScanDate: Date? { scanDiagnostics?.scannedAt }

    func replaceEditedSong(_ song: Song) {
        applyCatalogEdit(.replace([song]))
    }

    // MARK: - Retained preview / CPR / hidden integration

    func setManualMainPreview(for song: Song, candidateID: String) {
        guard songs.first(where: { $0.id == song.id })?.previewCandidates.contains(where: { $0.id == candidateID }) == true else {
            return
        }
        songAnalysis.invalidateMixdown(for: song.id)
        if let path = songs.first(where: { $0.id == song.id })?
            .previewCandidates.first(where: { $0.id == candidateID })?.filePath {
            ArchivePreviewPlayer.invalidateMetadataCaches(for: path)
        }
        _ = metadata.applyMetadataMerge(for: song) { metadata, _ in
            metadata.previewSelectionMode = .manual
            metadata.manualMainPreviewID = candidateID
        }
        if let updated = songs.first(where: { $0.id == song.id }) {
            songAnalysis.refreshMixdown(for: updated)
        }
    }

    func revertPreviewToAuto(for song: Song) {
        songAnalysis.invalidateMixdown(for: song.id)
        _ = metadata.applyMetadataMerge(for: song, rankingRefresh: .previewAuto) { metadata, scanned in
            metadata.previewSelectionMode = .auto
            metadata.manualMainPreviewID = nil
            scanned.previewSelectionMode = .auto
        }
        if let updated = songs.first(where: { $0.id == song.id }) {
            songAnalysis.refreshMixdown(for: updated)
        }
    }

    func ignorePreviewCandidate(for song: Song, candidateID: String) {
        _ = metadata.applyMetadataMerge(for: song) { metadata, scanned in
            if !metadata.ignoredPreviewCandidateIDs.contains(candidateID) {
                metadata.ignoredPreviewCandidateIDs.append(candidateID)
            }
            if metadata.manualMainPreviewID == candidateID {
                metadata.previewSelectionMode = .auto
                metadata.manualMainPreviewID = nil
            }
            if scanned.mainPreviewCandidateID == candidateID {
                scanned.previewSelectionMode = .auto
            }
        }
    }

    func setManualMainCPR(for song: Song, versionID: String) {
        guard songs.first(where: { $0.id == song.id })?.visibleProjectVersions.contains(where: { $0.id == versionID }) == true else {
            return
        }
        _ = metadata.applyMetadataMerge(for: song) { metadata, _ in
            metadata.cprSelectionMode = .manual
            metadata.manualMainCPRID = versionID
        }
    }

    func revertCPRToAuto(for song: Song) {
        _ = metadata.applyMetadataMerge(for: song, rankingRefresh: .cprAuto) { metadata, scanned in
            metadata.cprSelectionMode = .auto
            metadata.manualMainCPRID = nil
            scanned.cprSelectionMode = .auto
            scanned.manualMainCPRID = nil
        }
    }

    func ignoreCPRVersion(for song: Song, versionID: String) {
        _ = metadata.applyMetadataMerge(for: song) { metadata, _ in
            if !metadata.ignoredCPRVersionIDs.contains(versionID) {
                metadata.ignoredCPRVersionIDs.append(versionID)
            }
            if metadata.manualMainCPRID == versionID {
                metadata.cprSelectionMode = .auto
                metadata.manualMainCPRID = nil
            }
        }
    }

    func unignoreCPRVersion(for song: Song, versionID: String) {
        _ = metadata.applyMetadataMerge(for: song) { metadata, _ in
            metadata.ignoredCPRVersionIDs.removeAll { $0 == versionID }
        }
    }

    func setSongHidden(_ song: Song, hidden: Bool) {
        _ = metadata.applyMetadataMerge(for: song) { metadata, _ in
            metadata.isIgnored = hidden
        }
        if hidden, page.selectedSong?.id == song.id {
            clearSelection(stopPlayback: previewSession.songID == song.id)
        }
    }

    // MARK: - Retained user-created folder operation

    func createNewSong(request: NewSongRequest) throws -> Song {
        var created = try NewSongFolderCreator.create(request: request, protectedRoots: try writeProtectedRoots())
        // D3: this merge adds one song and never replaces the catalog, so a
        // failed read must not pause every song's edits — only the new one's.
        let newSongMerge = catalog.mergeUserMetadataForNewSong(created, collaborators: collaborators)
        created = newSongMerge.song
        if let warning = newSongMerge.warning {
            // Stored details for this path are unknown: never write defaults over them.
            recordPersistenceWarning(warning)
        } else if let warning = catalog.persistUserMetadata(for: [created]) {
            recordPersistenceWarning(warning)
        }
        // One catalog write; its repair-state sync runs after the metadata save above.
        applyCatalogEdit(.add(created))
        selectSong(created)
        if created.effectiveLatestCPR != nil {
            // The song exists on disk and in the catalog now. A failed open is
            // reported by openLatestCPR (status line and openError) and must not
            // make the caller treat the creation as failed.
            do {
                try fileAccess.openLatestCPR(for: created)
            } catch {
                diagnostics.scoped(to: .archive).log(.error, "Created song, but opening its project failed")
            }
        } else {
            setStatusMessage(
                "Created draft \(created.originalFolderName). No project file (.cpr or .als) yet; folder is ready at \(created.folderPath.path)."
            )
        }
        return created
    }
}

/// What a change of the stored settings means for the archive.
enum ArchiveStoredSettingsChange: Equatable {
    /// Nothing the archive follows changed, or settings are unreadable.
    case none
    /// A Keep Local pin or another Vault choice: the cards change, the roots do not.
    case vaultChoices
    /// The stored roots or the Vault binding changed: load the roots again.
    case roots(vaultBindingChanged: Bool)
}

/// New Song refuses to write when the write
/// guard cannot read settings, matching the recorder's refusal.
enum ArchiveWriteGuardError: LocalizedError, Equatable {
    case settingsUnreadable

    var errorDescription: String? {
        switch self {
        case .settingsUnreadable:
            return "Settings couldn't be read, so nothing was written. Repair them in Settings, then try again."
        }
    }
}

/// What the archive follows in stored settings: the roots it loads and the
/// Vault settings its cards show.
struct ArchiveFollowedSettings: Equatable {
    let musicRoots: [StoredMusicRoot]
    let vault: VaultSettings

    init(_ settings: AppSettings) {
        musicRoots = settings.musicRoots
        vault = settings.vault
    }

    /// The stored roots or the Vault binding changed, so the loaded roots may change.
    func rootsDiffer(from other: Self) -> Bool {
        musicRoots != other.musicRoots || vaultBindingDiffers(from: other)
    }

    /// The Vault switch or the roots it is bound to changed.
    func vaultBindingDiffers(from other: Self) -> Bool {
        vault.isEnabled != other.vault.isEnabled
            || vault.activeRootID != other.vault.activeRootID
            || vault.archiveRootID != other.vault.archiveRootID
    }
}

// MARK: - What the browse list and file access read

extension ArchiveLibraryStore: ArchiveBrowseLibrary, ArchiveFileAccessLibrary {
    var skippedScanEntries: [SkippedScanEntry] { scanDiagnostics?.skippedEntries ?? [] }

    func browseDidApplyResults() {
        reconcileSelectedSong(requireVisibleInFilteredList: true)
    }

    var displayedOutputFolder: URL { appSettings.settings.outputFolder.url }

    func isVaultBlocked(_ song: Song) -> Bool {
        vault.blocksGenericProjectVaultFileActions(for: song)
    }

    func vaultBlockReason(for song: Song) -> String? {
        vault.projectOpenBlockReason(for: song)
    }
}

/// Seeds a first archive root for local development when settings are empty.
enum ArchiveDefaultRootPolicy {
    /// Optional bootstrap root when the user has explicitly provided one for this run.
    static func bootstrapRoot(
        fileManager: FileManager = .default,
        runtime: MusicHubRuntimeEnvironment = .current
    ) -> URL? {
        if let url = runtime.devArchiveRootURL?.standardizedFileURL,
           fileManager.directoryExists(at: url) {
            return url
        }
        return nil
    }
}

private extension FileManager {
    func directoryExists(at url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

enum ArchiveRootDisplayPolicy {
    static func storedRoots(from roots: [URL]) -> [URL] {
        var seen: Set<String> = []
        return roots.compactMap { root in
            let canonical = root.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
            return seen.insert(canonical.path).inserted ? canonical : nil
        }
    }

    static func displayPath(_ url: URL, homeDirectory: String = NSHomeDirectory()) -> String {
        HumanFriendlyPath.archiveRootSubtitle(url, homeDirectory: homeDirectory)
    }
}
