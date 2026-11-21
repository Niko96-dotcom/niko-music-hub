import AppCore
import Foundation
import NikoMusicCore
import ProjectVaultRuntime
import SwiftUI

struct SongDetailView: View {
    let song: Song
    @ObservedObject var viewModel: ArchiveLibraryStore
    @ObservedObject private var page: ArchivePageModel
    @ObservedObject private var songAnalysis: ArchiveSongAnalysisModel
    @ObservedObject private var addressBook: ArchiveAddressBookModel
    @ObservedObject private var fileAccess: ArchiveFileAccessModel
    @ObservedObject private var metadata: ArchiveMetadataController
    private var vaultObserver: ArchiveVaultObserver
    @ObservedObject private var previewSession: ArchivePreviewSession
    @State private var workspaceTab: SongWorkspaceTab = .versions
    @State private var storageExpanded = false

    @State private var virtualTitleDraft = ""
    @State private var appNoteDraft = ""
    @State private var aliasesDraft = ""
    @State private var syncedVirtualTitle = ""
    @State private var syncedAppNote = ""
    @State private var syncedAliases = ""
    @State private var previewCandidatePage = 0
    @State private var previewFilter = ""

    init(song: Song, viewModel: ArchiveLibraryStore) {
        self.song = song
        self.viewModel = viewModel
        self._page = ObservedObject(wrappedValue: viewModel.page)
        self._songAnalysis = ObservedObject(wrappedValue: viewModel.songAnalysis)
        self._addressBook = ObservedObject(wrappedValue: viewModel.addressBook)
        self._fileAccess = ObservedObject(wrappedValue: viewModel.fileAccess)
        self._metadata = ObservedObject(wrappedValue: viewModel.metadata)
        self.vaultObserver = ArchiveVaultObserver(viewModel.vault)
        self._previewSession = ObservedObject(wrappedValue: viewModel.previewSession)
    }

    /// Prefer the live catalog snapshot so scan/metadata updates refresh the detail pane.
    private var liveSong: Song {
        viewModel.liveSong(id: song.id, fallback: song)
    }

    private var metadataFingerprint: String {
        let song = liveSong
        return "\(song.virtualTitle ?? "")\u{1e}\(song.appNote ?? "")\u{1e}\(song.aliases.joined(separator: ","))"
    }

    private var vaultPresentation: ProjectVaultCardPresentation? {
        viewModel.vault.projectVaultPresentation(for: liveSong)
    }

    private var vaultNeedsAttention: Bool {
        guard let presentation = vaultPresentation else { return false }
        return presentation.state != .active
            || presentation.primaryAction == .freeUpSpace
            || viewModel.vault.operations.busySongIDs.contains(liveSong.id)
            || viewModel.vault.projectVaultQueueMessage(for: liveSong) != nil
            || viewModel.vault.canRecoverInterruptedProject(liveSong)
            || viewModel.vault.preservedProjectVaultCopy(for: liveSong) != nil
    }

    private var headerStatusLine: String {
        let application = liveSong.effectiveLatestCPR?.applicationName
        let folder = liveSong.originalFolderName == liveSong.effectiveDisplayTitle ? nil : liveSong.originalFolderName
        return [folder, application].compactMap { $0 }.joined(separator: " · ")
    }

    private var rankedPreviews: [PreviewCandidate] {
        liveSong.previewCandidates
    }

    private var mainPreviewCandidate: PreviewCandidate? {
        guard let id = liveSong.mainPreviewCandidateID else { return nil }
        return liveSong.previewCandidates.first(where: { $0.id == id })
    }

    private var isMainPlaying: Bool {
        previewSession.songID == liveSong.id && previewSession.preview?.id == liveSong.mainPreviewCandidateID && previewSession.isPlaying
    }

    private var mainPreviewURL: URL? {
        mainPreviewCandidate?.filePath
    }

