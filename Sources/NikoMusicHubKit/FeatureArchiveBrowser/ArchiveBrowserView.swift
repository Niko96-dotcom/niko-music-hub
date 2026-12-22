import AppKit
import CoreGraphics
import NikoMusicCore
import SwiftUI

/// The archive pane: its keys over its page.
///
/// The keys live here, above the page, because this view observes nothing. SwiftUI hands `onKeyPress` actions
/// to every hosting view below them, the board's lanes and their rows included, and an action made anew counts
/// as a change. On the page, which redraws on each publish of the view model, every redraw made all lanes and
/// rows update and lay out again. With 10,000 songs a redraw took 24–26 ms; with the keys here, and the page's
/// Song menu value equal while it shows the same state (`ArchiveSongFocusedActions`), about 2 ms
/// (`ArchivePaneRedrawTests`). The actions are made again only when the
/// keyboard focus or the active-tool flag changes, and they read the archive when a key comes.
public struct ArchiveBrowserView: View {
    private let context: ToolContext
    /// Not observed: see above. The actions read it when they run.
    private let viewModel: ArchiveLibraryStore
    /// False while another tool is shown; the shell keeps this pane mounted.
    @Environment(\.hubToolIsActive) private var isActiveTool
    @FocusState private var keyboardFocus: ArchiveKeyboardFocus?

    public init(context: ToolContext, viewModel: ArchiveLibraryStore) {
        self.context = context
        self.viewModel = viewModel
    }

    public var body: some View {
        ArchiveBrowserPage(context: context, viewModel: viewModel, keyboardFocus: $keyboardFocus)
            // Each key decides at once and changes the archive after the view update (design contract §4).
            .onKeyPress(.upArrow) {
                guard isActiveTool, allowsSongShortcuts else { return .ignored }
                return .handledAfterViewUpdate { viewModel.moveSongSelection(.up) }
            }
            .onKeyPress(.downArrow) {
                guard isActiveTool, allowsSongShortcuts else { return .ignored }
                return .handledAfterViewUpdate { viewModel.moveSongSelection(.down) }
            }
            .onKeyPress(.return) {
                guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
                return .handledAfterViewUpdate { viewModel.openSelectedSongDetail() }
            }
            .onKeyPress("p") {
                guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
                return .handledAfterViewUpdate { songActions.openPreview() }
            }
            .onKeyPress("o") {
                guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
                return .handledAfterViewUpdate { songActions.openProject() }
            }
            .onKeyPress("f") {
                guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
                return .handledAfterViewUpdate { songActions.revealInFinder() }
            }
            .onKeyPress("d") {
                guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
                return .handledAfterViewUpdate { songActions.showVersions() }
            }
            .onKeyPress(.escape) {
                guard isActiveTool else { return .ignored }
                if keyboardFocus == .search {
                    if viewModel.browse.searchQuery.isEmpty {
                        return .handledAfterViewUpdate { keyboardFocus = .archive }
                    }
                    return .handledAfterViewUpdate {
                        viewModel.browse.clearSearch()
                        keyboardFocus = .search
                    }
                }
                if viewModel.vault.dialogs.pendingStopTransferConfirmation {
                    return .ignored
                }
                if viewModel.vault.operations.activeOperation != nil {
                    return .handledAfterViewUpdate { viewModel.vault.requestStopActiveProjectVaultTransfer() }
                }
                if viewModel.isScanning {
                    return .handledAfterViewUpdate { viewModel.cancelScan() }
                }
                switch viewModel.page.viewMode {
                case .boardDetail:
                    return .handledAfterViewUpdate { viewModel.showBoard() }
                case .board, .list:
                    return .ignored
                }
            }
            .onKeyPress(.space) {
                guard isActiveTool else { return .ignored }
                return ArchiveShortcutFocusPolicy.handleSpaceKey(
                    archiveFocused: keyboardFocus == .archive,
                    in: NSApp?.keyWindow,
                    playPause: songActions.playPauseChange()
                )
            }
    }

    private var allowsSongShortcuts: Bool {
        ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: keyboardFocus == .archive)
    }

    private var songActions: ArchiveSelectedSongActions {
        ArchiveSelectedSongActions(viewModel: viewModel)
    }
}

