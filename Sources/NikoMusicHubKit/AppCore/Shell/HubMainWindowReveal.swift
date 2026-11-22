import AppKit
import SwiftUI

/// Brings the main window back from AppKit: the Dock menu's items and a Dock click with no window open
/// (`AppDelegate`).
///
/// SwiftUI hands `openWindow` only to scenes and commands, so each one that exists hands its action here:
/// the Tools menu commands, which exist even when no window is open, and each open window (main, Help,
/// Settings), which takes its action back when it closes. `reveal()` asks every action it holds to open the
/// main window, as the Dock reveal did through observers in the open windows until 2026-11-09, so it still
/// works with only the Help window open before the commands handed theirs; the main window is one scene,
/// so asking twice opens it once. `AppComposition` builds the one instance.
///
/// Closing the main window (⌘W or the close button) does not quit the app. A click on the Dock icon then
/// opens the main window again, and a minimized main window comes back the same way. SwiftUI reopens
/// nothing for a `Window` scene, so `AppDelegate` answers the reopen itself
/// (`applicationShouldHandleReopen`, through `reveal()`). The Dock menu uses the same reveal
/// (`HubMainWindowTests`).
@MainActor
public final class HubMainWindowReveal {
    /// Who handed an `openWindow`.
    public enum Source: CaseIterable, Sendable {
        case toolsCommands, mainWindow, helpWindow, settingsWindow
    }

    private var openers: [Source: @MainActor (String) -> Void] = [:]

    public init() {}

    public func keep(_ action: OpenWindowAction, from source: Source) {
        keep(opener: { action(id: $0) }, from: source)
    }

    /// A window that closes takes its action back.
    public func forget(_ source: Source) {
        openers[source] = nil
    }

    /// Opens the main window through every action held and fronts it.
    public func reveal() {
        openMainWindow()
        NSApp.activate()
        // Front the main window itself (it may be closed but still held), never
        // whichever other window (Help, Settings) happens to come first.
        NSApp.windows
            .first(where: { $0.identifier?.rawValue == HubMainWindowIdentity.identifierRawValue })?
            .makeKeyAndOrderFront(nil)
    }

    /// Tests hand a recorder in place of SwiftUI's action.
    func keep(opener: @escaping @MainActor (String) -> Void, from source: Source) {
        openers[source] = opener
    }

    /// Asks every action held to open the main window; returns whose it asked.
    @discardableResult
    func openMainWindow() -> [Source] {
        let held = Source.allCases.filter { openers[$0] != nil }
        for source in held {
            openers[source]?(HubMainWindowIdentity.sceneID)
        }
        return held
    }
}