    private var mainPreviewLabel: String? {
        mainPreviewCandidate?.fileName
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    if viewModel.metadata.repairSongIDs.contains(liveSong.id) {
                        SongMetadataRepairNotice(viewModel: viewModel, scope: .song(id: liveSong.id))
                    }
                    if geometry.size.width >= 900 {
                        HStack(alignment: .top, spacing: 32) {
                            workspace
                                .frame(maxWidth: .infinity, alignment: .leading)
                            detailsRail
                                .padding(.leading, 24)
                                .frame(width: 244)
                                .overlay(alignment: .leading) { Divider() }
                        }
                    } else {
                        workspace
                        Divider()
                        detailsRail
                    }
                    if vaultNeedsAttention { vaultSection }
                }
                .frame(maxWidth: 1060, alignment: .topLeading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .padding(.bottom, 24)
            }
        }
        .sheet(isPresented: $storageExpanded) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Project Vault").font(.title2.weight(.semibold))
                    Spacer()
                    Button("Done") { storageExpanded = false }.keyboardShortcut(.cancelAction)
                }
                ScrollView { vaultSection }
            }
            .padding(24)
            .frame(width: 660, height: 440)
            .hubAllowsApplicationQuit()
        }
        // Archive Now, Cancel transfer and the other Vault actions in "Manage
        // storage" ask for confirmation in a dialog the board presents. A sheet
        // cannot open over this one, so close it as soon as a dialog waits.
        .onChange(of: viewModel.vault.dialogs.hasPendingDialog) { _, pending in
            if pending { storageExpanded = false }
        }
        .onChange(of: viewModel.page.songDetailsExpanded) { _, expanded in
            if expanded { workspaceTab = .versions }
        }
        // Show Versions again after the person picked another tab (`songDetailsExpanded` is already true then).
        .onChange(of: viewModel.page.versionsRequest) { _, _ in
            workspaceTab = .versions
        }
        .onChange(of: workspaceTab) { _, tab in
            if tab == .plugins {
                // Already expanded means no false→true change below, so ask
                // here: the main project may have changed since the last visit.
                if viewModel.page.pluginsSectionExpanded {
                    viewModel.songAnalysis.refreshPluginSummary(for: liveSong)
                } else {
                    viewModel.page.pluginsSectionExpanded = true
                }
            }
        }
        .onChange(of: liveSong.effectiveLatestCPR?.filePath) { _, _ in
            if viewModel.page.pluginsSectionExpanded {
                viewModel.songAnalysis.refreshPluginSummary(for: liveSong)
            }
        }
        // Identity is per song (`.id(song.id)` at the call sites), so a song
        // change is a fresh view: per-song `@State` starts clean here instead of
        // being reset by hand, and the outgoing view flushes its drafts below.
        .onAppear {
            syncDrafts(from: liveSong)
            viewModel.page.songDetailsExpanded = false
            viewModel.page.pluginsSectionExpanded = false
        }
        .onDisappear {
            flushMetadataDraftsIfEdited()
        }
        .onChange(of: previewFilter) { _, _ in previewCandidatePage = 0 }
        .onChange(of: metadataFingerprint) { _, _ in
            refreshDraftsFromCatalogIfUnedited()
        }
        .onChange(of: liveSong.mainPreviewCandidateID) { _, _ in
            previewCandidatePage = 0
            viewModel.songAnalysis.refreshMixdown(for: liveSong)
        }
        .onChange(of: viewModel.page.pluginsSectionExpanded) { _, expanded in
            if expanded {
                viewModel.songAnalysis.refreshPluginSummary(for: liveSong)
            }
        }
    }

    // MARK: - Header (ToolHeaderBlock language)

    private var header: some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.inlineGap) {
            HStack(alignment: .firstTextBaseline, spacing: HubDesignSystem.Spacing.controlGap) {
                Text(liveSong.effectiveDisplayTitle)
                    .font(HubDesignSystem.Typography.screenTitle())
                    .foregroundStyle(HubDesignSystem.Palette.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                if liveSong.isIgnored {
                    Text("Hidden")
                        .font(HubDesignSystem.Typography.micro())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .hubCard(state: .warning)
                        .help("This song is hidden from browse")
                }

                ArchiveWorkflowStatusMenu(status: liveSong.workflowStatus, compact: false) {
                    viewModel.metadata.applyWorkflowStatus($0, for: liveSong)
                }
                // The board's and the metadata coordinator's gate: during an archive
                // transfer the file-action block alone would still offer a change.
                .disabled(!viewModel.vault.canMutateWorkflowStatus(for: liveSong))

                overflowMenu
            }

            Text(headerStatusLine)
                .font(HubDesignSystem.Typography.body())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .lineLimit(2)
        }
        .frame(minHeight: HubToolLayout.headerMinHeight, alignment: .topLeading)
    }

    /// Rare actions live behind the header ellipsis instead of loose controls
    /// at the page bottom.
    private var overflowMenu: some View {
        Menu {
            SongItemCommands(
                song: liveSong,
                isPreviewPlaying: isMainPlaying,
                captureActive: previewSession.captureActive,
                canRevealInFinder: viewModel.fileAccess.preferredRevealURL(for: liveSong) != nil,
                allowsWorkflowMutation: false,
                showsWorkflowStatus: false,
                onOpenProject: { try? viewModel.fileAccess.openLatestCPR(for: liveSong) },
                onPlayPreview: { viewModel.audition(liveSong) },
                onRevealInFinder: { viewModel.fileAccess.revealInFinder(url: viewModel.fileAccess.preferredRevealURL(for: liveSong)) },
                onWorkflowStatusChange: nil
            )
            Button("Convert main preview") { viewModel.convertMainPreview(for: liveSong) }
                .disabled(mainPreviewURL == nil)
            Divider()
            Button {
                viewModel.setSongHidden(liveSong, hidden: !liveSong.isIgnored)
            } label: {
                Label(
                    liveSong.isIgnored ? "Show song in browse" : "Hide song from browse",
                    systemImage: liveSong.isIgnored ? "eye" : "eye.slash"
                )
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .frame(width: HubDesignSystem.Size.iconButtonSize, height: HubDesignSystem.Size.iconButtonSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More song actions")
        .accessibilityLabel("More song actions")
    }

    // MARK: - Workspace (main project, preview transport, tabs)

    private var workspace: some View {
        VStack(alignment: .leading, spacing: 24) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Main project")
                    .font(HubDesignSystem.Typography.caption().weight(.semibold))
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { mainProjectIdentity; Spacer(minLength: 8); openProjectButton }
                    VStack(alignment: .leading, spacing: 14) { mainProjectIdentity; openProjectButton }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
                .hubCard()
                // NMH-049: nearby open failure with recovery next to Open.
                // The footer statusMessage keeps the technical line as a log.
                if let openError = viewModel.fileAccess.openError {
                    Text(openError)
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                    HubLabeledButton(
                        icon: "folder",
                        label: ArchiveOpenErrorCopy.revealSongFolder,
                        style: .secondary,
                        help: "Reveal the song folder in Finder"
                    ) {
                        viewModel.fileAccess.revealInFinder(url: viewModel.fileAccess.preferredRevealURL(for: liveSong))
                    }
                }
            }
            // Always present so the tab strip below keeps one vertical position.
            SongMainPreviewRow(
                label: mainPreviewLabel,
                isPlaying: isMainPlaying,
                canPlay: mainPreviewURL != nil && !previewSession.captureActive,
                canConvert: mainPreviewURL != nil,
                onPlay: { viewModel.audition(liveSong) },
                onConvert: { viewModel.convertMainPreview(for: liveSong) }
            )
            VStack(alignment: .leading, spacing: 16) {
                SongWorkspaceTabStrip(selection: $workspaceTab)
                switch workspaceTab {
                case .versions: cprListSection
                case .previews: alternatePreviewsSection
                case .info: metadataContent
                case .plugins: pluginsSection
                }
            }
        }
    }

    private var mainProjectIdentity: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(liveSong.effectiveLatestCPR?.fileName ?? "No project found")
                .font(HubDesignSystem.Typography.body().weight(.semibold))
                .lineLimit(2).textSelection(.enabled)
            if let applicationName = liveSong.effectiveLatestCPR?.applicationName {
                Text(applicationName)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            }
        }
    }

    private var openProjectButton: some View {
        HubLabeledButton(
            icon: vaultPresentation?.reviewAction == nil ? "arrow.up.right" : "folder",
            label: vaultPresentation?.reviewAction?.label
                ?? (vaultPresentation?.primaryAction == .openInCubase ? liveSong.openProjectLabel : vaultPresentation?.primaryActionLabel)
                ?? liveSong.openProjectLabel,
            style: .primary,
            help: vaultPresentation?.explanation ?? "Open the main project in its DAW (O)",
            isEnabled: !viewModel.vault.operations.busySongIDs.contains(liveSong.id)
                && ((vaultPresentation?.primaryAction ?? .openInCubase) != .openInCubase || liveSong.effectiveLatestCPR != nil)
        ) { viewModel.vault.performProjectVaultPrimaryAction(for: liveSong) }
    }

    // MARK: - Details rail

    private var detailsRail: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Details").font(HubDesignSystem.Typography.caption().weight(.semibold))
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                essentialInfo
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Notes").font(HubDesignSystem.Typography.caption().weight(.semibold))
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                Text(liveSong.appNote?.isEmpty == false ? (liveSong.appNote ?? "") : "No notes")
                    .font(HubDesignSystem.Typography.caption()).foregroundStyle(.secondary)
                    .lineLimit(5)
                Button("Edit song info") { workspaceTab = .info }.buttonStyle(.plain)
                    .font(HubDesignSystem.Typography.caption()).foregroundStyle(HubDesignSystem.Palette.accent)
            }
            if let presentation = vaultPresentation, !vaultNeedsAttention {
                Divider()
                Label("Project Vault", systemImage: "archivebox")
                    .font(HubDesignSystem.Typography.bodySmall().weight(.semibold))
                Text(presentation.statusLabel).font(HubDesignSystem.Typography.caption()).foregroundStyle(.secondary)
                Button("Manage storage") { storageExpanded = true }.buttonStyle(.plain)
                    .foregroundStyle(HubDesignSystem.Palette.accent)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Essential project info (quiet, unboxed)

    private var essentialInfo: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let estimate = viewModel.songAnalysis.bpmEstimate(for: liveSong) {
                infoLine(
                    label: "Mixdown BPM",
                    value: "\(String(format: "%.1f", estimate.bpm)) (\(estimate.confidence))"
                )
            }

            if let key = viewModel.songAnalysis.keyEstimate(for: liveSong) {
                infoLine(
                    label: "Key",
                    value: "\(key.key) (\(key.confidence))"
                )
            } else {
                infoLine(label: "Key", value: "Not analyzed")
            }
            infoLine(label: "Stems", value: liveSong.hasStems ? "Detected" : "Not detected")
            infoLine(label: "Project files", value: CountCopy.count(liveSong.visibleProjectVersions.count, "version"))

            if let warning = liveSong.displayScanWarnings().first {
                Text(warning)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.warning)
                    .lineLimit(2)
            }
        }
    }

    private func infoLine(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: HubDesignSystem.Spacing.inlineGap) {
            Text(label)
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(HubDesignSystem.Typography.bodySmall())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - Project Vault (attention state + storage sheet)

    @ViewBuilder
    private var vaultSection: some View {
        if let presentation = vaultPresentation {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Project Vault", systemImage: "archivebox")
                        .font(HubDesignSystem.Typography.body().weight(.semibold))
                    Spacer()
                    Text(presentation.statusLabel)
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                }
                Text(presentation.explanation)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let message = viewModel.vault.projectVaultQueueMessage(for: liveSong) {
                    if viewModel.vault.operations.activeOperation?.songID == liveSong.id {
                        if let progress = viewModel.vault.dialogs.projectVaultRestoreProgress,
                           let value = progress.fraction {
                            ProgressView(value: value).controlSize(.small)
                            Text(progress.title)
                                .font(HubDesignSystem.Typography.caption())
                                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                            if let scope = progress.scopeDescription {
                                Text(scope).font(HubDesignSystem.Typography.caption()).foregroundStyle(.secondary)
                            }
                            Text("\(Int((value * 100).rounded()))% copied")
                                .font(HubDesignSystem.Typography.caption())
                                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                        } else if let progress = viewModel.vault.dialogs.projectVaultRestoreProgress {
                            ProgressView(progress.title).controlSize(.small)
                            if let scope = progress.scopeDescription {
                                Text(scope).font(HubDesignSystem.Typography.caption()).foregroundStyle(.secondary)
                            }
                            ProjectVaultRestorePhaseChecklist(current: progress.phase)
                        } else {
                            ProgressView(message).controlSize(.small)
                        }
                        HubLabeledButton(
                            icon: "xmark",
                            label: CancelCopy.cancelTransfer,
                            style: .secondary,
                            help: CancelCopy.cancelTransfer
                        ) {
                            viewModel.vault.requestStopActiveProjectVaultTransfer()
                        }
                    } else {
                        Text(message)
                            .font(HubDesignSystem.Typography.caption())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == liveSong.id }) {
                    Text("Queued. Runs while Niko Music Hub is open.")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    Button("Cancel queued request") {
                        viewModel.vault.cancelQueuedProjectVaultOperation(for: liveSong)
                    }
                }
                if liveSong.projectFormats.contains(.abletonLive) {
                    Text("In Ableton Live, use File → Collect All and Save first so outside samples come along. Plug-ins aren’t archived.")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { vaultControls }
                    VStack(alignment: .leading, spacing: 12) { vaultControls }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .hubSurface(.panel, cornerRadius: HubDesignSystem.Radius.panel)
        }
    }

    @ViewBuilder
    private var vaultControls: some View {
        if let vaultPresentation {
            Toggle("Keep Local", isOn: Binding(
                get: { vaultPresentation.isKeepLocal },
                set: { viewModel.vault.setProjectKeepLocal($0, for: liveSong) }
            ))
            .toggleStyle(.checkbox)
            .help("Pinned projects are never automatically archived")

            if viewModel.vault.canRecoverInterruptedProject(liveSong) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Restores the verified Vault copy. Anything still in Active is set aside first, so nothing is overwritten.")
                        .font(HubDesignSystem.Typography.caption())
                    Button("Recover Verified Project") {
                        viewModel.vault.recoverInterruptedProject(liveSong)
                    }
                    .disabled(viewModel.vault.operations.busySongIDs.contains(liveSong.id))
                }
            }
            if viewModel.vault.preservedProjectVaultCopy(for: liveSong) != nil {
                Button("Reveal Preserved Files") {
                    viewModel.vault.revealPreservedProjectVaultCopy(for: liveSong)
                }
            }

            if vaultPresentation.retryRestoreID != nil {
                HubLabeledButton(
                    icon: "arrow.clockwise.circle",
                    label: viewModel.vault.operations.busySongIDs.contains(liveSong.id)
                        ? "Retrying…"
                        : vaultPresentation.retryRestoreLabel,
                    style: .secondary,
                    help: "Recheck and retry this preserved restore after resolving the reported problem",
                    isEnabled: !viewModel.vault.operations.busySongIDs.contains(liveSong.id)
                ) {
                    viewModel.vault.retryReviewedProjectVaultRestore(for: liveSong)
                }
            }

            if viewModel.vault.canResumeRestoredWork(for: liveSong) {
                HubLabeledButton(
                    icon: "play.circle",
                    label: "Resume work",
                    style: .secondary,
                    help: "Mark this restored project as Prod so it returns to the active workflow. Nothing is archived or removed.",
                    isEnabled: !viewModel.vault.operations.busySongIDs.contains(liveSong.id)
                ) {
                    viewModel.vault.resumeRestoredWork(for: liveSong)
                }
            }

            if viewModel.vault.canArchiveInProjectVault(liveSong) {
                HubLabeledButton(
                    icon: "archivebox",
                    label: viewModel.vault.operations.busySongIDs.contains(liveSong.id) ? "Archiving…" : "Archive Now",
                    style: .secondary,
                    help: "Copies and verifies in Project Vault, then deletes the Active folder after you confirm",
                    role: .destructive
                ) {
                    viewModel.vault.requestArchiveNow(for: liveSong)
                }
                HubLabeledButton(
                    icon: "doc.on.doc",
                    label: "Create Backup Copy",
                    style: .secondary,
                    help: "Copy and verify this project in the Vault while keeping it in Active Projects",
                    isEnabled: !viewModel.vault.operations.busySongIDs.contains(liveSong.id)
                ) {
                    viewModel.vault.archiveInProjectVault(liveSong, trigger: .backupCopy)
                }
            }
        }
    }

    // MARK: - Workspace tabs

    private var cprListSection: some View {
        SongProjectVersionsSection(
            song: liveSong,
            openBlockReason: viewModel.vault.projectOpenBlockReason(for: liveSong),
            onOpen: { try? viewModel.fileAccess.openProjectVersion($0, for: liveSong) },
            onSetMain: { viewModel.setManualMainCPR(for: liveSong, versionID: $0.id) },
            onHide: { viewModel.ignoreCPRVersion(for: liveSong, versionID: $0.id) },
            onShow: { viewModel.unignoreCPRVersion(for: liveSong, versionID: $0.id) },
            onRevertToAuto: { viewModel.revertCPRToAuto(for: liveSong) }
        )
    }

    @ViewBuilder
    private var alternatePreviewsSection: some View {
        let alternates = ArchivePreviewCandidateFilter.candidates(rankedPreviews, matching: previewFilter)
        let folderLabels = ArchivePreviewCandidateFilter.folderLabels(for: rankedPreviews, relativeTo: liveSong.folderPath)
        let page = ArchivePreviewCandidatePagination.page(
            from: alternates,
            requestedIndex: previewCandidatePage
        )
        if rankedPreviews.isEmpty {
            Text("No previews").foregroundStyle(.secondary)
        } else {
            VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
                HStack(alignment: .firstTextBaseline, spacing: HubDesignSystem.Spacing.inlineGap) {
                    HubSectionHeader("Preview candidates")
                    Text("\(page.totalCount)")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                    Spacer(minLength: 0)
                    Text("Page \(page.index + 1) of \(page.pageCount)")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                }

                TextField("Filter preview filenames", text: $previewFilter)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Filter preview filenames")
                if page.elements.isEmpty {
                    Text("No previews match this filter.").foregroundStyle(.secondary)
                }

                HStack {
                    Text(liveSong.previewSelectionMode == .manual ? "Main preview · Manual" : "Main preview · Automatic")
                        .font(HubDesignSystem.Typography.caption()).foregroundStyle(.secondary)
                    Spacer()
                    if liveSong.previewSelectionMode == .manual {
                        Button("Revert to auto preview") { viewModel.revertPreviewToAuto(for: liveSong) }
                            .buttonStyle(.plain).foregroundStyle(HubDesignSystem.Palette.accent)
                    }
                }
                LazyVStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
                    ForEach(page.elements, id: \.id) { candidate in
                        ArchivePreviewRowView(
                            song: liveSong, candidate: candidate, session: previewSession,
                            folderLabel: folderLabels[candidate.id],
                            isMain: candidate.id == liveSong.mainPreviewCandidateID,
                            onPlay: { viewModel.audition(liveSong, candidate: candidate) },
                            onSetMain: { viewModel.setManualMainPreview(for: liveSong, candidateID: candidate.id) },
                            onIgnore: { viewModel.ignorePreviewCandidate(for: liveSong, candidateID: candidate.id) }
                        )
                        Divider()
                    }
                }

                if page.pageCount > 1 {
                    HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                        Button("Previous") {
                            previewCandidatePage = page.index - 1
                        }
                        .buttonStyle(.bordered)
                        .disabled(!page.hasPreviousPage)

                        Button("Next page") {
                            previewCandidatePage = page.index + 1
                        }
                        .buttonStyle(.bordered)
                        .disabled(!page.hasNextPage)
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Preview candidate pages")
                }
            }
        }
    }

    // MARK: - Song information

    private var metadataContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            SongMetadataForm(
                workflowStatus: liveSong.workflowStatus,
                statusHistory: viewModel.metadata.statusHistory(for: liveSong),
                virtualTitle: $virtualTitleDraft,
                aliases: $aliasesDraft,
                appNote: $appNoteDraft,
                onWorkflowStatusChange: { viewModel.metadata.applyWorkflowStatus($0, for: liveSong) },
                onCommitVirtualTitle: commitVirtualTitle,
                onCommitAliases: commitAliases,
                onCommitAppNote: commitAppNote,
                onSaveAll: commitAllMetadata
            )
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Edits of a song that needs repair are refused by the metadata
            // gate; the repair notice above says so. Disable the form so a
            // typed value never looks saved.
            .disabled(
                viewModel.vault.blocksGenericProjectVaultFileActions(for: liveSong)
                    || viewModel.metadata.repairSongIDs.contains(liveSong.id)
            )
            SongCollaboratorsSection(
                collaborators: viewModel.addressBook.collaborators,
                selectedIDs: liveSong.collaboratorIDs,
                onToggle: setCollaborator
            )
            .disabled(viewModel.vault.blocksGenericProjectVaultFileActions(for: liveSong))
            .padding(.bottom, 16)
            sidecarNotesSection
                .padding(.bottom, 16)
        }
    }

    @ViewBuilder
    private var sidecarNotesSection: some View {
        if let notes = liveSong.displaySidecarNotes() {
            VStack(alignment: .leading, spacing: 4) {
                HubSectionHeader("Companion notes")
                Text(notes)
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .lineLimit(4)
            }
        }
    }

    private var pluginsSection: some View {
        let summary = viewModel.songAnalysis.pluginSummary(for: liveSong)
        // Loading only when a read can still complete: a latest CPR exists but
        // its summary has not arrived. No-project stays on the quiet empty line
        // instead of a perpetual loading state; a finished empty read is also
        // not loading. Refresh is requested on expand (see `onChange` above),
        // matching `ArchiveSongAnalysisModel.refreshPluginSummary` (no-op without a CPR
        // or with a cached summary), so this never claims loading when no job
        // can run.
        let isLoading = liveSong.effectiveLatestCPR != nil && summary == nil
        return SongPluginsSection(
            isExpanded: viewModel.page.pluginsSectionExpanded,
            pluginNames: summary?.pluginNames,
            isLoading: isLoading
        )
    }

    // MARK: - Actions

    /// NMH-048: autosave unsaved title/aliases/note drafts for the previous
    /// song before replacing the fields with the next song, then reset the
    /// per-song workspace state.
    private func setCollaborator(_ collaborator: Collaborator, isOn: Bool) {
        var ids = liveSong.collaboratorIDs
        if isOn {
            guard !ids.contains(collaborator.id) else { return }
            ids.append(collaborator.id)
        } else {
            ids.removeAll { $0 == collaborator.id }
        }
        viewModel.metadata.assignCollaborators(to: liveSong, collaboratorIDs: ids)
    }

    private func syncDrafts(from song: Song) {
        virtualTitleDraft = song.virtualTitle ?? ""
        appNoteDraft = song.appNote ?? ""
        aliasesDraft = song.aliases.joined(separator: ", ")
        syncedVirtualTitle = virtualTitleDraft
        syncedAppNote = appNoteDraft
        syncedAliases = aliasesDraft
    }

    private func refreshDraftsFromCatalogIfUnedited() {
        let song = liveSong
        if virtualTitleDraft == syncedVirtualTitle {
            virtualTitleDraft = song.virtualTitle ?? ""
            syncedVirtualTitle = virtualTitleDraft
        }
        if appNoteDraft == syncedAppNote {
            appNoteDraft = song.appNote ?? ""
            syncedAppNote = appNoteDraft
        }
        if aliasesDraft == syncedAliases {
            aliasesDraft = song.aliases.joined(separator: ", ")
            syncedAliases = aliasesDraft
        }
    }

    /// NMH-048: flush unsaved drafts when this song's detail goes away (another
    /// song selected, back to the board). The commit registers the Undo (Edit
    /// Song Notes). No-op when nothing was edited.
    private func flushMetadataDraftsIfEdited() {
        guard virtualTitleDraft != syncedVirtualTitle
            || appNoteDraft != syncedAppNote
            || aliasesDraft != syncedAliases
        else { return }
        viewModel.metadata.flushMetadataDrafts(
            songID: song.id,
            virtualTitle: virtualTitleDraft,
            aliases: aliasesDraft,
            appNote: appNoteDraft
        )
    }

    // Each commit registers its own "Edit Song Notes" Undo in
    // `ArchiveMetadataEditingCoordinator`; the view only keeps its drafts.
    private func commitAllMetadata() {
        let outcome = viewModel.metadata.applySongNotes(
            for: liveSong,
            virtualTitle: virtualTitleDraft,
            aliasesText: aliasesDraft,
            appNote: appNoteDraft
        )
        // A refused save stored nothing: keep the drafts dirty so the fields
        // keep the typed text, the autosave flush retries, and the next
        // catalog refresh does not silently replace text that was never saved.
        guard outcome != .refused else { return }
        syncedVirtualTitle = virtualTitleDraft
        syncedAliases = aliasesDraft
        syncedAppNote = appNoteDraft
    }

    private func commitVirtualTitle() {
        guard viewModel.metadata.commitVirtualTitle(for: liveSong, title: virtualTitleDraft) != .refused else { return }
        syncedVirtualTitle = virtualTitleDraft
    }

    private func commitAppNote() {
        guard viewModel.metadata.commitAppNote(for: liveSong, note: appNoteDraft) != .refused else { return }
        syncedAppNote = appNoteDraft
    }

    private func commitAliases() {
        guard viewModel.metadata.commitAliases(for: liveSong, aliasesText: aliasesDraft) != .refused else { return }
        syncedAliases = aliasesDraft
    }
}

