import AppCore
import Foundation
import NikoMusicCore
import ProjectVaultRuntime
import SwiftUI

/// Kanban board over the current browse list: one column per workflow stage,
/// drag a card onto a column to change its status (recorded in status history).
struct ArchiveBoardView: View {
    @ObservedObject var viewModel: ArchiveLibraryStore
    @ObservedObject private var browse: ArchiveBrowseModel
    private var vaultObserver: ArchiveVaultObserver
    /// Opens the archive-root folder picker (owned by the browser shell).
    let onChooseRoot: () -> Void

    @AppStorage("hub.archive.compactEmptyStages") private var compactEmptyStages = false
    /// Owned by `ArchiveBrowserView` so a board → detail → board round trip
    /// does not re-project every column.
    @ObservedObject var projectionCache: ArchiveBoardProjectionCache
    @FocusState.Binding var keyboardFocus: ArchiveKeyboardFocus?

    /// Reading the cache is constant-time; `ArchiveBoardProjection.columns`
    /// only runs when the filtered-song publisher emits a changed input.
    private var columns: [ArchiveBoardColumn] {
        projectionCache.columns
    }

    init(
        viewModel: ArchiveLibraryStore,
        projectionCache: ArchiveBoardProjectionCache,
        onChooseRoot: @escaping () -> Void,
        keyboardFocus: FocusState<ArchiveKeyboardFocus?>.Binding
    ) {
        self.viewModel = viewModel
        self._browse = ObservedObject(wrappedValue: viewModel.browse)
        self.vaultObserver = ArchiveVaultObserver(viewModel.vault)
        self.projectionCache = projectionCache
        self.onChooseRoot = onChooseRoot
        self._keyboardFocus = keyboardFocus
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            if viewModel.showsArchiveAccessRecovery {
                EmptyView()
            } else if viewModel.songs.isEmpty {
                ArchiveBoardEmptyState(
                    isScanning: viewModel.isScanning,
                    onChooseRoot: onChooseRoot,
                    onOpenListView: { viewModel.setBrowseLayout(list: true) }
                )
                .padding(.top, HubToolLayout.sectionSpacing)
            } else {
                ArchiveBoardLanesView(
                    columns: columns,
                    viewModel: viewModel,
                    compactEmptyStages: compactEmptyStages,
                    onInteract: { claimBoardKeyboardFocus() }
                )
                .padding(.top, HubToolLayout.sectionSpacing)
                .simultaneousGesture(TapGesture().onEnded {
                    // Clicking a card returns keyboard control to the board;
                    // otherwise the AppKit search editor can keep Space as text.
                    claimBoardKeyboardFocus()
                })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Selection publishes on the same view model but never emits on this
        // property publisher, so it cannot trigger a full board re-projection.
        .onReceive(viewModel.browse.$filteredSongs) { songs in
            projectionCache.refresh(with: songs, preservingOrder: viewModel.browse.isSearching)
        }
    }

    private var header: some View {
        HubPageHeader("Board") {
            if viewModel.isScanning {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Scanning archive…")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    HubLabeledButton(
                        icon: "xmark",
                        label: CancelCopy.cancelScan,
                        style: .secondary,
                        help: CancelCopy.cancelScan
                    ) {
                        viewModel.cancelScan()
                    }
                }
            }
        } trailing: {
            ArchiveBoardSearchField(
                input: viewModel.browse.searchInput,
                onEdit: { query in handleSearchEdit(query) },
                isDisabled: viewModel.songs.isEmpty,
                keyboardFocus: $keyboardFocus
            )
            .frame(maxWidth: 240)

            if viewModel.vault.canBrowseArchivedProjects {
                HubIconButton(
                    systemImage: "archivebox",
                    accessibilityLabel: viewModel.vault.observation.showsArchivedProjects ? "Hide archived songs" : "Show archived songs",
                    help: viewModel.vault.observation.showsArchivedProjects
                        ? "Hide archived songs"
                        : "Show \(viewModel.vault.observation.archivedCount) archived \(CountCopy.noun(for: viewModel.vault.observation.archivedCount, "song"))",
                    isSelected: viewModel.vault.observation.showsArchivedProjects,
                    isToggle: true
                ) {
                    viewModel.vault.setShowArchivedProjects(!viewModel.vault.observation.showsArchivedProjects)
                }
            }

            HubIconButton(
                systemImage: "folder.badge.plus",
                accessibilityLabel: "Add archive folder",
                help: "Add archive folder"
            ) {
                onChooseRoot()
            }
        }
    }

    /// Both card clicks and empty-lane clicks hand keyboard control back to
    /// the board so Space and the arrow keys act on the selection.
    private func claimBoardKeyboardFocus() {
        ArchiveShortcutFocusPolicy.claimArchiveKeyFocus()
        keyboardFocus = .archive
    }

    private func handleSearchEdit(_ query: String) {
        if query.isEmpty {
            viewModel.browse.clearSearch()
        } else {
            viewModel.browse.setSearchQuery(query)
        }
    }
}

