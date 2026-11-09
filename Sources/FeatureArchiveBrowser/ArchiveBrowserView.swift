import AppCore
import AppKit
import NikoMusicCore
import SwiftUI

struct ArchiveBrowserView: View {
    @ObservedObject var viewModel: ArchiveBrowserViewModel
    @ObservedObject private var previewSession: ArchivePreviewSession
    @ObservedObject private var previewPlayer: ArchivePreviewPlayer
    /// False while another tool is shown; the shell keeps this pane mounted.
    @Environment(\.hubToolIsActive) private var isActiveTool
    @State private var showNewSongSheet = false
    @FocusState private var keyboardFocus: ArchiveKeyboardFocus?
    /// Page-level state survives layout changes. The board's bounded card pool
    /// also stays mounted during a detail visit, while list/analytics rebuild
    /// their subtrees: disclosure flags and the column projection live here.
    @StateObject private var sidebarUI = ArchiveSidebarUIState()
    @StateObject private var boardProjectionCache: ArchiveBoardProjectionCache
    /// Find's request for the search field waits here (`archiveSearchFocusPending`) until this pane takes it.
    private let router: QuickAccessRouter
    /// The list column (with its search field) is mounted: a narrow window shows the list or the detail.
    @State private var listColumnShown = false

    init(context: ToolContext, viewModel: ArchiveBrowserViewModel) {
        self.viewModel = viewModel
        self.router = context.router
        self._previewSession = ObservedObject(wrappedValue: viewModel.previewSession)
        self._previewPlayer = ObservedObject(wrappedValue: viewModel.previewSession.player)
        _boardProjectionCache = StateObject(
            wrappedValue: ArchiveBoardProjectionCache(songs: viewModel.browse.filteredSongs, preservingOrder: viewModel.browse.isSearching)
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.library.scanError != nil {
                scanFailureCard
            }
            if viewModel.library.showsInlineArchiveAccessRecovery, let failure = viewModel.library.archiveAccessFailure {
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
                case .analytics:
                    ArchiveAnalyticsView(viewModel: viewModel)
                        .padding(.horizontal, HubToolLayout.horizontalPadding)
                        .padding(.top, HubToolLayout.topPadding)
                        .padding(.bottom, HubToolLayout.bottomPadding)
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

                if viewModel.library.showsArchiveAccessRecovery, let failure = viewModel.library.archiveAccessFailure {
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
                if !viewModel.metadataRepairSongIDs.isEmpty {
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
            viewModel.presentPendingIdentityReviewsIfNeeded()
            // A pending Find waits for this focus to land (below): on the first build the
            // search field cannot take the keyboard yet.
        }
        // The pane's own focus landed, so its fields are in the window: on the first build
        // this is the moment a pending Find can take the keyboard.
        .onChange(of: keyboardFocus) { _, focus in
            if focus == .archive { focusSearchIfRequested() }
        }
        .onDisappear {
            ArchiveShortcutFocusPolicy.removeArchiveArrowKeyMonitor()
        }
        // Each handler that moves the keyboard ends with a pending Find, in the
        // same closure, so the pane's own focus cannot come after it.
        //
        // The pane stays mounted across tool switches, so the app-wide arrow
        // monitor follows the active-tool flag, not appear/disappear. So does the
        // keyboard: the pane gives it up while another tool is shown and takes it
        // back when it is shown again.
        .onChange(of: isActiveTool) { _, active in
            updateArrowKeyMonitor(active: active)
            if active {
                ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
                keyboardFocus = .archive
            } else {
                keyboardFocus = nil
            }
            focusSearchIfRequested()
        }
        // A page change that does not come from a click (VoiceOver's "Open song
        // detail", the Song menu, Back/Forward) would leave the keyboard where it
        // was: Esc and the song shortcuts would do nothing until a click. Search
        // keeps the keyboard while the person types.
        .onChange(of: viewModel.page.viewMode) { _, _ in
            if isActiveTool, keyboardFocus != .search {
                ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
                keyboardFocus = .archive
            }
            focusSearchIfRequested()
        }
        // The list's search field appears with the list column, after the page changed.
        .onChange(of: listColumnShown) { _, _ in
            focusSearchIfRequested()
        }
        // The search fields take the keyboard only once there are songs: on a first launch the
        // first scan or the cached index may still be on its way when Find comes.
        .onChange(of: viewModel.songs.isEmpty) { _, _ in
            focusSearchIfRequested()
        }
        // Find while this pane is already the visible tool.
        .onReceive(router.archiveSearchFocusRequests) { _ in
            focusSearchIfRequested()
        }
        .onMoveCommand(perform: handleArchiveMoveCommand)
        // Each key decides at once and changes the archive after the view update (design contract §4).
        .onKeyPress(.upArrow) {
            guard isActiveTool, allowsSongShortcuts else { return .ignored }
            return .handledAfterViewUpdate { handleArchiveMoveCommand(.up) }
        }
        .onKeyPress(.downArrow) {
            guard isActiveTool, allowsSongShortcuts else { return .ignored }
            return .handledAfterViewUpdate { handleArchiveMoveCommand(.down) }
        }
        .onKeyPress(.return) {
            guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
            return .handledAfterViewUpdate { viewModel.openSelectedSongDetail() }
        }
        .onKeyPress("p") {
            guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
            return .handledAfterViewUpdate { performOpenPreview() }
        }
        .onKeyPress("o") {
            guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
            return .handledAfterViewUpdate { performOpenProject() }
        }
        .onKeyPress("f") {
            guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
            return .handledAfterViewUpdate { performRevealInFinder() }
        }
        .onKeyPress("d") {
            guard isActiveTool, allowsSongShortcuts, viewModel.page.selectedSong != nil else { return .ignored }
            return .handledAfterViewUpdate { performShowVersions() }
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
            if viewModel.vaultDialogs.pendingStopTransferConfirmation {
                return .ignored
            }
            if viewModel.projectVaultActiveOperation != nil {
                return .handledAfterViewUpdate { viewModel.requestStopActiveProjectVaultTransfer() }
            }
            if viewModel.library.isScanning {
                return .handledAfterViewUpdate { viewModel.cancelScan() }
            }
            switch viewModel.page.viewMode {
            case .boardDetail, .analytics:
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
                playPause: playPausePreviewChange()
            )
        }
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
            get: { viewModel.library.needsFirstRunOnboarding },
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
                get: { viewModel.vaultDialogs.pendingArchiveConfirmation != nil },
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
                    if !presented, viewModel.vaultDialogs.pendingArchiveConfirmation != nil {
                        viewModel.cancelPendingArchive()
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
                get: { viewModel.vaultDialogs.pendingStopTransferConfirmation },
                set: { if !$0 { viewModel.keepActiveProjectVaultTransfer() } }
            )
        ) {
            Button(CancelCopy.keepTransferring, role: .cancel) {
                viewModel.keepActiveProjectVaultTransfer()
            }
            .keyboardShortcut(.defaultAction)
            Button(CancelCopy.stopTransfer, role: .destructive) {
                viewModel.confirmStopActiveProjectVaultTransfer()
            }
        } message: {
            Text(CancelCopy.stopTransferMessage)
        }
        .task(id: viewModel.library.roots.map(\.path).joined(separator: "|")) {
            guard !viewModel.library.isScanning else { return }
            if viewModel.library.roots.isEmpty {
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
            get: { viewModel.vaultDialogs.projectVaultRestoreRequest },
            set: { if $0 == nil { viewModel.vaultDialogs.closeRestore() } }
        )
    }

    /// The identity review sheet shows while a review waits; a system dismiss cancels it.
    private var identityReviewBinding: Binding<ProjectIdentityReviewPresentation?> {
        Binding(
            get: { viewModel.vaultDialogs.identityReviewPresentation },
            set: { if $0 == nil { viewModel.cancelPresentedIdentityReview() } }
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
                    Text(viewModel.library.roots.isEmpty ? "Add your archive folder" : "Select a song")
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

    /// A search field that can take the keyboard shows: the board page has one, the list has it in the
    /// list column, which a narrow window hides behind an open detail; analytics and the song detail have
    /// none. Both fields are disabled while there are no songs.
    private var showsSearchField: Bool {
        guard !viewModel.songs.isEmpty else { return false }
        return viewModel.page.showsBoardPage || (viewModel.page.isListLayout && listColumnShown)
    }

    /// Find (⌘F, ⌥⌘F, Search Archive…): the router keeps the request until this pane is the visible tool
    /// and shows a search field, so neither the pane's first build nor its activation can come after it
    /// and take the keyboard back. It runs last in each handler that moves the keyboard.
    private func focusSearchIfRequested() {
        guard isActiveTool, showsSearchField, router.consumeArchiveSearchFocus() else { return }
        keyboardFocus = .search
    }

    private var allowsSongShortcuts: Bool {
        ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: keyboardFocus == .archive)
    }

    private var selectedSongAllowsWorkflowMutation: Bool {
        guard let song = viewModel.page.selectedSong else { return false }
        return viewModel.canMutateWorkflowStatus(for: song)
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
            hasSelectedSong: viewModel.page.selectedSong != nil,
            allowsUnmodifiedShortcuts: allowsSongShortcuts,
            allowsWorkflowMutation: selectedSongAllowsWorkflowMutation,
            isPreviewPlaying: previewSession.isPlaying && previewSession.songID == viewModel.page.selectedSong?.id,
            canSkipPreview: previewSession.preview != nil && previewPlayer.duration > 0 && ArchiveShortcutFocusPolicy.allowsSongShortcuts(archiveFocused: true),
            playPausePreview: { playPausePreviewChange()?() },
            newSongDraft: { showNewSongSheet = true },
            openPreview: performOpenPreview,
            openProject: performOpenProject,
            revealInFinder: performRevealInFinder,
            showVersions: performShowVersions,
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
            Text(viewModel.library.scanError ?? ArchiveOpenErrorCopy.scanBody)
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
        .accessibilityLabel("\(ArchiveOpenErrorCopy.scanTitle). \(viewModel.library.scanError ?? ArchiveOpenErrorCopy.scanBody)")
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

    private func performOpenPreview() {
        guard let song = viewModel.page.selectedSong else { return }
        try? viewModel.fileAccess.openMainPreview(for: song)
    }

    private func performOpenProject() {
        guard let song = viewModel.page.selectedSong else { return }
        do {
            try viewModel.fileAccess.openLatestCPR(for: song)
        } catch {
            // openError already set inside openLatestCPR
        }
    }

    private func performRevealInFinder() {
        guard let song = viewModel.page.selectedSong else { return }
        viewModel.fileAccess.revealInFinder(url: viewModel.fileAccess.preferredRevealURL(for: song))
    }

    private func performShowVersions() {
        guard viewModel.page.selectedSong != nil else { return }
        viewModel.page.showVersions()
    }

    private func performApplyWorkflowStatus(_ status: ProjectWorkflowStatus?) {
        guard let song = viewModel.page.selectedSong else { return }
        viewModel.applyWorkflowStatus(status, for: song)
    }

    @discardableResult
    /// What Space or the Song menu's Play/Pause does to the preview, or nil when there is nothing to play.
    private func playPausePreviewChange() -> (@MainActor () -> Void)? {
        let session = previewSession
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
        if let failure = viewModel.library.archiveAccessFailure {
            panel.message = "Grant access to “\(failure.displayName)” so Niko Music Hub can scan this folder."
            panel.directoryURL = viewModel.library.storedArchiveAccessDirectory()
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