/// Filters the ranked list without changing candidate identity or selection.
enum ArchivePreviewCandidateFilter {
    static func candidates(_ candidates: [PreviewCandidate], matching query: String) -> [PreviewCandidate] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return candidates }
        return candidates.filter { candidate in
            terms.allSatisfy {
                candidate.fileName.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    /// Use the full list so labels remain stable while filtering or paging.
    static func folderLabels(for candidates: [PreviewCandidate], relativeTo root: URL) -> [String: String] {
        let groups = Dictionary(grouping: candidates) {
            $0.fileName.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }
        let rootParts = root.standardizedFileURL.pathComponents
        var labels: [String: String] = [:]
        for group in groups.values where group.count > 1 {
            for candidate in group {
                let folder = candidate.filePath.deletingLastPathComponent().standardizedFileURL
                let parts = folder.pathComponents
                if parts.starts(with: rootParts) {
                    let relative = parts.dropFirst(rootParts.count).joined(separator: "/")
                    labels[candidate.id] = relative.isEmpty ? "Project folder" : relative
                } else {
                    labels[candidate.id] = folder.path
                }
            }
        }
        return labels
    }
}

/// Keeps the Detail screen bounded when an archive folder contains a large number
/// of alternate renders. A single screen only owns one small page; navigating the
/// page replaces those rows instead of mounting every candidate at once.
struct ArchivePreviewCandidatePage<Element> {
    let elements: [Element]
    let index: Int
    let pageCount: Int
    let totalCount: Int

    var hasPreviousPage: Bool { index > 0 }
    var hasNextPage: Bool { index + 1 < pageCount }
}

enum ArchivePreviewCandidatePagination {
    /// A detail page stays small enough that each candidate can retain a rich
    /// transport without making a large session laggy.
    static let defaultPageSize = 24

    static func page<Element>(
        from elements: [Element],
        requestedIndex: Int,
        pageSize: Int = defaultPageSize
    ) -> ArchivePreviewCandidatePage<Element> {
        let resolvedPageSize = max(pageSize, 1)

        let pageCount = max(1, (elements.count + resolvedPageSize - 1) / resolvedPageSize)
        let index = min(max(requestedIndex, 0), pageCount - 1)
        let start = min(index * resolvedPageSize, elements.count)
        let end = min(start + resolvedPageSize, elements.count)

        return ArchivePreviewCandidatePage(
            elements: Array(elements[start..<end]),
            index: index,
            pageCount: pageCount,
            totalCount: elements.count
        )
    }
}

/// NMH-054 fallback when byte size cannot be read: one honest check per
/// restore phase instead of a determinate-looking bar.
struct ProjectVaultRestorePhaseChecklist: View {
    let current: VaultRestorePhase

    private var phases: [VaultRestorePhase] { ProjectVaultRestoreProgress.checklistPhases }
    private var currentIndex: Int? { phases.firstIndex(of: current) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(phases, id: \.self) { phase in
                let index = phases.firstIndex(of: phase) ?? 0
                let done = currentIndex.map { index < $0 } ?? false
                let isCurrent = currentIndex.map { index == $0 } ?? false
                HStack(spacing: 6) {
                    Image(systemName: done ? "checkmark.circle.fill" : (isCurrent ? "arrow.triangle.2.circlepath" : "circle"))
                        .font(.system(size: 10, weight: .regular))
                        .foregroundStyle(done || isCurrent ? HubDesignSystem.Palette.accent : HubDesignSystem.Palette.textTertiary)
                    Text(ProjectVaultRestoreProgress(phase: phase).title)
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(isCurrent ? HubDesignSystem.Palette.textPrimary : HubDesignSystem.Palette.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(ProjectVaultRestoreProgress(phase: phase).title)\(done ? ", done" : (isCurrent ? ", in progress" : ", pending"))")
            }
        }
    }
}

/// Collaborator checkboxes for one song. The address book itself is edited
/// from the sidebar.
struct SongCollaboratorsSection: View {
    let collaborators: [Collaborator]
    let selectedIDs: [String]
    let onToggle: (Collaborator, Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
            HubSectionHeader("Collaborators")

            if collaborators.isEmpty {
                Text("Add collaborators under Library → Collaborators in the sidebar.")
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
            } else {
                ForEach(collaborators) { collaborator in
                    Toggle(collaborator.displayName, isOn: Binding(
                        get: { selectedIDs.contains(collaborator.id) },
                        set: { onToggle(collaborator, $0) }
                    ))
                }
            }
        }
    }
}

/// Main preview transport under the main project card: filename, play/pause
/// and convert.
struct SongMainPreviewRow: View {
    let label: String?
    let isPlaying: Bool
    let canPlay: Bool
    let canConvert: Bool
    let onPlay: () -> Void
    let onConvert: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(label ?? "No preview")
                .font(HubDesignSystem.Typography.caption())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .lineLimit(1).truncationMode(.middle)
                .help(label ?? "No preview")
            Spacer(minLength: 4)
            HubLabeledButton(icon: isPlaying ? "pause.fill" : "play.fill", label: isPlaying ? "Pause preview" : "Play preview", style: .ghost,
                isEnabled: canPlay, action: onPlay)
            HubIconButton(systemImage: "waveform.badge.plus", accessibilityLabel: "Convert preview",
                isEnabled: canConvert, action: onConvert)
        }
    }
}

