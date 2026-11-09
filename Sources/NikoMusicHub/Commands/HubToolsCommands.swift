import AppCore
import AppKit
import SwiftUI

/// Tools menu: switch the main-window tool with the sidebar hidden (NMH-013).
struct HubToolsCommands: Commands {
    let registry: ToolRegistry
    let router: QuickAccessRouter
    @ObservedObject var session: HubShellSession
    /// Dock menu reveals reach the main window through this commands group's `openWindow`.
    let mainWindowReveal: HubMainWindowReveal

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandMenu("Tools") {
            // These commands exist even when no window is open, so their action can reopen the main window.
            let _ = mainWindowReveal.keep(openWindow, from: .toolsCommands)
            ForEach(HubToolsShortcutMap.menuMetadata(from: registry.metadata), id: \.id) { metadata in
                toolMenuItem(metadata)
            }
        }
    }

    @ViewBuilder
    private func toolMenuItem(_ metadata: ToolMetadata) -> some View {
        if metadata.section == .settings {
            Divider()
            Button(metadata.displayName) {
                openSettings()
            }
        } else {
            let toolID = metadata.id
            Toggle(metadata.displayName, isOn: Binding(
                get: { session.selectedToolID == toolID },
                set: { _ in
                    router.execute(.openTool(toolID))
                    openWindow(id: "main")
                    NSApp.activate()
                }
            ))
            .hubToolsCommandDigit(HubToolsShortcutMap.keyEquivalent(for: toolID, in: registry.metadata))
        }
    }
}

private extension View {
    @ViewBuilder
    func hubToolsCommandDigit(_ key: KeyEquivalent?) -> some View {
        if let key {
            self.keyboardShortcut(key, modifiers: .command)
        } else {
            self
        }
    }
}
