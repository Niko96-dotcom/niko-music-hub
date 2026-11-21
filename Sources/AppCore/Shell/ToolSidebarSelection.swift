import SwiftUI

/// Sidebar tool selection for VoiceOver and arrow-key movement.
///
/// Helper Tools and Settings are not tools, so they never become selected.
public enum ToolSidebarSelection {
    public static func accessibilityValue(isSelected: Bool) -> String {
        isSelected ? "Selected" : ""
    }

    public static func accessibilityTraits(isSelected: Bool) -> AccessibilityTraits {
        isSelected ? .isSelected : []
    }

    /// Cycles the tools in sidebar order (`HubTool.allCases`).
    public static func move(direction: MoveCommandDirection, selected: HubTool?) -> HubTool? {
        let tools = HubTool.allCases
        guard let selected, let index = tools.firstIndex(of: selected) else {
            return (direction == .up || direction == .left) ? tools.last : tools.first
        }
        switch direction {
        case .down, .right:
            return tools[(index + 1) % tools.count]
        case .up, .left:
            return tools[(index - 1 + tools.count) % tools.count]
        @unknown default:
            return selected
        }
    }
}
