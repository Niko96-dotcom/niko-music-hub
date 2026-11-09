import AppCore
import AppKit
import SwiftUI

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

/// Hands a window's `openWindow` to the Dock reveal while the window is open (`HubMainWindowReveal`).
private struct HubMainWindowRevealSource: ViewModifier {
    let reveal: HubMainWindowReveal
    let source: HubMainWindowReveal.Source
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content
            .onAppear { reveal.keep(openWindow, from: source) }
            .onDisappear { reveal.forget(source) }
    }
}

extension View {
    /// While this window is open, the Dock reveal can open the main window through it.
    func hubKeepsMainWindowReveal(_ reveal: HubMainWindowReveal, as source: HubMainWindowReveal.Source) -> some View {
        modifier(HubMainWindowRevealSource(reveal: reveal, source: source))
    }
}
