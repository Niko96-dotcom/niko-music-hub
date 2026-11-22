import Combine
import Foundation
import OSLog
import SwiftUI

/// Observable routing store for quick-access menu commands.
///
/// Phase 47 (MenuBarExtra) sends commands here; `AppShellView` takes the
/// pending tool and applies it to the shell session, which owns the selected
/// tool (ROUT-07). The router never constructs tool views directly and never
/// touches the output-inbox allowlist layer (HAND-04).
@MainActor
public final class QuickAccessRouter: ObservableObject {
    /// The tool a command asked for that the main window has not shown yet. It stays
    /// pending until the window takes it (`takePendingTool()`): a request made while the
    /// main window was closed (menu bar, Dock, Tools menu) lands once when the window
    /// appears, and a window that reappears later replays nothing. A repeat before the
    /// window took it is the same request. Not `@Published`: the open window observes
    /// `toolRequest`, because the same tool asked for again right after the window took it
    /// can look unchanged to SwiftUI when it never saw the `nil` in between.
    public private(set) var pendingTool: HubTool?

    /// Goes up by one with every tool request, so each request is a new value for the open window.
    @Published public private(set) var toolRequest: UInt64 = 0

    /// When `true`, `AppShellView` should make the Output Inbox panel visible
    /// and then call `clearRevealOutputInbox()` to reset this flag.
    @Published public private(set) var revealOutputInbox: Bool = false

    /// Audio files to prefill in the WAV converter after `openConverter(with:)`.
    @Published public private(set) var prefilledConverterURLs: [URL] = []

    /// Find (⌘F, ⌥⌘F, Search Archive…) asks for the archive search field. The request stays pending
    /// until the archive pane is the visible tool and shows a search field; the pane then takes it
    /// (`consumeArchiveSearchFocus()`), whether the shell built the pane just now or long ago. Like
    /// `openSettingsPane`, a request made while the main window was closed still lands, and a
    /// reopened window finds nothing to replay. A repeat before the pane took it is the same request.
    /// Not `@Published`: taking the request changes no view, and a publisher would fire before the change.
    public private(set) var archiveSearchFocusPending = false

    /// Fires after Find made its request pending, so a pane that is already the visible tool takes it at once.
    public let archiveSearchFocusRequests = PassthroughSubject<Void, Never>()

    /// One-shot "open the helper-tool Set Up sheet" request: repeating the request produces a new value.
    @Published public private(set) var helperSetupRequest: UInt64 = 0

    /// Pending Settings pane. Does not request a tool. `HubSettingsRoot` consumes
    /// it (`clearOpenSettingsPane()`); the shell opens the Settings window on change.
    @Published public private(set) var openSettingsPane: HubSettingsPane?

    private let commandsLogger = HubLogging.logger(category: .commands)

    /// Nonisolated so a context can be built off the main actor (the composition's callers, tests).
    nonisolated public init() {}

    /// Process a quick-access command.
    public func execute(_ command: QuickAccessCommand) {
        switch command {
        case .openTool(let id):
            // Tools menu (NMH-013) and MenuBarExtra both select content tools here.
            commandsLogger.info("Menu command: open tool \(id.rawValue, privacy: .public)")
            requestTool(id)
        case .openApp, .quitApp:
            // Window activate / terminate live in the menu and Dock targets.
            // Do not request a tool.
            break
        case .revealOutputInbox:
            commandsLogger.info("Menu command: reveal output inbox")
            revealOutputInbox = true
        case .focusArchiveSearch:
            commandsLogger.info("Menu command: focus archive search")
            requestTool(.archiveBrowser)
            archiveSearchFocusPending = true
            archiveSearchFocusRequests.send()
        }
    }

    private func requestTool(_ tool: HubTool) {
        pendingTool = tool
        toolRequest &+= 1
    }

    /// The main window takes the pending tool once; nil when there is none.
    public func takePendingTool() -> HubTool? {
        guard let tool = pendingTool else { return nil }
        pendingTool = nil
        return tool
    }

    /// The archive pane takes Find's pending request; true when there was one.
    public func consumeArchiveSearchFocus() -> Bool {
        guard archiveSearchFocusPending else { return false }
        archiveSearchFocusPending = false
        return true
    }

    /// Reset the Output Inbox reveal trigger.
    /// `AppShellView` calls this after reading `revealOutputInbox = true`
    /// to prevent the flag from remaining stuck (per RESEARCH.md pitfall 3).
    public func clearRevealOutputInbox() {
        revealOutputInbox = false
    }

    public func openConverter(with urls: [URL]) {
        prefilledConverterURLs = urls
        requestTool(.wavConverter)
    }

    public func consumePrefilledConverterURLs() -> [URL] {
        guard !prefilledConverterURLs.isEmpty else { return [] }
        let urls = prefilledConverterURLs
        prefilledConverterURLs = []
        return urls
    }

    /// Open a Settings pane without requesting a tool. The single path for
    /// every "open Settings → pane" deep link (feature views reach it through
    /// `ToolContext.router`).
    public func requestSettingsPane(_ pane: HubSettingsPane) {
        openSettingsPane = pane
    }

    /// Open in-app Settings → Helpers (helper-missing recovery, NMH-010).
    public func openSettingsHelpers() {
        requestSettingsPane(.helpers)
    }

    /// Request the helper-tool Set Up sheet. Feature views route the
    /// `.installHelperTools` recovery action here.
    public func requestHelperToolSetup() {
        helperSetupRequest &+= 1
    }

    public func clearOpenSettingsPane() {
        openSettingsPane = nil
    }
}
