import AppCore
import AppKit
import SwiftUI

/// Brings the main window back from AppKit: the Dock menu's items and a Dock click with no
/// window open (`AppDelegate`).
///
/// SwiftUI hands `openWindow` only to scenes and commands. The Tools menu commands exist even
/// when no window is open, so they hand theirs here (`keep(_:)`) and the delegate calls
/// `reveal()`. `AppComposition` builds the one instance; the delegate gets it through
/// `HubAppDelegateServices`, the commands through their initializer.
@MainActor
final class HubMainWindowReveal {
    private var openWindow: OpenWindowAction?

    func keep(_ action: OpenWindowAction) {
        openWindow = action
    }

    func reveal() {
        openWindow?(id: HubMainWindowIdentity.sceneID)
        NSApp.activate()
        // Front the main window itself (it may be closed but still held), never
        // whichever other window (Help, Settings) happens to come first.
        NSApp.windows
            .first(where: { $0.identifier?.rawValue == HubMainWindowIdentity.identifierRawValue })?
            .makeKeyAndOrderFront(nil)
    }
}

/// AppKit Dock menu: Open, Archive Browser + production tools, Output Inbox. No Settings, no Quit.
enum HubDockMenu {
    static func make(
        registry: ToolRegistry,
        target: AnyObject,
        openApp: Selector,
        openTool: Selector,
        revealInbox: Selector
    ) -> NSMenu {
        let menu = NSMenu()
        for (index, entry) in MenuBarMenuModel.dockEntries(registry: registry).enumerated() {
            if index == 1 || (index > 1 && isInbox(entry)) {
                menu.addItem(.separator())
            }
            let item = NSMenuItem(title: entry.label, action: nil, keyEquivalent: "")
            item.target = target
            switch entry.command {
            case .openApp:
                item.action = openApp
            case .openTool:
                item.action = openTool
                item.representedObject = entry.id
            case .revealOutputInbox:
                item.action = revealInbox
            default:
                continue
            }
            menu.addItem(item)
        }
        return menu
    }

    private static func isInbox(_ entry: QuickAccessEntry) -> Bool {
        if case .revealOutputInbox = entry.command { return true }
        return false
    }
}
