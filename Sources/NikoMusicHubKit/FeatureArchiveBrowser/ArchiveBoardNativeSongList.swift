import AppKit
import Combine
import NikoMusicCore
import SwiftUI

/// The lane's scrolling boundary. AppKit owns row reuse and the document
/// extent; each realized row renders the existing SwiftUI card unchanged.
struct ArchiveBoardNativeSongList: NSViewRepresentable {
    let songs: [Song]
    let selectedSongID: String?
    let vaultPresentations: [String: ProjectVaultCardPresentation]
    let vaultActivity: [String: String]
    let viewModel: ArchiveLibraryStore
    let dropLayout: ArchiveBoardDropLayout
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    var isBoardVisible = true
    var onInteract: () -> Void = {}
    var boardScroll: ArchiveBoardScrollController? = nil

    func makeNSView(context: Context) -> ArchiveBoardNativeSongListView {
        let view = ArchiveBoardNativeSongListView()
        view.apply(self, animated: false)
        return view
    }

    func updateNSView(_ view: ArchiveBoardNativeSongListView, context: Context) {
        view.apply(self, animated: context.transaction.animation != nil && !reduceMotion)
    }

    /// The lane's scroller fills the height the lane gives it. Without this, SwiftUI measured the
    /// scroller and its table through a temporary Auto Layout engine on every update of the lane.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ArchiveBoardNativeSongListView, context: Context) -> CGSize? {
        let width = proposal.width ?? nsView.bounds.width
        let height = proposal.height ?? nsView.bounds.height
        return CGSize(width: width.isFinite ? width : nsView.bounds.width,
                      height: height.isFinite ? height : nsView.bounds.height)
    }
}

