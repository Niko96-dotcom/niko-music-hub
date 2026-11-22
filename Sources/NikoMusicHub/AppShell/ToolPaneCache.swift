import NikoMusicHubKit
import SwiftUI

/// Owns one built tool pane per visited `HubTool`.
///
/// Tab switches flip visibility over these cached panes instead of tearing down and
/// rebuilding feature view trees (Stem Separation / Downloader / Archive are expensive).
///
/// Not observable on purpose: the shell already re-renders when the session's
/// selected tool changes, and `mountOrder(selecting:)` lets the ZStack include a
/// newly selected pane in the same render pass (built lazily by `ensureMounted`),
/// so there is never a frame with no pane.
@MainActor
final class ToolPaneCache {
    private let toolViews: HubToolViews

    /// Visit order — drives which panes stay mounted in the shell ZStack.
    private(set) var mountedIDs: [HubTool] = []
    private var views: [HubTool: AnyView] = [:]

    init(toolViews: HubToolViews) {
        self.toolViews = toolViews
    }

    /// Mounted ids plus `selected` (appended when not yet visited).
    func mountOrder(selecting selected: HubTool?) -> [HubTool] {
        guard let selected, !mountedIDs.contains(selected) else {
            return mountedIDs
        }
        return mountedIDs + [selected]
    }

    /// Build the pane on first request; later requests return the cached view.
    @discardableResult
    func ensureMounted(_ tool: HubTool) -> AnyView {
        if let view = views[tool] { return view }
        let view = toolViews.pane(for: tool)
        views[tool] = view
        mountedIDs.append(tool)
        return view
    }
}