/// Roots and scanning live in the list layout's sidebar, so an empty
/// archive points there instead of showing eight bare columns.
struct ArchiveBoardEmptyState: View {
    let isScanning: Bool
    let onChooseRoot: () -> Void
    let onOpenListView: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                isScanning ? "Scanning your archive" : "No songs on the board",
                systemImage: isScanning ? "arrow.triangle.2.circlepath" : "music.note.list"
            )
            .font(HubDesignSystem.Typography.bodySmall().weight(.semibold))
            .foregroundStyle(HubDesignSystem.Palette.textPrimary)
            if isScanning {
                Text("Big folders can take a few minutes. Songs from earlier scans stay visible.")
                    .font(HubDesignSystem.Typography.caption())
                    .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !isScanning {
                HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                    HubLabeledButton(
                        icon: "folder.badge.plus",
                        label: "Add Archive Folder",
                        style: .primary
                    ) {
                        onChooseRoot()
                    }
                    HubLabeledButton(
                        icon: "list.bullet",
                        label: "Open List View",
                        style: .ghost
                    ) {
                        onOpenListView()
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: 420, alignment: .leading)
        .hubCard(cornerRadius: HubDesignSystem.Radius.row)
    }
}

struct ArchiveBoardCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let song: Song
    let isSelected: Bool
    /// A value, not the session: every row observing the session ran again for each selection.
    let playback: ArchivePreviewRowState
    let vaultPresentation: ProjectVaultCardPresentation?
    var vaultActivityMessage: String? = nil
    let onSelect: () -> Void
    let onOpenDetail: () -> Void
    let onProjectVaultPrimaryAction: (() -> Void)?
    var onPlay: (() -> Void)?
    var onOpenProject: (() -> Void)? = nil
    var onRevealInFinder: (() -> Void)? = nil
    var canRevealInFinder: Bool = false
    var onWorkflowStatusChange: ((ProjectWorkflowStatus?) -> Void)? = nil

    @State private var isHovered = false

    private var allowsWorkflowMutation: Bool {
        vaultPresentation?.allowsWorkflowMutation ?? true
    }

    /// Board songs are rows, not cards: the selected row takes the full
    /// selection pill, the row under the pointer half of it (the sidebar's
    /// rule). The lane draws the hairlines between rows.
    private var rowFillOpacity: Double { isSelected ? 1 : isHovered ? 0.5 : 0 }

    /// The play glyph shows on the row under the pointer, the selected row and
    /// the song the preview holds. Elsewhere the button keeps its place and its
    /// accessibility element; only the glyph is hidden.
    private var showsPlayGlyph: Bool { isHovered || isSelected || playback.isLoaded }

    /// Leading text inset of a row; the lane's hairlines start here too.
    static let rowInset: CGFloat = 10
    static let rowPadding = EdgeInsets(top: 9, leading: rowInset, bottom: 9, trailing: 4)
    static let playTarget: CGFloat = 32

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ArchiveBoardRowText(song: song)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { performInteraction(.singleClick) }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { _ in
                        performInteraction(.doubleClick)
                    })
                if !song.displayScanWarnings().isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(HubDesignSystem.Palette.warning)
                        .help(song.displayScanWarnings().joined(separator: " "))
                        .accessibilityHidden(true)
                }
                if song.mainPreviewURL != nil, onPlay != nil {
                    ArchiveCardPlayButton(
                        title: song.effectiveDisplayTitle,
                        isPlaying: playback.isPlaying,
                        isLoaded: playback.isLoaded,
                        isEnabled: !playback.captureActive,
                        size: Self.playTarget,
                        showsGlyph: showsPlayGlyph
                    ) {
                        playPreview()
                    }
                } else if song.mainPreviewURL == nil {
                    // In the play button's slot, so every row has the same height.
                    Image(systemName: "speaker.slash").help("No preview")
                        .frame(width: Self.playTarget, height: Self.playTarget)
                }
            }

            if let vaultPresentation, vaultPresentation.state != .active || vaultPresentation.isVerifiedCopy || vaultPresentation.primaryAction == .freeUpSpace || vaultActivityMessage != nil {
                ArchiveBoardCardVaultRow(
                    presentation: vaultPresentation,
                    activityMessage: vaultActivityMessage,
                    onPrimaryAction: onProjectVaultPrimaryAction
                )
            }
        }
        .padding(Self.rowPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous)
                .fill(HubDesignSystem.Palette.selection.opacity(rowFillOpacity))
                // The hairline under this row stays outside the pill.
                .padding(.bottom, 1)
                .animation(reduceMotion ? nil : ArchiveBoardMotion.hover,
                           value: rowFillOpacity)
        }
        .contentShape(Rectangle())
        // The title area owns double-click; transport clicks must never open detail.
        .onTapGesture {
            performInteraction(.singleClick)
        }
        .onHover { inside in
            if isHovered != inside { isHovered = inside }
        }
        .contextMenu {
            SongItemCommands(
                song: song,
                isPreviewPlaying: playback.isPlaying,
                captureActive: playback.captureActive,
                canRevealInFinder: canRevealInFinder,
                allowsWorkflowMutation: allowsWorkflowMutation,
                onOpenProject: { onOpenProject?() },
                onPlayPreview: playPreview,
                onRevealInFinder: { onRevealInFinder?() },
                onWorkflowStatusChange: onWorkflowStatusChange
            )
        }
        .modifier(ArchiveBoardCardDragModifier(song: song, isEnabled: allowsWorkflowMutation))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(song.effectiveDisplayTitle)
        .accessibilityValue(SongCardAccessibility.warningValue(song: song))
        .accessibilityHint("Press to select. Use Open song detail to view details.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(.default) {
            performInteraction(.accessibilityDefault)
        }
        .accessibilityAction(named: "Open song detail") {
            performInteraction(.accessibilityOpenDetail)
        }
        .modifier(SongWorkflowAccessibilityActions(
            enabled: allowsWorkflowMutation && onWorkflowStatusChange != nil,
            onSelect: { onWorkflowStatusChange?($0) }
        ))
    }

    private func performInteraction(_ activation: ArchiveBoardCardInteractionPolicy.Activation) {
        switch ArchiveBoardCardInteractionPolicy.action(for: activation) {
        case .select:
            onSelect()
        case .openDetail:
            onOpenDetail()
        }
    }

    private func playPreview() {
        onPlay?()
    }
}

