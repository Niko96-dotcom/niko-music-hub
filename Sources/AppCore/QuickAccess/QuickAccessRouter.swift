import Combine
import Foundation
import OSLog
import SwiftUI

/// One tool-open request. `sequence` is monotonic so two consecutive requests
/// for the same tool are still distinct values for `onChange`.
public struct QuickAccessToolRequest: Equatable, Sendable {
    public let sequence: UInt64
    public let toolID: ToolFeatureID
}

/// Observable routing store for quick-access menu commands.
///
/// Phase 47 (MenuBarExtra) sends commands here; `AppShellView` observes the
/// pending requests via `.onChange` and applies them to the shell session,
/// which owns the selected tool (ROUT-07). The router never constructs tool
/// views directly and never touches the output-inbox allowlist layer (HAND-04).
///
/// Requests are one-shot values with a sequence number, not "pending state the
/// consumer must clear": repeating the same request produces a new value.
@MainActor
public final class QuickAccessRouter: ObservableObject {
    /// The most recent tool-open request. The shell reacts to changes; there is
    /// nothing to clear.
    @Published public private(set) var toolRequest: QuickAccessToolRequest?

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

    private var toolRequestSequence: UInt64 = 0
    private let commandsLogger = HubLogging.logger(category: .commands)

    /// Nonisolated so a context can be built off the main actor (the composition's callers, tests).
    nonisolated public init() {}

    /// Tool named by the latest request, if any.
    public var requestedToolID: ToolFeatureID? { toolRequest?.toolID }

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

    private func requestTool(_ id: ToolFeatureID) {
        toolRequestSequence &+= 1
        toolRequest = QuickAccessToolRequest(sequence: toolRequestSequence, toolID: id)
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
