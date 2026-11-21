import AppKit
import SwiftUI

/// AppKit moves the eight existing column hosts as one document. There is no
/// additional SwiftUI hosting root and no offset publication through the board.
struct ArchiveBoardHorizontalScroll: NSViewRepresentable {
    let controller: ArchiveBoardScrollController
    let presentation: ArchiveBoardLanesPresentation
    let viewModel: ArchiveLibraryStore
    let onInteract: () -> Void

    func makeNSView(context: Context) -> ArchiveBoardHorizontalScrollView {
        let view = ArchiveBoardHorizontalScrollView(controller: controller)
        view.apply(self)
        return view
    }

    func updateNSView(_ view: ArchiveBoardHorizontalScrollView, context: Context) {
        withTransaction(context.transaction) { view.apply(self) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ArchiveBoardHorizontalScrollView, context: Context) -> CGSize? {
        // This is a viewport, not a content-sized control. Do not ask AppKit to
        // fit the document (and all its hosted card rows) for min/ideal/max probes.
        let width = proposal.width ?? nsView.bounds.width
        let height = proposal.height ?? nsView.bounds.height
        return CGSize(width: width.isFinite ? width : nsView.bounds.width,
                      height: height.isFinite ? height : nsView.bounds.height)
    }
}

@MainActor
protocol ArchiveBoardDocumentSizing: AnyObject {
    func setDocumentWidth(_ width: CGFloat)
}

final class ArchiveBoardHorizontalScrollView: NSScrollView, ArchiveBoardDocumentSizing {
    private let boardDocument = ArchiveBoardLaneDocument()
    private var controller: ArchiveBoardScrollController
    private var lanes: [String: ArchiveBoardNativeColumn] = [:]
    private var orderedIDs: [String] = []
    private var naturalWidth: CGFloat = 0
    private var positioned = false
    private var isRightToLeft = false

    init(controller: ArchiveBoardScrollController) {
        self.controller = controller
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        focusRingType = .none
        hasHorizontalScroller = true
        hasVerticalScroller = false
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        horizontalScrollElasticity = .automatic
        verticalScrollElasticity = .none
        documentView = boardDocument
        controller.scrollView = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override var acceptsFirstResponder: Bool { false }

    func apply(_ input: ArchiveBoardHorizontalScroll) {
        if controller !== input.controller {
            controller.scrollView = nil
            controller = input.controller
            controller.scrollView = self
        }
        let key = input.presentation
        controller.onInteract = input.onInteract
        controller.isRightToLeft = key.layoutDirection == .rightToLeft
        if controller.isRightToLeft != isRightToLeft {
            isRightToLeft = controller.isRightToLeft
            positioned = false
            needsLayout = true
        }
        let nextIDs = key.columns.map(\.id)
        if nextIDs != orderedIDs {
            for id in orderedIDs where !nextIDs.contains(id) { lanes.removeValue(forKey: id)?.view.removeFromSuperview() }
            orderedIDs = nextIDs
            needsLayout = true
        }
        controller.configureDocument(columnIDs: nextIDs, compactIDs: key.compactColumnIDs)
        for column in key.columns {
            let value = ArchiveBoardColumnInput(
                column: column, state: key.state, viewModel: input.viewModel,
                compactWhenEmpty: key.compactColumnIDs.contains(column.id), colorScheme: key.colorScheme,
                reduceMotion: key.reduceMotion, boardScroll: controller
            )
            if let lane = lanes[column.id] { lane.apply(value) }
            else {
                let lane = ArchiveBoardNativeColumn(input: value)
                lanes[column.id] = lane
                boardDocument.addSubview(lane.view)
            }
        }
    }

    func setDocumentWidth(_ width: CGFloat) {
        guard naturalWidth != width else { return }
        naturalWidth = width
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let size = NSSize(width: max(contentView.bounds.width, naturalWidth), height: contentView.bounds.height)
        if boardDocument.frame.size != size {
            boardDocument.setFrameSize(size)
            let constrained = contentView.constrainBoundsRect(contentView.bounds)
            if contentView.bounds.origin != constrained.origin { contentView.scroll(to: constrained.origin) }
            reflectScrolledClipView(contentView)
        }
        var x: CGFloat = isRightToLeft ? size.width : 0
        for id in orderedIDs {
            guard let lane = lanes[id] else { continue }
            if isRightToLeft { x -= lane.width }
            let frame = NSRect(x: x, y: 2, width: lane.width, height: max(0, size.height - 4))
            if lane.view.frame != frame { lane.view.frame = frame }
            x += isRightToLeft ? -ArchiveBoardLaneLayout.spacing : lane.width + ArchiveBoardLaneLayout.spacing
        }
        if !positioned, size.width > 0, size.height > 0 {
            positioned = true
            if isRightToLeft {
                var trailing = contentView.bounds
                trailing.origin.x = size.width - trailing.width
                contentView.scroll(to: contentView.constrainBoundsRect(trailing).origin)
                reflectScrolledClipView(contentView)
            }
        }
    }
}

private final class ArchiveBoardLaneDocument: NSView {
    override var isFlipped: Bool { true }
}

/// The board viewport shared by its lanes: the document width and the
/// horizontal wheel routing. A drag that reaches an edge scrolls through
/// AppKit's own autoscroll.
@MainActor
final class ArchiveBoardScrollController {
    var onInteract: () -> Void = {}
    var isRightToLeft = false
    weak var scrollView: NSScrollView?
    private var horizontalGesture = false
    private var columnIDs: [String] = []
    private var compactIDs: Set<String> = []

    func configureDocument(columnIDs: [String], compactIDs: Set<String>) {
        self.columnIDs = columnIDs
        self.compactIDs = compactIDs
        updateDocumentWidth()
    }

    private func updateDocumentWidth() {
        let width = ArchiveBoardLaneLayout.documentWidth(columnIDs: columnIDs, compactIDs: compactIDs)
        (scrollView as? any ArchiveBoardDocumentSizing)?.setDocumentWidth(width)
    }

    /// A lane must not consume lateral deltas or rubber-band independently.
    /// Share ownership across lanes, including the zero-delta phase endings.
    func routeHorizontalWheel(_ event: NSEvent) -> Bool {
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) { horizontalGesture = false }
        let unphased = event.phase.isEmpty && event.momentumPhase.isEmpty
        let dominant = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
        let horizontal = unphased ? dominant : (horizontalGesture || dominant)
        if !unphased && horizontal { horizontalGesture = true }
        if event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended) { horizontalGesture = false }
        guard horizontal, let scrollView else { return false }
        scrollView.scrollWheel(with: event)
        return true
    }
}
