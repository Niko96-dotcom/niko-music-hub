import AppCore
import AppKit
import SwiftUI

/// Tools menu: switch the main-window tool with the sidebar hidden (NMH-013).
/// The tools in sidebar order with ⌘1…⌘9, then Settings (⌘, is its own shortcut).
struct HubToolsCommands: Commands {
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
            ForEach(HubTool.allCases) { tool in
                Toggle(tool.title, isOn: Binding(
                    get: { session.selectedToolID == tool },
                    set: { _ in
                        router.execute(.openTool(tool))
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                ))
                .hubToolsCommandDigit(tool.commandDigit.map { KeyEquivalent($0) })
            }
            Divider()
            Button("Settings") {
                openSettings()
            }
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