/// Plugins tab: names from the latest project's plugin summary once the
/// section has been expanded (the summary is fetched on expand).
struct SongPluginsSection: View {
    let isExpanded: Bool
    let pluginNames: [String]?
    /// True only when a plugin read can still complete: the song has a latest
    /// CPR but its summary has not arrived yet. False for no-project (nil CPR)
    /// and for a finished empty read, which both stay on the quiet empty line.
    let isLoading: Bool

    /// The marker and subprocess readers can repeat a plugin used on several
    /// tracks; list each name once, in the order it first appeared.
    private var uniqueNames: [String] {
        var seen: Set<String> = []
        return (pluginNames ?? []).filter { seen.insert($0).inserted }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
            if isExpanded {
                let names = uniqueNames
                if !names.isEmpty {
                    ForEach(names, id: \.self) { name in
                        Text(name)
                            .font(HubDesignSystem.Typography.caption())
                            .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    }
                } else if isLoading {
                    Text("Loading plugin list…")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                } else {
                    Text("No plugin list available for this project.")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textTertiary)
                }
            }
        }
    }
}

/// Tabs of the song detail workspace, in strip order.
enum SongWorkspaceTab: String, CaseIterable {
    case versions = "Versions"
    case previews = "Previews"
    case info = "Song info"
    case plugins = "Plugins"
}

/// Underlined tab strip above the song workspace content.
struct SongWorkspaceTabStrip: View {
    @Binding var selection: SongWorkspaceTab

    var body: some View {
        HStack(spacing: 22) {
            ForEach(SongWorkspaceTab.allCases, id: \.self) { tab in
                Button { selection = tab } label: {
                    Text(tab.rawValue)
                        .font(HubDesignSystem.Typography.bodySmall().weight(selection == tab ? .semibold : .regular))
                        .foregroundStyle(selection == tab ? HubDesignSystem.Palette.textPrimary : HubDesignSystem.Palette.textSecondary)
                        .padding(.bottom, 12)
                        .overlay(alignment: .bottom) {
                            if selection == tab { Rectangle().frame(height: 2) }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == tab ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .overlay(alignment: .bottom) { Divider() }
    }
}
