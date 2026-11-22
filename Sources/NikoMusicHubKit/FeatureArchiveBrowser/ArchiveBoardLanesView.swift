import AppKit
import SwiftUI

/// The native row of workflow lanes.
struct ArchiveBoardLanesView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.layoutDirection) private var layoutDirection

    let columns: [ArchiveBoardColumn]
    @ObservedObject var viewModel: ArchiveLibraryStore
    let compactEmptyStages: Bool
    /// Called when a card or lane is clicked, so the board can reclaim keyboard focus.
    let onInteract: () -> Void
    /// The lane state reads the selection, the hidden-songs choice and the Vault cards and activity.
    @ObservedObject private var page: ArchivePageModel
    @ObservedObject private var browse: ArchiveBrowseModel
    private var vaultObserver: ArchiveVaultObserver

    init(columns: [ArchiveBoardColumn], viewModel: ArchiveLibraryStore, compactEmptyStages: Bool, onInteract: @escaping () -> Void) {
        self.columns = columns
        self.viewModel = viewModel
        self.compactEmptyStages = compactEmptyStages
        self.onInteract = onInteract
        _page = ObservedObject(wrappedValue: viewModel.page)
        _browse = ObservedObject(wrappedValue: viewModel.browse)
        vaultObserver = ArchiveVaultObserver(viewModel.vault)
    }

    @State private var scrolling = ArchiveBoardScrollController()

    var body: some View {
        let compactIDs = compactEmptyStages
            ? ArchiveBoardProjection.emptyColumnIDs(in: viewModel.songs, includeHidden: viewModel.browse.showHiddenSongs)
            : []
        let presentation = ArchiveBoardLanesPresentation(
            columns: columns, compactColumnIDs: compactIDs,
            colorScheme: colorScheme, reduceMotion: reduceMotion, layoutDirection: layoutDirection,
            state: ArchiveBoardLaneState(viewModel: viewModel)
        )
        ArchiveBoardHorizontalScroll(
            controller: scrolling, presentation: presentation, viewModel: viewModel,
            onInteract: onInteract
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Value inputs for the retained native columns. Equality uses the existing
/// shared-storage column comparisons, without reflecting through every song.
struct ArchiveBoardLanesPresentation: Equatable {
    let columns: [ArchiveBoardColumn]
    let compactColumnIDs: Set<String>
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    let layoutDirection: LayoutDirection
    let state: ArchiveBoardLaneState

}

enum ArchiveBoardLaneLayout {
    static let expandedWidth: CGFloat = 220
    static let compactWidth: CGFloat = 56
    static let spacing: CGFloat = 10
    /// Inset of a lane's header and rows from its edges.
    static let padding: CGFloat = 8
    /// Width of a row in an expanded lane, which the drag image matches.
    static let rowWidth = expandedWidth - 2 * padding

    static func documentWidth(columnIDs: [String], compactIDs: Set<String>) -> CGFloat {
        columnIDs.reduce(0) { $0 + (compactIDs.contains($1) ? compactWidth : expandedWidth) }
            + CGFloat(max(0, columnIDs.count - 1)) * spacing
    }
}

enum ArchiveBoardMotion {
    static let hover = Animation.easeOut(duration: 0.10)
    /// A song changing lanes. Both lanes' rows make room and close up, and the
    /// moved row fades in, at this slow pace and curve, so the board moves as
    /// one calm motion: a gentle start and a long, soft stop.
    static let move = 0.45
    static var moveCurve: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: 0.4, 0, 0.2, 1) }
    static let moveAnimation = Animation.timingCurve(0.4, 0, 0.2, 1, duration: move)
}