/// What the song shortcuts do to the selected song. The pane's keys (`ArchiveBrowserView`) and the Song menu
/// (`ArchiveBrowserPage`) run the same actions; each reads the selection when it runs.
@MainActor
private struct ArchiveSelectedSongActions {
    let viewModel: ArchiveLibraryStore

    func openPreview() {
        guard let song = viewModel.page.selectedSong else { return }
        try? viewModel.fileAccess.openMainPreview(for: song)
    }

    func openProject() {
        guard let song = viewModel.page.selectedSong else { return }
        do {
            try viewModel.fileAccess.openLatestCPR(for: song)
        } catch {
            // openError already set inside openLatestCPR
        }
    }

    func revealInFinder() {
        guard let song = viewModel.page.selectedSong else { return }
        viewModel.fileAccess.revealInFinder(url: viewModel.fileAccess.preferredRevealURL(for: song))
    }

    func showVersions() {
        guard viewModel.page.selectedSong != nil else { return }
        viewModel.page.showVersions()
    }

    /// What Space or the Song menu's Play/Pause does to the preview, or nil when there is nothing to play.
    func playPauseChange() -> (@MainActor () -> Void)? {
        let session = viewModel.previewSession
        switch ArchiveSpacePreviewAction.resolve(
            selectedSongID: viewModel.page.selectedSong?.id,
            loadedSongID: session.songID,
            hasLoadedPreview: session.preview != nil
        ) {
        case .auditionSelected:
            guard let song = viewModel.page.selectedSong else { return nil }
            return { viewModel.audition(song) }
        case .toggleLoaded:
            return { session.toggle() }
        case .none:
            return nil
        }
    }
}

/// Observes the Project Vault's parts for a view that reads Vault state: the
/// Vault owner's answers (cards, queue messages, gates) read all three.
@MainActor
struct ArchiveVaultObserver: DynamicProperty {
    @ObservedObject private var observation: ArchiveVaultObservation
    @ObservedObject private var operations: ProjectVaultOperationCoordinator
    @ObservedObject private var dialogs: ArchiveVaultDialogsModel

    init(_ vault: ArchiveVaultController) {
        _observation = ObservedObject(wrappedValue: vault.observation)
        _operations = ObservedObject(wrappedValue: vault.operations)
        _dialogs = ObservedObject(wrappedValue: vault.dialogs)
    }
}

/// The archive pane's page: everything but the keys. It observes the owners it reads and redraws on their publishes.
private struct ArchiveBrowserPage: View {
    @ObservedObject var viewModel: ArchiveLibraryStore
    @ObservedObject private var pageModel: ArchivePageModel
    @ObservedObject private var browse: ArchiveBrowseModel
    @ObservedObject private var fileAccess: ArchiveFileAccessModel
    @ObservedObject private var metadata: ArchiveMetadataController
    private var vaultObserver: ArchiveVaultObserver
    @ObservedObject private var previewSession: ArchivePreviewSession
    @ObservedObject private var previewPlayer: ArchivePreviewPlayer
    /// False while another tool is shown; the shell keeps this pane mounted.
    @Environment(\.hubToolIsActive) private var isActiveTool
    @State private var showNewSongSheet = false
    /// Owned by `ArchiveBrowserView`, whose keys read and move it.
    @FocusState.Binding private var keyboardFocus: ArchiveKeyboardFocus?
    /// Page-level state survives layout changes. The board's bounded card pool
    /// also stays mounted during a detail visit, while the list rebuilds
    /// its subtree: disclosure flags and the column projection live here.
    @StateObject private var sidebarUI = ArchiveSidebarUIState()
    @StateObject private var boardProjectionCache: ArchiveBoardProjectionCache
    /// Find's request for the search field waits here (`archiveSearchFocusPending`) until this pane takes it.
    private let router: QuickAccessRouter
    /// The list column (with its search field) is mounted: a narrow window shows the list or the detail.
    @State private var listColumnShown = false
    /// The pane's own focus has landed once since it was built; until then a field cannot take the keyboard.
    @State private var paneFocusLanded = false