final class ArchiveBoardNativeSongListView: NSScrollView, NSTableViewDataSource, NSTableViewDelegate {
    private let table = ArchiveBoardCardTable()
    private var input: ArchiveBoardNativeSongList?
    /// The preview transport the rows show. The list reads it from the session itself and refreshes
    /// only the rows whose state changed: when every row observed the session, a selection (which a
    /// paused transport follows) ran every realized row on the board again.
    private var transport = ArchivePreviewTransport()
    private var transportObservation: AnyCancellable?
    private var rowByID: [String: Int] = [:]
    private var wasBoardVisible = true
    private var documentHeight: CGFloat = 0
    private var correctionPending = false
    private var enteringIDs: Set<String> = []
    private var entranceGeneration: UInt64 = 0
    /// True when the last change came while an open context menu (event tracking) or the keyboard focus could hold
    /// a card: a card that shows another song is then built again, so a held action cannot act on that song.
    private var rebuildsCards = false
    private let interaction = ArchiveBoardNativeCardInteraction()
    private static let cellID = NSUserInterfaceItemIdentifier("archive-board-card")
    private static let rowID = NSUserInterfaceItemIdentifier("archive-board-row")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        hasHorizontalScroller = false
        horizontalScrollElasticity = .none
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        table.style = .plain
        table.backgroundColor = .clear
        table.headerView = nil
        table.focusRingType = .none
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        // The estimate for a row that is not measured yet. It is the height of a plain card: AppKit moves the
        // scroll position by the difference, which left a gap above the first card near the top of a lane.
        table.rowHeight = 50
        table.usesAutomaticRowHeights = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: Self.cellID)
        column.minWidth = 0
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.dataSource = self
        table.delegate = self
        documentView = table
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var acceptsFirstResponder: Bool { false }

    // Routing preserves the event and leaves all movement to AppKit. Keep
    // native responsive scrolling enabled despite overriding scrollWheel.
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    override func scrollWheel(with event: NSEvent) {
        if input?.boardScroll?.routeHorizontalWheel(event) == true { return }
        super.scrollWheel(with: event)
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        let height = documentView?.frame.height ?? 0
        let shrank = height < documentHeight - 0.5
        documentHeight = height
        super.reflectScrolledClipView(clipView)
        guard shrank, !correctionPending else { return }
        correctionPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.correctionPending = false
            let clip = self.contentView
            let constrained = clip.constrainBoundsRect(clip.bounds)
            if clip.bounds.minY > constrained.minY + 0.5 {
                clip.scroll(to: constrained.origin)
                self.reflectScrolledClipView(clip)
            }
        }
    }

    func apply(_ next: ArchiveBoardNativeSongList, animated: Bool) {
        let old = input
        let oldRows = rowByID
        input = next
        if old?.viewModel !== next.viewModel {
            // Sends the current transport at once; a new owner refreshes every realized row below anyway.
            transportObservation = next.viewModel.previewSession.transportChanges
                .sink { [weak self] in self?.showTransport($0) }
        }
        next.dropLayout.nativeList = self
        interaction.perform = next.onInteract
        if wasBoardVisible && !next.isBoardVisible {
            var top = contentView.bounds
            top.origin = .zero
            contentView.scroll(to: contentView.constrainBoundsRect(top).origin)
            reflectScrolledClipView(contentView)
        }
        // The rows stay in the window behind a song detail, so nothing tells them where the pointer went.
        if !wasBoardVisible && next.isBoardVisible {
            DispatchQueue.main.async { [weak self] in self?.renewCardsAtPointer() }
        }
        wasBoardVisible = next.isBoardVisible
        let nextIDs = next.songs.map(\.id)
        let oldIDs = old?.songs.map(\.id) ?? []
        var reloaded = false
        var replacedInPlace = false
        rebuildsCards = RunLoop.current.currentMode == .eventTracking || cardHasKeyboardFocus
        if oldIDs != nextIDs {
            rowByID = Dictionary(nextIDs.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
            // Only an animated change needs the sets: a search or a filter change is not animated
            // and goes from thousands of rows to a few, so it reloads without hashing every id twice.
            var oldSet: Set<String> = []
            var newSet: Set<String> = []
            var keepsOrder = false
            var move: (from: Int, to: Int)?
            if animated, old != nil {
                oldSet = Set(oldIDs)
                newSet = Set(nextIDs)
                keepsOrder = oldIDs.filter { newSet.contains($0) } == nextIDs.filter { oldSet.contains($0) }
                if !keepsOrder, oldSet == newSet { move = Self.singleMove(from: oldIDs, to: nextIDs) }
            }
            if let move {
                // A song placed elsewhere in its own lane slides there.
                enteringIDs = []
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = ArchiveBoardMotion.move
                    context.timingFunction = ArchiveBoardMotion.moveCurve
                    table.moveRow(at: move.from, to: move.to)
                }
            } else if keepsOrder {
                enteringIDs = newSet.subtracting(oldSet)
                entranceGeneration &+= 1
                let generation = entranceGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + ArchiveBoardMotion.move) { [weak self] in
                    guard let self, self.entranceGeneration == generation else { return }
                    self.enteringIDs = []
                }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = ArchiveBoardMotion.move
                    context.timingFunction = ArchiveBoardMotion.moveCurve
                    table.beginUpdates()
                    table.removeRows(at: IndexSet(oldIDs.indices.filter { !newSet.contains(oldIDs[$0]) }), withAnimation: .effectFade)
                    table.insertRows(at: IndexSet(nextIDs.indices.filter { !oldSet.contains(nextIDs[$0]) }), withAnimation: .effectGap)
                    table.endUpdates()
                }
            } else if !animated, old != nil, let edit = Self.smallEdit(from: oldIDs, to: nextIDs) {
                // A status change from a menu, the detail or a key: the other rows stay as they
                // are, with their measured heights, instead of building every visible card again.
                enteringIDs = []
                table.beginUpdates()
                table.removeRows(at: IndexSet(edit.removed), withAnimation: [])
                table.insertRows(at: IndexSet(edit.inserted), withAnimation: [])
                table.endUpdates()
            } else if !animated, old != nil, !rebuildsCards {
                // A search, a filter or a sort: the rows stay where they are and show other songs. A reload takes
                // every row out of the window, which ends its SwiftUI graph; building 84 rows again took about
                // 380 ms, and giving them other songs about 25 ms.
                enteringIDs = []
                replacedInPlace = true
                let kept = min(oldIDs.count, nextIDs.count)
                table.beginUpdates()
                table.removeRows(at: IndexSet(kept..<oldIDs.count), withAnimation: [])
                table.insertRows(at: IndexSet(kept..<nextIDs.count), withAnimation: [])
                table.endUpdates()
                // The card now under a resting pointer gets its hover without a mouse move.
                DispatchQueue.main.async { [weak self] in self?.renewCardsAtPointer() }
            } else {
                enteringIDs = []
                table.reloadData()
                reloaded = true
            }
        }
        // Refresh every realized row, including selection, playback owner,
        // metadata, Vault activity and the color scheme. A realized row can be out
        // of view (the board scrolled the lane sideways, or a song detail hides the
        // board) and is shown again as it is, so visibility must not decide. Rows
        // not realized read the latest input when AppKit asks for them; no old Song
        // values are cached in cells.
        guard !reloaded, let old else { return }
        let selectedRow = next.selectedSongID.flatMap { rowByID[$0] }
        /// The song the row's card showed until now; nil for a row that was not there.
        func shownSong(row: Int, song: Song) -> Song? {
            if replacedInPlace { return old.songs.indices.contains(row) ? old.songs[row] : nil }
            return oldRows[song.id].map { old.songs[$0] }
        }
        // Rows that show other songs start again from the estimated height, as after a reload.
        var changedHeights = replacedInPlace ? IndexSet(next.songs.indices) : IndexSet()
        if !replacedInPlace, !old.songs.equalsConcurrently(next.songs) {
            for (row, song) in next.songs.enumerated() {
                if oldRows[song.id].map({ old.songs[$0] }) != song { changedHeights.insert(row) }
            }
        }
        if !replacedInPlace, old.vaultPresentations != next.vaultPresentations || old.vaultActivity != next.vaultActivity {
            for (row, song) in next.songs.enumerated() where
                old.vaultPresentations[song.id] != next.vaultPresentations[song.id]
                    || old.vaultActivity[song.id] != next.vaultActivity[song.id] {
                changedHeights.insert(row)
            }
        }
        table.enumerateAvailableRowViews { rowView, row in
            guard next.songs.indices.contains(row) else { return }
            (rowView as? ArchiveBoardCardRow)?.showsSeparator =
                Self.showsSeparator(below: row, count: next.songs.count, selectedRow: selectedRow)
            let song = next.songs[row]
            let previousSong = shownSong(row: row, song: song)
            // A row added in place was built from `next` just now.
            if replacedInPlace, previousSong == nil { return }
            if replacedInPlace { (rowView as? ArchiveBoardCardRow)?.clearLandedMark() }
            let contentChanged = previousSong != song
                || old.vaultPresentations[song.id] != next.vaultPresentations[song.id]
                || old.vaultActivity[song.id] != next.vaultActivity[song.id]
            let selectionChanged = (old.selectedSongID == song.id) != (next.selectedSongID == song.id)
            guard contentChanged || selectionChanged || old.viewModel !== next.viewModel
                    || old.colorScheme != next.colorScheme || old.reduceMotion != next.reduceMotion
                    || old.boardScroll !== next.boardScroll else { return }
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell {
                cell.setCard(card(at: row), colorScheme: next.colorScheme,
                             interaction: interaction, width: table.tableColumns[0].width,
                             reduceMotion: next.reduceMotion, rebuilt: rebuildsCards)
            }
            if contentChanged { changedHeights.insert(row) }
        }
        guard !changedHeights.isEmpty else { return }
        if replacedInPlace {
            // At once, as after a reload: the table would slide the rows to their new heights under other titles.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: changedHeights)
            }
        } else {
            table.noteHeightOfRows(withIndexesChanged: changedHeights)
        }
    }

    private var cardHasKeyboardFocus: Bool {
        guard let focused = window?.firstResponder as? NSView else { return false }
        return focused !== table && focused.isDescendant(of: table)
    }

    /// Builds the card the pointer left and the one it rests on now again, as when the rows were put back into the
    /// window: the first has no hover any more, the second gets it without a mouse move.
    private func renewCardsAtPointer() {
        // A click, a drag or a menu that started in the meantime keeps its card.
        guard let input, let window, NSEvent.pressedMouseButtons == 0, RunLoop.current.currentMode != .eventTracking else { return }
        let pointer = table.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let pointed = table.visibleRect.contains(pointer) ? table.row(at: pointer) : -1
        table.enumerateAvailableRowViews { _, row in
            guard input.songs.indices.contains(row),
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell,
                  row == pointed || cell.hover.isInside else { return }
            cell.dropHost()
            cell.setCard(card(at: row), colorScheme: input.colorScheme, interaction: interaction,
                         width: table.tableColumns[0].width, reduceMotion: input.reduceMotion)
        }
    }

    /// Refreshes the realized rows whose transport state changed: the song loaded before and after,
    /// or every row when a recording starts or ends.
    private func showTransport(_ next: ArchivePreviewTransport) {
        let old = transport
        transport = next
        guard old != next, let input else { return }
        table.enumerateAvailableRowViews { _, row in
            guard input.songs.indices.contains(row) else { return }
            let id = input.songs[row].id
            guard old.row(for: id) != next.row(for: id),
                  let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell else { return }
            cell.setCard(card(at: row), colorScheme: input.colorScheme, interaction: interaction,
                         width: table.tableColumns[0].width, reduceMotion: input.reduceMotion)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { input?.songs.count ?? 0 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let input, input.songs.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: Self.cellID, owner: nil) as? ArchiveBoardCardCell) ?? ArchiveBoardCardCell()
        cell.identifier = Self.cellID
        cell.setCard(card(at: row), colorScheme: input.colorScheme,
                     insertionAnimated: enteringIDs.contains(input.songs[row].id), interaction: interaction,
                     width: table.tableColumns[0].width, reduceMotion: input.reduceMotion, rebuilt: rebuildsCards)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = (tableView.makeView(withIdentifier: Self.rowID, owner: nil) as? ArchiveBoardCardRow) ?? ArchiveBoardCardRow()
        view.identifier = Self.rowID
        if let input {
            view.showsSeparator = Self.showsSeparator(
                below: row, count: input.songs.count,
                selectedRow: input.selectedSongID.flatMap { rowByID[$0] })
        }
        return view
    }

    /// A hairline between two rows, but none under the last row and none
    /// touching the selected row, whose pill stands on its own.
    static func showsSeparator(below row: Int, count: Int, selectedRow: Int?) -> Bool {
        row < count - 1 && selectedRow != row && selectedRow != row + 1
    }

    /// The rows to remove from `old` and then insert for `next` when one or two rows at one place
    /// differ (a song left or joined the lane); nil for a larger change.
    static func smallEdit(from old: [String], to next: [String]) -> (removed: Range<Int>, inserted: Range<Int>)? {
        guard abs(old.count - next.count) <= 2 else { return nil }
        let shorter = min(old.count, next.count)
        var head = 0
        while head < shorter, old[head] == next[head] { head += 1 }
        var tail = 0
        while tail < shorter - head, old[old.count - 1 - tail] == next[next.count - 1 - tail] { tail += 1 }
        let removed = head..<(old.count - tail), inserted = head..<(next.count - tail)
        return removed.count + inserted.count <= 2 ? (removed, inserted) : nil
    }

    /// The one row that moved when `next` is `old` with a single song placed
    /// elsewhere (a drop in its own lane); nil for any other change.
    static func singleMove(from old: [String], to next: [String]) -> (from: Int, to: Int)? {
        guard old.count == next.count,
              let first = old.indices.first(where: { old[$0] != next[$0] }),
              let last = old.indices.last(where: { old[$0] != next[$0] }) else { return nil }
        if old[first] == next[last], old[(first + 1)...last].elementsEqual(next[first..<last]) {
            return (first, last)
        }
        if old[last] == next[first], old[first..<last].elementsEqual(next[(first + 1)...last]) {
            return (last, first)
        }
        return nil
    }

    // MARK: Placing a drop

    private lazy var insertionLine: NSView = {
        let line = NSView()
        line.wantsLayer = true
        line.layer?.cornerRadius = 1
        line.isHidden = true
        return line
    }()

    /// Where a drop at `windowPoint` lands among the lane's rows: the row
    /// under the pointer, or the one after it below the row's middle.
    func insertionIndex(at windowPoint: NSPoint) -> Int {
        let point = table.convert(windowPoint, from: nil)
        let count = table.numberOfRows
        guard count > 0 else { return 0 }
        let row = table.row(at: point)
        guard row >= 0 else { return point.y < table.rect(ofRow: 0).minY ? 0 : count }
        return point.y < table.rect(ofRow: row).midY ? row : row + 1
    }

    /// Shows the line where a drop lands (nil hides it), and scrolls a long
    /// lane when the pointer nears its top or bottom edge.
    func showInsertion(at index: Int?, windowPoint: NSPoint?) {
        if let windowPoint { scrollTowardEdge(near: table.convert(windowPoint, from: nil)) }
        guard let index else {
            insertionLine.isHidden = true
            return
        }
        let count = table.numberOfRows
        let y: CGFloat
        if count == 0 {
            y = 0
        } else if index < count {
            y = table.rect(ofRow: index).minY
        } else {
            y = table.rect(ofRow: count - 1).maxY
        }
        let inset = ArchiveBoardCardView.rowInset
        let frame = NSRect(x: inset, y: y - 1, width: max(0, table.bounds.width - 2 * inset), height: 2)
        if insertionLine.superview !== table { table.addSubview(insertionLine) }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            insertionLine.layer?.backgroundColor = NSColor(HubDesignSystem.Palette.accent).cgColor
        }
        if insertionLine.isHidden {
            insertionLine.frame = frame
            insertionLine.isHidden = false
        } else if insertionLine.frame != frame {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = ArchiveBoardMotion.moveCurve
                insertionLine.animator().frame = frame
            }
        }
    }

    private func scrollTowardEdge(near point: NSPoint) {
        let visible = contentView.bounds
        let edge: CGFloat = 28
        let step: CGFloat
        if point.y < visible.minY + edge {
            step = -8
        } else if point.y > visible.maxY - edge {
            step = 8
        } else {
            return
        }
        var origin = visible.origin
        origin.y += step
        contentView.scroll(to: contentView.constrainBoundsRect(NSRect(origin: origin, size: visible.size)).origin)
        reflectScrolledClipView(contentView)
    }

    /// Brings a dropped song's row into sight, at the pace the lanes move,
    /// where its row fades in, and marks it with the landed pill. Lanes sort
    /// by recent activity, so a drop can land far from where it was let go.
    /// A selected row has its pill already.
    func revealDroppedSong(songID: String, reduceMotion: Bool) {
        guard let row = rowByID[songID] else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : ArchiveBoardMotion.move
            context.timingFunction = ArchiveBoardMotion.moveCurve
            context.allowsImplicitAnimation = !reduceMotion
            table.scrollRowToVisible(row)
        }
        if input?.selectedSongID != songID {
            (table.rowView(atRow: row, makeIfNecessary: true) as? ArchiveBoardCardRow)?.markLanded(reduceMotion: reduceMotion)
        }
    }

    func cardFrame(for id: String) -> CGRect? {
        guard let row = rowByID[id],
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? ArchiveBoardCardCell else { return nil }
        var ancestor = superview
        while let view = ancestor {
            if view is any ArchiveBoardColumnFrameSpace { return cell.cardFrame(in: view) }
            ancestor = view.superview
        }
        return nil
    }

    private func card(at row: Int) -> ArchiveBoardSongCard {
        guard let input else { preconditionFailure("A row requires current input") }
        let song = input.songs[row]
        return ArchiveBoardSongCard(
            song: song,
            isSelected: input.selectedSongID == song.id,
            playback: transport.row(for: song.id),
            vaultPresentation: input.vaultPresentations[song.id],
            vaultActivityMessage: input.vaultActivity[song.id],
            viewModel: input.viewModel
        )
    }
}

