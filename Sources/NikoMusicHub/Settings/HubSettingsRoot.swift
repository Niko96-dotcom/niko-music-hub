import AppCore
import AppKit
import AppUpdates
import ProjectVaultRuntime
import SwiftUI

/// The Settings scene's window, found by the identifier SwiftUI gives it
/// (nothing in the app sets it). Should SwiftUI rename it, nothing is found
/// and the sidebar's Settings button only opens Settings.
enum HubSettingsWindow {
    static let identifierRawValue = "com_apple_SwiftUI_Settings_window"

    /// Closes the Settings window when it is on screen; false when there was
    /// nothing to close.
    @MainActor
    static func closeIfVisible() -> Bool {
        guard let window = NSApp.windows.first(where: {
            $0.identifier?.rawValue == identifierRawValue && $0.isVisible
        }) else { return false }
        window.performClose(nil)
        return true
    }
}

/// Paneled Settings window (⌘, / App menu / the sidebar's Settings button), the
/// Settings scene's root. Shared session so pane switches do not fork
/// immediate-apply state.
struct HubSettingsRoot: View {
    @ObservedObject var router: QuickAccessRouter

    @StateObject private var session: HubSettingsSession
    @State private var selectedPane: HubSettingsPane = .general

    init(
        context: ToolContext,
        appearanceController: AppAppearanceController,
        updateController: AppUpdateController,
        vaultRecoveryService: ProjectVaultRecoveryService?,
        router: QuickAccessRouter,
        shellSession: HubShellSession
    ) {
        self.router = router
        _session = StateObject(
            wrappedValue: HubSettingsSession(
                context: context,
                appearanceController: appearanceController,
                updateController: updateController,
                vaultRecoveryService: vaultRecoveryService,
                shellSession: shellSession
            )
        )
    }

    var body: some View {
        TabView(selection: $selectedPane) {
            ForEach(HubSettingsPaneLayout.order) { pane in
                SettingsView(
                    session: session,
                    router: router,
                    pane: pane
                )
                .tabItem { pane.tabLabel }
                .tag(pane)
            }
        }
        .tabViewStyle(.automatic)
        .navigationTitle(selectedPane.title)
        .modifier(HubSettingsWindowChrome())
        // Fixed width hugs the 680pt form column — no dead space on the right.
        .frame(minWidth: 744, maxWidth: 744, minHeight: 480)
        .onAppear {
            session.refresh()
            consumePendingSettingsPane()
        }
        .task { await session.refreshLaunchAtLogin() }
        // Pane deep links arrive only through `router.requestSettingsPane` —
        // pending until this window consumes them, so a request made while the
        // window was closed still lands on the right pane.
        .onChange(of: router.openSettingsPane) { _, _ in
            consumePendingSettingsPane()
        }
    }

    private func consumePendingSettingsPane() {
        guard let pane = router.openSettingsPane else { return }
        selectedPane = pane
        router.clearOpenSettingsPane()
    }
}

private struct HubSettingsWindowChrome: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.presentedWindowToolbarStyle(.unified)
        } else {
            content
        }
    }
}

extension HubSettingsPane {
    /// Toolbar tab label for the Settings window.
    var tabLabel: some View {
        Label(title, systemImage: systemImage)
    }
}

enum HubSettingsPaneLayout {
    static let order: [HubSettingsPane] = [
        HubSettingsPane.general,
        HubSettingsPane.archive,
        HubSettingsPane.vault,
        HubSettingsPane.helpers,
        HubSettingsPane.updates,
    ]
}