    init(context: ToolContext, viewModel: ArchiveLibraryStore, keyboardFocus: FocusState<ArchiveKeyboardFocus?>.Binding) {
        self.viewModel = viewModel
        self._keyboardFocus = keyboardFocus
        self.router = context.router
        self._pageModel = ObservedObject(wrappedValue: viewModel.page)
        self._browse = ObservedObject(wrappedValue: viewModel.browse)
        self._fileAccess = ObservedObject(wrappedValue: viewModel.fileAccess)
        self._metadata = ObservedObject(wrappedValue: viewModel.metadata)
        self.vaultObserver = ArchiveVaultObserver(viewModel.vault)
        self._previewSession = ObservedObject(wrappedValue: viewModel.previewSession)
        self._previewPlayer = ObservedObject(wrappedValue: viewModel.previewSession.player)
        _boardProjectionCache = StateObject(
            wrappedValue: ArchiveBoardProjectionCache(
                songs: viewModel.browse.filteredSongs, preservingOrder: viewModel.browse.isSearching,
                version: viewModel.browse.listVersion
            )
        )
    }

    var body: some View {
        decidingPendingFind(page)
    }

    /// The other page changes and the archive's load, for a pending Find (`decidePendingFind()`).
    private func decidingPendingFind(_ content: some View) -> some View {
        content
            .onChange(of: viewModel.page.listShowsDetail) { _, _ in
                dropPendingFind()
            }
            .onChange(of: viewModel.page.selectedSong?.id) { _, _ in
                dropPendingFind()
            }
            // A Find that waits for the load is decided when the load moves on.
            .onChange(of: archiveLoad) { old, new in
                if old.isScanning, !new.isScanning, new.hasNoSongs {
                    dropPendingFind() // the scan ended (done, failed or cancelled) without songs
                } else {
                    decidePendingFind()
                }
            }
            // Find while this pane is already the visible tool.
            .onReceive(router.archiveSearchFocusRequests) { _ in
                decidePendingFind()
            }
    }