private final class ArchiveBoardCardTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

/// Draws only the hairline under its row; the list decides which rows have
/// one. AppKit drawing keeps the line out of the SwiftUI row, and the
/// separator color resolves from the window's appearance.
final class ArchiveBoardCardRow: NSTableRowView {
    var showsSeparator = false {
        didSet { if showsSeparator != oldValue { needsDisplay = true } }
    }

    private var landedMark: NSView?
    var showsLandedMark: Bool { landedMark != nil }
    static let landedFade: TimeInterval = 0.8

    /// The selection pill drawn like the SwiftUI one (color, corner, bottom
    /// inset) under the row's content. It fades in with the dropped row, then
    /// out, so the eye finds the song in its new place.
    func markLanded(reduceMotion: Bool) {
        landedMark?.removeFromSuperview()
        var frame = bounds
        frame.size.height -= 1
        if !isFlipped { frame.origin.y += 1 }
        let mark = NSView(frame: frame)
        mark.autoresizingMask = [.width, .height]
        mark.wantsLayer = true
        mark.layer?.cornerRadius = HubDesignSystem.Radius.row
        mark.layer?.cornerCurve = .continuous
        effectiveAppearance.performAsCurrentDrawingAppearance {
            mark.layer?.backgroundColor = NSColor(HubDesignSystem.Palette.selection).cgColor
        }
        mark.alphaValue = reduceMotion ? 1 : 0
        addSubview(mark, positioned: .below, relativeTo: nil)
        landedMark = mark
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduceMotion ? 0 : ArchiveBoardMotion.move
            context.timingFunction = ArchiveBoardMotion.moveCurve
            mark.animator().alphaValue = 1
        } completionHandler: { [weak self, weak mark] in
            MainActor.assumeIsolated { self?.fadeOutLandedMark(mark) }
        }
    }

    private func fadeOutLandedMark(_ mark: NSView?) {
        guard let mark, mark === landedMark else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.landedFade
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            mark.animator().alphaValue = 0
        } completionHandler: { [weak self, weak mark] in
            MainActor.assumeIsolated {
                mark?.removeFromSuperview()
                if let self, self.landedMark === mark { self.landedMark = nil }
            }
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        clearLandedMark()
    }

    /// The row shows another song now.
    func clearLandedMark() {
        landedMark?.removeFromSuperview()
        landedMark = nil
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showsSeparator else { return }
        let inset = ArchiveBoardCardView.rowInset
        let y = isFlipped ? bounds.maxY - 1 : bounds.minY
        NSColor(HubDesignSystem.Palette.separator).setFill()
        NSRect(x: bounds.minX + inset, y: y, width: max(0, bounds.width - 2 * inset), height: 1).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class ArchiveBoardCardCell: NSTableCellView {
    private var host: NSHostingController<ArchiveBoardCardContent>?
    private var heightConstraint: NSLayoutConstraint?
    private var measuredWidth: CGFloat = 0
    private var needsMeasurement = true
    /// Changes when the card must be built again; see `setCard`.
    private var generation = 0
    let hover = ArchiveBoardCardHover()
    /// True once VoiceOver, Voice Control, Full Keyboard Access or another client asked for the card's elements. It may
    /// hold one and act on it at any time, also after the cell was reused, so the cell then builds each song's card new.
    private var accessibilityWasRead = false

    override func accessibilityChildren() -> [Any]? {
        accessibilityWasRead = true
        return super.accessibilityChildren()
    }

    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        MainActor.assumeIsolated { accessibilityWasRead = true }
        return super.accessibilityHitTest(point)
    }

    var displayedContent: ArchiveBoardCardContent? { host?.rootView }

    func setCard(_ card: ArchiveBoardSongCard, colorScheme: ColorScheme,
                 insertionAnimated: Bool = false, interaction: ArchiveBoardNativeCardInteraction, width: CGFloat,
                 reduceMotion: Bool = false, rebuilt: Bool = false) {
        let showsOtherSong = displayedContent.map { $0.card.song.id != card.song.id } ?? false
        if insertionAnimated || showsOtherSong && (rebuilt || holdsState(for: card)) { generation += 1 }
        let content = ArchiveBoardCardContent(card: card, colorScheme: colorScheme,
                                             insertionAnimated: insertionAnimated, interaction: interaction,
                                             reduceMotion: reduceMotion, generation: generation, hover: hover)
        if let host {
            host.rootView = content
        } else {
            let host = NSHostingController(rootView: content)
            // We supply the measured width and natural height. The default
            // min/ideal/max proposals would repeat those layout measurements.
            host.sizingOptions = []
            let hosted = host.view
            hosted.translatesAutoresizingMaskIntoConstraints = false
            addSubview(hosted)
            let height = hosted.heightAnchor.constraint(equalToConstant: 68)
            NSLayoutConstraint.activate([
                hosted.leadingAnchor.constraint(equalTo: leadingAnchor),
                hosted.trailingAnchor.constraint(equalTo: trailingAnchor),
                hosted.topAnchor.constraint(equalTo: topAnchor),
                hosted.bottomAnchor.constraint(equalTo: bottomAnchor),
                height,
            ])
            self.host = host
            heightConstraint = height
        }
        needsMeasurement = true
        measure(at: width)
    }

    /// A cell that gets another song keeps its SwiftUI views, which costs a tenth of building them. It is built
    /// again only when something holds the old song: the pointer is on it (hover, a first click, its context menu),
    /// an accessibility client read it, or a selected or loaded song comes or goes, whose fill and glyph would fade.
    private func holdsState(for card: ArchiveBoardSongCard) -> Bool {
        hover.isInside || accessibilityWasRead || displayedContent?.card.isMarked == true || card.isMarked
    }

    /// Ends the card's views with all they hold; the next `setCard` builds new ones.
    func dropHost() {
        host?.view.removeFromSuperview()
        host = nil
        heightConstraint = nil
        hover.isInside = false
    }

    override func layout() {
        super.layout()
        measure(at: bounds.width)
    }

    private func measure(at width: CGFloat) {
        guard let host, width > 0, needsMeasurement || abs(width - measuredWidth) > 0.5 else { return }
        let measured = host.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
        heightConstraint?.constant = measured.height
        measuredWidth = width
        needsMeasurement = false
    }

    func cardFrame(in view: NSView) -> CGRect? { host.map { $0.view.convert($0.view.bounds, to: view) } }
}