/// What a board row says: the song's title, nothing else (versions and stems
/// are on the song's page). The row and its drag image both draw it, so the
/// image you drag is the row you see.
struct ArchiveBoardRowText: View {
    let song: Song

    var body: some View {
        Text(song.effectiveDisplayTitle)
            .font(HubDesignSystem.Typography.bodySmall().weight(.medium))
            .foregroundStyle(HubDesignSystem.Palette.textPrimary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
    }
}

private struct ArchiveBoardCardDragModifier: ViewModifier {
    let song: Song
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.draggable(song.id) {
                ArchiveBoardDragPreview(song: song)
            }
        } else {
            content
        }
    }
}

/// Keeps the interaction contract testable without making a gesture recognizer
/// wait on another recognizer's failure. The single-click gesture owns preview
/// selection; the simultaneous double-click gesture owns detail navigation.
enum ArchiveBoardCardInteractionPolicy {
    enum Activation: Equatable {
        case singleClick
        case doubleClick
        case accessibilityDefault
        case accessibilityOpenDetail
    }

    enum Action: Equatable {
        case select
        case openDetail
    }

    static func action(for activation: Activation) -> Action {
        switch activation {
        case .singleClick, .accessibilityDefault:
            .select
        case .doubleClick, .accessibilityOpenDetail:
            .openDetail
        }
    }
}

/// The drag image of a board row: the row itself (the same text, marks and
/// insets at the same width) on the selection pill over the lane's surface,
/// opaque so it reads over anything while it moves. It has no hover state,
/// buttons or observed model, so the lifted row doesn't capture an in-flight
/// hover animation or change its contents while it moves.
struct ArchiveBoardDragPreview: View {
    let song: Song

    var body: some View {
        HStack(spacing: 8) {
            ArchiveBoardRowText(song: song)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !song.displayScanWarnings().isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(HubDesignSystem.Palette.warning)
            }
            if song.mainPreviewURL != nil {
                // The play button's place; a landed row shows no glyph there.
                Color.clear.frame(width: ArchiveBoardCardView.playTarget, height: ArchiveBoardCardView.playTarget)
            } else {
                Image(systemName: "speaker.slash")
                    .frame(width: ArchiveBoardCardView.playTarget, height: ArchiveBoardCardView.playTarget)
            }
        }
        .padding(ArchiveBoardCardView.rowPadding)
        .frame(width: ArchiveBoardLaneLayout.rowWidth, alignment: .leading)
        .background {
            ZStack {
                HubDesignSystem.Palette.surface
                HubDesignSystem.Palette.selection
            }
            .clipShape(RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous))
            .padding(.bottom, 1)
        }
    }
}

/// Same quiet inset search style as the sidebar — the sidebar is hidden
/// while the board owns the page, so search must live here too.
struct ArchiveBoardSearchField: View {
    let input: ArchiveSearchInput
    let onEdit: @MainActor @Sendable (String) -> Void
    let isDisabled: Bool
    @FocusState.Binding var keyboardFocus: ArchiveKeyboardFocus?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(HubDesignSystem.Palette.textTertiary)
            ArchiveSearchTextField(
                input: input,
                onEdit: onEdit,
                isDisabled: isDisabled,
                keyboardFocus: $keyboardFocus
            )
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .hubSurface(.field, cornerRadius: HubDesignSystem.Radius.row)
    }
}