    private var page: some View {
        VStack(spacing: 0) {
            if viewModel.scanError != nil {
                scanFailureCard
            }
            if viewModel.showsInlineArchiveAccessRecovery, let failure = viewModel.archiveAccessFailure {
                inlineArchiveAccessRecovery(failure)
            }
        GeometryReader { proxy in
            let listWidth = ArchiveBrowserLayout.listWidth(totalWidth: proxy.size.width)
            let compactList = ArchiveBrowserLayout.isCompactList(listWidth)

            ZStack {
                switch viewModel.page.viewMode {
                case .board, .boardDetail:
                    // Keep the board's bounded native row pool across a detail
                    // visit. Visibility, hit testing and accessibility follow
                    // the route; lanes reset their scroll when detail opens.
                    let showsBoard = viewModel.page.showsBoardPage
                    ZStack {
                        ArchiveBoardView(
                            viewModel: viewModel,
                            projectionCache: boardProjectionCache,
                            onChooseRoot: chooseRoot,
                            keyboardFocus: $keyboardFocus
                        )
                            .padding(.horizontal, HubToolLayout.horizontalPadding)
                            .padding(.top, HubToolLayout.topPadding)
                            .padding(.bottom, HubToolLayout.bottomPadding)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .opacity(showsBoard ? 1 : 0)
                            .allowsHitTesting(showsBoard)
                            .accessibilityHidden(!showsBoard)
                        if !showsBoard { boardDetailPage }
                    }
                case .list:
                    // Below the split-view breakpoint the list and the detail pane take
                    // turns owning the full width instead of squeezing side by side.
                    let splitView = proxy.size.width >= ArchiveBrowserLayout.splitViewMinWidth
                    let compactListShowsDetail = viewModel.page.listShowsDetail && viewModel.page.selectedSong != nil
                    HStack(spacing: 0) {
                        if splitView || !compactListShowsDetail {
                            ArchiveSidebarView(
                                viewModel: viewModel,
                                sidebarUI: sidebarUI,
                                compactList: compactList,
                                showNewSongSheet: $showNewSongSheet,
                                onChooseRoot: chooseRoot,
                                keyboardFocus: $keyboardFocus
                            )
                            .frame(width: splitView ? listWidth : proxy.size.width)
                            .onAppear { listColumnShown = true }
                            .onDisappear { listColumnShown = false }
                        }
                        if splitView { Divider().opacity(0.35) }
                        if splitView || compactListShowsDetail {
                            VStack(alignment: .leading, spacing: 0) {
                                if !splitView {
                                    Button("Back to Songs") {
                                        viewModel.clearSelection(stopPlayback: false)
                                    }
                                        .buttonStyle(.plain)
                                        .help("Back to the song list")
                                        .padding(20)
                                }
                                detailPane
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                    .background(Color.clear)
                                    .clipped()
                            }
                        }
                    }
                    .background(Color.clear)
                }

                if viewModel.showsArchiveAccessRecovery, let failure = viewModel.archiveAccessFailure {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                    ArchiveAccessRecoveryView(
                        failure: failure,
                        onChooseFolder: chooseRoot,
                        onGrantAccess: grantArchiveAccess
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if viewModel.fileAccess.openError != nil {
                    openFailureStrip
                }
                if !viewModel.metadata.repairSongIDs.isEmpty {
                    // Every blocked song, one click — board users may never open the detail pane.
                    SongMetadataRepairNotice(viewModel: viewModel, scope: .all)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, HubToolLayout.horizontalPadding)
                        .padding(.vertical, HubDesignSystem.Spacing.inlineGap)
                        .background(.bar)
                }
            if viewModel.browse.searchResultCountText != nil || viewModel.statusMessage?.isEmpty == false {
                HStack {
                    if let count = viewModel.browse.searchResultCountText {
                        Text(count)
                        Spacer()
                    }
                    if let message = viewModel.statusMessage, !message.isEmpty {
                        Text(message)
                    }
                }
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, HubToolLayout.horizontalPadding)
                    .padding(.vertical, HubDesignSystem.Spacing.inlineGap)
                    .background(.bar)
            }
            }
        }
        // NMH-006 Accept: full keyboard focus (Space/arrows). Option-arrows pass through
        // the arrow monitor (modifier filter) to Song menu skip (NMH-034).
        .focusable(true)
        // The pane owns focus for shortcuts, but AppKit's system-blue ring around
        // the whole tool is not wanted; the quiet ring below is the HIG affordance.
        .focusEffectDisabled()
        .focused($keyboardFocus, equals: .archive)
        // Song menu state is a scene value scoped to this pane being the
        // visible tool: with another tool showing (pane mounted but hidden) the
        // menu must not act on the archive selection. Unmodified letter
        // shortcuts stay gated by `allowsUnmodifiedShortcuts` inside.
        .focusedSceneValue(\.archiveSongActions, isActiveTool ? archiveSongFocusedActions : nil)
        // Native Edit → Undo/Redo for the non-document main window:
        // EnvironmentValues.undoManager is get-only (nil here), so a zero-size
        // AppKit bridge splices a chain responder into window.nextResponder
        // while this is the active tool. Same active-tool flag as the Song
        // menu; the pane stays mounted while hidden.
        .background(ArchiveWorkflowUndoBridge(viewModel: viewModel, isActive: isActiveTool))
        .overlay {
            // Keyboard-navigation users get the ring (NMH-006/035); a mouse click
            // that lands focus on the pane must not frame the entire board.
            if keyboardFocus == .archive, NSApp.isFullKeyboardAccessEnabled {
                RoundedRectangle(cornerRadius: HubDesignSystem.Radius.panel, style: .continuous)
                    .strokeBorder(HubDesignSystem.Palette.focus, lineWidth: 2)
                    .padding(2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear {
            ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
            keyboardFocus = .archive
            updateArrowKeyMonitor(active: isActiveTool)
            viewModel.vault.presentPendingIdentityReviewsIfNeeded()
        }
        // On the first build a search field cannot take the keyboard until the pane's own
        // focus has landed; that first landing is when a pending Find is decided.
        .onChange(of: keyboardFocus) { _, focus in
            guard !paneFocusLanded, focus != nil else { return }
            paneFocusLanded = true
            decidePendingFind()
        }
        .onDisappear {
            ArchiveShortcutFocusPolicy.removeArchiveArrowKeyMonitor()
        }
        // The pane stays mounted across tool switches, so the app-wide arrow
        // monitor follows the active-tool flag, not appear/disappear. So does the
        // keyboard: the pane gives it up while another tool is shown and takes it
        // back when it is shown again. Shown, it decides a pending Find; hidden, it
        // drops one (another tool came first).
        .onChange(of: isActiveTool) { _, active in
            updateArrowKeyMonitor(active: active)
            if active {
                ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
                keyboardFocus = .archive
            } else {
                keyboardFocus = nil
            }
            if active { decidePendingFind() } else { dropPendingFind() }
        }
        // A page change that does not come from a click (VoiceOver's "Open song
        // detail", the Song menu, Back/Forward) would leave the keyboard where it
        // was: Esc and the song shortcuts would do nothing until a click. Search
        // keeps the keyboard while the person types. A page change also ends a
        // Find that is still waiting: the person did something else first.
        .onChange(of: viewModel.page.viewMode) { _, _ in
            if isActiveTool, keyboardFocus != .search {
                ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
                keyboardFocus = .archive
            }
            dropPendingFind()
        }
        .onMoveCommand(perform: handleArchiveMoveCommand)
        // The pane's keys are on `ArchiveBrowserView`, above this page (see there).
        .sheet(item: restoreRequestBinding) { request in
            ProjectVaultRestoreSheet(request: request, viewModel: viewModel)
                .hubAllowsApplicationQuit()
        }
        .sheet(item: identityReviewBinding) { presentation in
            ProjectIdentityReviewSheet(presentation: presentation, viewModel: viewModel)
                .hubAllowsApplicationQuit()
        }
        .sheet(isPresented: $showNewSongSheet) {
            NewSongSheet(viewModel: viewModel)
                .hubAllowsApplicationQuit()
        }
        .sheet(isPresented: Binding(
            get: { viewModel.needsFirstRunOnboarding },
            set: { _ in /* Skip keeps the archive empty; roots can be added from the board or Settings */ }
        )) {
            ArchiveFirstRunView(onChooseRoot: chooseRoot, onSkip: { viewModel.completeArchiveOnboarding() })
                .hubAllowsApplicationQuit()
                .interactiveDismissDisabled(true)
                // NMH-136: trap VoiceOver in first-run; Esc stays blocked above.
                .accessibilityAddTraits(.isModal)
        }
        .sheet(
            isPresented: Binding(
                get: { viewModel.vault.dialogs.pendingArchiveConfirmation != nil },
                set: { presented in
                    // The single presenter for every archive confirmation
                    // (manual Archive Now + workflow Done choices). Sheet
                    // content buttons do not flip this binding (unlike
                    // `.alert` buttons): they call the confirm/cancel methods
                    // directly, which clear pending and let the getter dismiss.
                    // This setter only runs for system dismiss (Escape). It
                    // cancels only while a pending is still presented, so a
                    // dismiss racing a confirm, an external revoke
                    // (status/root change nils pending and dismisses on its
                    // own), or a replacement capture never cancels the wrong
                    // state before its callback runs.
                    if !presented, viewModel.vault.dialogs.pendingArchiveConfirmation != nil {
                        viewModel.vault.cancelPendingArchive()
                    }
                }
            )
        ) {
            ProjectVaultDoneChoiceSheet(viewModel: viewModel)
                .hubAllowsApplicationQuit()
        }
        .alert(
            CancelCopy.stopTransferTitle,
            isPresented: Binding(
                get: { viewModel.vault.dialogs.pendingStopTransferConfirmation },
                set: { if !$0 { viewModel.vault.keepActiveProjectVaultTransfer() } }
            )
        ) {
            Button(CancelCopy.keepTransferring, role: .cancel) {
                viewModel.vault.keepActiveProjectVaultTransfer()
            }
            .keyboardShortcut(.defaultAction)
            Button(CancelCopy.stopTransfer, role: .destructive) {
                viewModel.vault.confirmStopActiveProjectVaultTransfer()
            }
        } message: {
            Text(CancelCopy.stopTransferMessage)
        }
        .task(id: viewModel.roots.map(\.path).joined(separator: "|")) {
            guard !viewModel.isScanning else { return }
            if viewModel.roots.isEmpty {
                viewModel.clearScanResults()
                return
            }
            // Don't full-rescan every time the Archive tool remounts. Init already loads
            // cache and may start a watcher-backed scan; only scan here when the catalog
            // is still empty (first open / roots just added).
            guard viewModel.songs.isEmpty else { return }
            await viewModel.scan()
        }
    }

    /// Fullscreen detail reached from the board — back returns to the board.
    /// The content column is width-capped and centered so a wide window reads
    /// as one calm reading column instead of content pinned to the left edge.
    /// The restore sheet shows while a restore request waits; a system dismiss closes it.
    private var restoreRequestBinding: Binding<ProjectVaultRestoreRequest?> {
        Binding(
            get: { viewModel.vault.dialogs.projectVaultRestoreRequest },
            set: { if $0 == nil { viewModel.vault.dialogs.closeRestore() } }
        )
    }

    /// The identity review sheet shows while a review waits; a system dismiss cancels it.
    private var identityReviewBinding: Binding<ProjectIdentityReviewPresentation?> {
        Binding(
            get: { viewModel.vault.dialogs.identityReviewPresentation },
            set: { if $0 == nil { viewModel.vault.cancelPresentedIdentityReview() } }
        )
    }

    @ViewBuilder
    private var boardDetailPage: some View {
        if let song = viewModel.page.selectedSong {
            VStack(alignment: .leading, spacing: HubToolLayout.sectionSpacing) {
                HStack {
                    HubLabeledButton(icon: "chevron.backward", label: "Board", style: .ghost,
                        help: "Back to the board (Esc)") { viewModel.showBoard() }
                    Spacer()
                }

                SongDetailView(song: song, viewModel: viewModel)
                    .id(song.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(maxWidth: 1150, alignment: .topLeading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(.horizontal, HubToolLayout.horizontalPadding)
            .padding(.top, HubToolLayout.topPadding)
            .padding(.bottom, HubToolLayout.bottomPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            // Selection vanished (rescan/filter) — fall back to the board.
            ArchiveBoardView(
                viewModel: viewModel,
                projectionCache: boardProjectionCache,
                onChooseRoot: chooseRoot,
                keyboardFocus: $keyboardFocus
            )
                .padding(.horizontal, HubToolLayout.horizontalPadding)
                .padding(.top, HubToolLayout.topPadding)
                .padding(.bottom, HubToolLayout.bottomPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let song = viewModel.page.selectedSong {
            // NOTE: no `.focusable()` wrapper here — a focusable container swallows every
            // click inside the detail pane (buttons, fields, disclosures all go dead).
            SongDetailView(song: song, viewModel: viewModel)
                .id(song.id)
                .padding(.horizontal, HubToolLayout.horizontalPadding)
                .padding(.top, HubToolLayout.topPadding)
                .padding(.bottom, HubToolLayout.bottomPadding)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [HubDesignSystem.Palette.accent.opacity(0.16), HubDesignSystem.Palette.accent.opacity(0)],
                                center: .center,
                                startRadius: 2,
                                endRadius: 58
                            )
                        )
                        .frame(width: 116, height: 116)
                    Image(systemName: "music.note")
                        .font(.system(size: 34, weight: .medium))
                        .foregroundStyle(HubDesignSystem.Palette.accent)
                }
                VStack(spacing: 6) {
                    Text(viewModel.roots.isEmpty ? "Add your archive folder" : "Select a song")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(HubDesignSystem.Palette.textPrimary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    /// The page has a search field: the board page, or the list column of the list layout, which a
    /// narrow window hides behind an open detail. The song detail has none.
    private var pageShowsSearchField: Bool {
        viewModel.page.showsBoardPage || (viewModel.page.isListLayout && listColumnShown)
    }

    /// The archive's load is still on its way: a scan runs, or folders are set and no scan has finished
    /// or failed yet (the cached index or the first scan comes).
    private var archiveIsLoading: Bool {
        let library = viewModel
        return library.isScanning || (!library.roots.isEmpty && library.scanDiagnostics == nil && library.scanError == nil)
    }

    private var archiveLoad: ArchiveLoadState {
        ArchiveLoadState(
            hasNoSongs: viewModel.songs.isEmpty,
            isScanning: viewModel.isScanning,
            scanEnded: viewModel.scanDiagnostics != nil || viewModel.scanError != nil
        )
    }

    /// Find (⌘F, ⌥⌘F, Search Archive…) is decided once, the first moment this pane is the visible
    /// tool and can decide. With an enabled search field on the page it takes the keyboard; on a page
    /// without one (a song detail, the narrow list's detail) the request is dropped, as is one
    /// that finds no songs and no load on its way. It waits only for the pane's first focus after a
    /// build and for a load that is still running; any other event drops it (`dropPendingFind()`).
    private func decidePendingFind() {
        guard isActiveTool, paneFocusLanded, router.archiveSearchFocusPending else { return }
        guard pageShowsSearchField else { return dropPendingFind() }
        if viewModel.songs.isEmpty {
            // The fields are disabled until there are songs: wait only while the load runs.
            if !archiveIsLoading { dropPendingFind() }
            return
        }
        _ = router.consumeArchiveSearchFocus()
        keyboardFocus = .search
    }

    /// The person did something else before Find could be decided, or the wait ended without a field.
    private func dropPendingFind() {
        _ = router.consumeArchiveSearchFocus()
    }

    private var allowsSongShortcuts: Bool {
        ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: keyboardFocus == .archive)
    }

    private var selectedSongAllowsWorkflowMutation: Bool {
        guard let song = viewModel.page.selectedSong else { return false }
        return viewModel.vault.canMutateWorkflowStatus(for: song)
    }

    private func updateArrowKeyMonitor(active: Bool) {
        if active {
            ArchiveShortcutFocusPolicy.installArchiveArrowKeyMonitor { direction in
                viewModel.moveSongSelection(direction)
            }
        } else {
            ArchiveShortcutFocusPolicy.removeArchiveArrowKeyMonitor()
        }
    }

    private var archiveSongFocusedActions: ArchiveSongFocusedActions {
        ArchiveSongFocusedActions(
            archive: ObjectIdentifier(viewModel),
            hasSelectedSong: viewModel.page.selectedSong != nil,
            allowsUnmodifiedShortcuts: allowsSongShortcuts,
            allowsWorkflowMutation: selectedSongAllowsWorkflowMutation,
            isPreviewPlaying: previewSession.isPlaying && previewSession.songID == viewModel.page.selectedSong?.id,
            canSkipPreview: previewSession.preview != nil && previewPlayer.duration > 0 && ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true),
            playPausePreview: { songActions.playPauseChange()?() },
            newSongDraft: { showNewSongSheet = true },
            openPreview: songActions.openPreview,
            openProject: songActions.openProject,
            revealInFinder: songActions.revealInFinder,
            showVersions: songActions.showVersions,
            applyWorkflowStatus: performApplyWorkflowStatus,
            skipPreviewBack: {
                guard let url = previewSession.preview?.filePath else { return }
                previewPlayer.seekRelative(-5, url: url)
            },
            skipPreviewForward: {
                guard let url = previewSession.preview?.filePath else { return }
                previewPlayer.seekRelative(5, url: url)
            }
        )
    }

    /// NMH-049: nearby scan failure with recovery. Inline card (no `AppErrorCategory`
    /// archive case exists, so `StandardErrorCard` with `.helperTool` would mis-tag it).
    /// The footer `statusMessage` keeps the technical `Scan failed: …` line as a log.
    private var scanFailureCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(ArchiveOpenErrorCopy.scanTitle)
                .font(HubDesignSystem.Typography.bodySmall().weight(.semibold))
                .foregroundStyle(HubDesignSystem.Palette.textPrimary)
            Text(viewModel.scanError ?? ArchiveOpenErrorCopy.scanBody)
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            HubLabeledButton(
                icon: "arrow.clockwise",
                label: ArchiveOpenErrorCopy.tryAgain,
                style: .secondary,
                help: "Try the archive scan again"
            ) {
                Task { await viewModel.scan() }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hubCard(cornerRadius: HubDesignSystem.Radius.card)
        .padding(.horizontal, HubToolLayout.horizontalPadding)
        .padding(.top, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(ArchiveOpenErrorCopy.scanTitle). \(viewModel.scanError ?? ArchiveOpenErrorCopy.scanBody)")
    }

    /// NMH-049: nearby open failure above the footer for keyboard-triggered Open
    /// while detail is hidden (board). Detail shows the same text near Open.
    private var openFailureStrip: some View {
        HStack(spacing: 10) {
            Text(viewModel.fileAccess.openError ?? "")
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let song = viewModel.page.selectedSong,
               viewModel.fileAccess.preferredRevealURL(for: song) != nil {
                HubLabeledButton(
                    icon: "folder",
                    label: ArchiveOpenErrorCopy.revealSongFolder,
                    style: .secondary,
                    help: "Reveal the song folder in Finder"
                ) {
                    viewModel.fileAccess.revealInFinder(url: viewModel.fileAccess.preferredRevealURL(for: song))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, HubToolLayout.horizontalPadding)
        .padding(.vertical, HubDesignSystem.Spacing.inlineGap)
        .background(.bar)
    }

    /// A1: populated library keeps lanes visible; remaining unresolved roots
    /// surface as a compact actionable strip reusing the footer-strip pattern.
    private func inlineArchiveAccessRecovery(_ failure: ArchiveAccessFailure) -> some View {
        HStack(spacing: 10) {
            Text(failure.recoveryMessage)
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            HubLabeledButton(
                icon: "folder.badge.plus",
                label: "Choose Folder",
                style: .secondary,
                help: "Choose a different archive folder"
            ) {
                chooseRoot()
            }
            HubLabeledButton(
                icon: "lock.open",
                label: "Grant Access",
                style: .secondary,
                help: "Grant access to the saved archive folder"
            ) {
                grantArchiveAccess()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, HubToolLayout.horizontalPadding)
        .padding(.vertical, HubDesignSystem.Spacing.inlineGap)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Archive access needs attention. \(failure.recoveryMessage)")
    }


    private func handleArchiveMoveCommand(_ direction: MoveCommandDirection) {
        guard isActiveTool, allowsSongShortcuts else { return }
        viewModel.moveSongSelection(ArchiveSongMoveDirection(direction))
    }

    private var songActions: ArchiveSelectedSongActions {
        ArchiveSelectedSongActions(viewModel: viewModel)
    }

    private func performApplyWorkflowStatus(_ status: ProjectWorkflowStatus?) {
        guard let song = viewModel.page.selectedSong else { return }
        viewModel.metadata.applyWorkflowStatus(status, for: song)
    }

    private func chooseRoot() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Choose Archive Roots"
        panel.message = "Select one or more folders that contain Cubase or Ableton song folders."
        if panel.runModal() == .OK {
            addArchiveRootsFromOpenPanel(panel.urls)
        }
    }

    private func grantArchiveAccess() {
        if viewModel.retryStoredArchiveAccess() {
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Grant Access"
        if let failure = viewModel.archiveAccessFailure {
            panel.message = "Grant access to “\(failure.displayName)” so Niko Music Hub can scan this folder."
            panel.directoryURL = viewModel.storedArchiveAccessDirectory()
        }
        if panel.runModal() == .OK, let url = panel.url {
            addArchiveRootsFromOpenPanel([url])
        }
    }

    private func addArchiveRootsFromOpenPanel(_ urls: [URL]) {
        let bookmarks = FoundationSecurityScopedBookmarks()
        var bookmarksByURL: [URL: Data] = [:]
        for url in urls {
            do {
                bookmarksByURL[url] = try bookmarks.makeBookmark(for: url)
            } catch {
                viewModel.recordPersistenceWarning(
                    "Archive root bookmark could not be saved for \(url.lastPathComponent). The folder may need to be chosen again after quit."
                )
            }
        }
        viewModel.addRoots(urls, bookmarksByURL: bookmarksByURL)
        viewModel.completeArchiveOnboarding()
    }
}

/// What a Find that waits for the archive's load watches.
private struct ArchiveLoadState: Equatable {
    let hasNoSongs: Bool
    let isScanning: Bool
    let scanEnded: Bool
}

enum ArchiveBrowserLayout {
    static let listMinWidth: CGFloat = 260
    static let listMaxWidth: CGFloat = 300
    static let listWidthRatio: CGFloat = 0.26
    /// Narrower than this, the list and detail pane alternate instead of splitting.
    static let splitViewMinWidth: CGFloat = 780

    static func listWidth(totalWidth: CGFloat) -> CGFloat {
        guard totalWidth > 0 else { return listMinWidth }
        let proposed = totalWidth * listWidthRatio
        return min(listMaxWidth, max(listMinWidth, proposed))
    }

    static func isCompactList(_ listWidth: CGFloat) -> Bool {
        listWidth < 300
    }
}

/// Board ⇄ list switch. Lives in the window title bar so it stays in the
/// same spot no matter which archive page is showing.
public struct ArchiveLayoutToggle: View {
    @ObservedObject var viewModel: ArchiveLibraryStore
    @ObservedObject private var page: ArchivePageModel

    public init(viewModel: ArchiveLibraryStore) {
        self.viewModel = viewModel
        _page = ObservedObject(wrappedValue: viewModel.page)
    }

    public var body: some View {
        // One button that shows the layout you would switch TO.
        HubIconButton(
            systemImage: page.isListLayout ? "rectangle.split.3x1" : "list.bullet",
            accessibilityLabel: page.isListLayout ? "Show board" : "Show list",
            help: page.isListLayout ? "Board" : "List",
            isEnabled: page.isListLayout || !viewModel.songs.isEmpty
        ) {
            viewModel.setBrowseLayout(list: !page.isListLayout)
        }
    }
}