struct ArchiveBoardCardContent: View {
    let card: ArchiveBoardSongCard
    let colorScheme: ColorScheme
    var insertionAnimated = false
    let interaction: ArchiveBoardNativeCardInteraction
    var reduceMotion = false
    var generation = 0
    let hover: ArchiveBoardCardHover

    var body: some View {
        card.equatable()
            .fixedSize(horizontal: false, vertical: true)
            .modifier(ArchiveBoardCardEntrance(animated: insertionAnimated && !reduceMotion))
            .simultaneousGesture(TapGesture().onEnded { interaction.perform() })
            .id(generation)
            // Outside the identity, so it still knows the pointer after the card was built again.
            .onHover { hover.isInside = $0 }
            .environment(\.colorScheme, colorScheme)
    }
}

/// Whether the pointer is on a cell's card.
@MainActor
final class ArchiveBoardCardHover {
    var isInside = false
}

private extension ArchiveBoardSongCard {
    /// The row has a fill or a play glyph without the pointer.
    var isMarked: Bool { isSelected || playback.isLoaded }
}

/// Crosses the native row-hosting boundary without retaining an old callback
/// when the parent refreshes its keyboard-focus owner.
@MainActor
final class ArchiveBoardNativeCardInteraction {
    var perform: () -> Void = {}
}

private struct ArchiveBoardCardEntrance: ViewModifier {
    let animated: Bool
    @State private var appeared = false

    func body(content: Content) -> some View {
        content
            .opacity(animated && !appeared ? 0 : 1)
            .offset(y: animated && !appeared ? 4 : 0)
            .onAppear {
                if animated { withAnimation(ArchiveBoardMotion.moveAnimation) { appeared = true } }
            }
    }
}
