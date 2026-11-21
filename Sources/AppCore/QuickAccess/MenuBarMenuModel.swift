import Foundation

/// One row of the menu bar extra or the Dock menu.
public struct QuickAccessEntry: Identifiable, Hashable, Sendable {
    /// Stable string identity. For tool entries this equals the `HubTool.rawValue`;
    /// for non-tool commands a human-readable slug is used (e.g. "output-inbox").
    public let id: String
    public let label: String
    public let systemImage: String
    public let command: QuickAccessCommand

    public init(id: String, label: String, systemImage: String, command: QuickAccessCommand) {
        self.id = id
        self.label = label
        self.systemImage = systemImage
        self.command = command
    }
}

/// Pure stateless model for the menu bar quick-access menu and the Dock menu.
///
/// Provides the entries and divider-placement logic without requiring SwiftUI view
/// instantiation, so `AppCoreTests` can assert routing (ROUT-01..05) and the groups (MBAR-04).
public enum MenuBarMenuModel {
    /// The menu bar's tool rows: its own curated order and symbols, not the sidebar's.
    /// Settings is omitted (⌘,).
    private static let menuBarTools: [(tool: HubTool, systemImage: String)] = [
        (.archiveBrowser, "music.note.list"),
        (.audioRecorder, "waveform.circle"),
        (.wavConverter, "arrow.triangle.2.circlepath"),
        (.bpmTapper, "metronome"),
        (.downloader, "arrow.down.circle"),
        (.stemSeparation, "waveform.path"),
    ]

    private static let openApp = QuickAccessEntry(
        id: "open-app",
        label: "Open Niko Music Hub",
        systemImage: "macwindow",
        command: .openApp
    )

    private static let outputInbox = QuickAccessEntry(
        id: "output-inbox",
        label: "Output Inbox",
        systemImage: "tray.and.arrow.down",
        command: .revealOutputInbox
    )

    /// Menu bar rows: Open, Search Archive…, the tools, Output Inbox, Quit.
    public static let menuBarEntries: [QuickAccessEntry] = {
        let searchArchive = QuickAccessEntry(
            id: "search-archive",
            label: "Search Archive…",
            systemImage: "arrow.uturn.backward.circle",
            command: .focusArchiveSearch
        )
        let tools = menuBarTools.map { row in
            QuickAccessEntry(id: row.tool.rawValue, label: row.tool.title, systemImage: row.systemImage, command: .openTool(row.tool))
        }
        let quitApp = QuickAccessEntry(
            id: "quit-app",
            label: "Quit Niko Music Hub",
            systemImage: "power",
            command: .quitApp
        )
        return [openApp, searchArchive] + tools + [outputInbox, quitApp]
    }()

    /// Dock menu rows: Open, the tools in sidebar order, Output Inbox.
    /// Settings is omitted (⌘,). Quit stays in the menu-bar extra only.
    public static let dockEntries: [QuickAccessEntry] = {
        let tools = HubTool.allCases.map { tool in
            QuickAccessEntry(id: tool.rawValue, label: tool.title, systemImage: tool.systemImage, command: .openTool(tool))
        }
        return [openApp] + tools + [outputInbox]
    }()

    /// Returns `true` when a native `Divider()` should be placed immediately
    /// before `entry` in the menu.
    ///
    /// Groups: Open · tools · Output Inbox · Quit.
    public static func shouldShowDivider(
        before entry: QuickAccessEntry,
        in entries: [QuickAccessEntry]
    ) -> Bool {
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else { return false }

        switch entry.command {
        case .quitApp:
            return index > 0
        case .revealOutputInbox:
            return entries.contains {
                if case .openTool = $0.command { return true }
                return false
            }
        default:
            if index > 0, case .openApp = entries[index - 1].command {
                return true
            }
            return false
        }
    }
}
