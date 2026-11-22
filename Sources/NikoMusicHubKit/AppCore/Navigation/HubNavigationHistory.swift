import Foundation
import SwiftUI

/// One place the user has been: a tool, plus an opaque tool-owned route
/// (the archive's "board" / "detail:<songID>" / "list").
public struct HubNavigationEntry: Equatable, Sendable {
    public let toolID: HubTool
    public let route: String?

    public init(toolID: HubTool, route: String? = nil) {
        self.toolID = toolID
        self.route = route
    }
}

/// Browser-style back/forward stack for the shell.
///
/// The shell records tool switches. The archive is the one tool with inner
/// navigation: it records its own route changes and registers a restorer
/// so a back/forward step can put it back where it was. Recording is
/// suppressed while a restore runs so the step itself does not append.
@MainActor
public final class HubNavigationHistory: ObservableObject {
    public static let maxEntries = 100

    @Published public private(set) var entries: [HubNavigationEntry] = []
    @Published public private(set) var index: Int = -1
    private var archiveRestorer: (@MainActor (String?) -> Void)?
    /// Last route the archive reported, so a plain tool switch lands on the
    /// archive's current page rather than its default.
    public private(set) var lastArchiveRoute: String?
    private var isRestoring = false

    nonisolated public init() {}

    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index >= 0 && index < entries.count - 1 }
    public var current: HubNavigationEntry? {
        entries.indices.contains(index) ? entries[index] : nil
    }

    /// Updates the archive's last-known route without adding an entry (used
    /// when the archive attaches, before the shell has recorded anything).
    public func noteArchiveRoute(_ route: String) {
        lastArchiveRoute = route
    }

    public func registerArchiveRestorer(_ restore: @escaping @MainActor (String?) -> Void) {
        archiveRestorer = restore
    }

    /// Appends an entry, dropping any forward history. Identical consecutive
    /// entries collapse; calls made during a restore are ignored.
    public func record(toolID: HubTool, route: String? = nil) {
        let isArchive = toolID == .archiveBrowser
        if isArchive, let route { lastArchiveRoute = route }
        guard !isRestoring else { return }
        let entry = HubNavigationEntry(toolID: toolID, route: route ?? (isArchive ? lastArchiveRoute : nil))
        if entry == current { return }
        if index < entries.count - 1 {
            entries.removeSubrange((index + 1)...)
        }
        entries.append(entry)
        if entries.count > Self.maxEntries {
            entries.removeFirst(entries.count - Self.maxEntries)
        }
        index = entries.count - 1
    }

    @discardableResult
    public func goBack() -> HubNavigationEntry? {
        guard canGoBack else { return nil }
        index -= 1
        return current
    }

    @discardableResult
    public func goForward() -> HubNavigationEntry? {
        guard canGoForward else { return nil }
        index += 1
        return current
    }

    /// Runs the archive's restorer for an archive `entry` with recording
    /// suppressed; another tool's entry has nothing to restore.
    /// The caller is responsible for making `entry.toolID` the active tool.
    public func restore(_ entry: HubNavigationEntry) {
        guard entry.toolID == .archiveBrowser else { return }
        isRestoring = true
        defer { isRestoring = false }
        if let route = entry.route { lastArchiveRoute = route }
        archiveRestorer?(entry.route)
    }

    /// Runs `body` without recording (for programmatic tool switches that
    /// are part of a restore).
    public func withoutRecording(_ body: () -> Void) {
        let previous = isRestoring
        isRestoring = true
        body()
        isRestoring = previous
    }
}
