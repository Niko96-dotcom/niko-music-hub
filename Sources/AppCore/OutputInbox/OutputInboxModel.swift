import Combine
import Foundation

/// The app's one view of the Output Inbox: the Output Inbox panel reads the whole list, a
/// tool page reads its own rows (`items(from:limit:)`). Built once in `AppComposition` and
/// held on `ToolContext`; writers use its `store`.
///
/// - Two kinds of pass (`Pass`). A tool page and every store change ask for a `.snapshot`:
///   `listItems()`, which writes nothing, trims nothing and leaves the corruption warning
///   pending. Only the Output Inbox panel asks for a `.panel` pass: `loadRefreshedItems()`
///   (rewrites availability, trims missing rows) and then the warning. While the panel is
///   shown (`panelDidAppear()` … `panelDidDisappear()`), a store change asks for a `.panel`
///   pass, as the panel used to on each change.
/// - The store reports each change through the callback it was built with
///   (`init(makeStore:)`), so a write refreshes this model and no other: two stores never
///   refresh each other's model. A change reported on the main thread starts the refresh
///   at once; one reported off it hops to the main actor first.
/// - A pass runs its blocking store call off the main actor (`Task.detached`, `.utility`);
///   `requestRefresh(_:)` itself never blocks.
/// - Requests coalesce: a request while a pass runs forces exactly one follow-up pass, so
///   the last write is never lost and a burst never queues more passes. The follow-up is a
///   `.panel` pass when any of the requests it stands for asked for one.
/// - Corruption is quarantined by the store, never masked or deleted. Its one-time warning
///   stays in the store until a `.panel` pass takes it into `lastError`; the next clean
///   `.panel` pass clears it. Only a `.panel` pass sets `lastError`; `panelDidAppear()` also
///   clears a notice an earlier appearance already showed, so a slow first pass never shows
///   it again.
/// - A failed `.snapshot` pass keeps the last `items`. A failed `.panel` pass (say, the inbox
///   folder became unwritable) lists the rows read-only (`listItems()`), so a take saved just
///   before still shows, and keeps the last `items` only when that fails too.
@MainActor
public final class OutputInboxModel: ObservableObject {
    /// What a pass does.
    public enum Pass: Sendable {
        /// Lists the rows (`listItems()`). Writes nothing and leaves `lastError` alone, so
        /// a tool page can list readable history even when nothing can be written.
        case snapshot
        /// The Output Inbox panel's pass: `loadRefreshedItems()`, then the store's
        /// corruption warning into `lastError`.
        case panel
    }

    /// Every row, newest first (`createdAt`).
    @Published public private(set) var items: [OutputInboxItem] = []
    /// The last `.panel` pass's load error or the store's recovery notice.
    @Published public private(set) var lastError: String?
    @Published public private(set) var isRefreshing = false

    /// The store the writers use. It reports its changes to this model.
    public nonisolated let store: any OutputInboxStore

    private var refreshTask: Task<Void, Never>?
    /// The follow-up a request during a pass asked for; `.panel` wins over `.snapshot`.
    private var pendingPass: Pass?
    private var panelIsShown = false
    /// `lastError` was on screen in a panel appearance (set while the panel was shown, or
    /// still set when it appeared).
    private var lastErrorWasShown = false

    /// `makeStore` gets the callback the store must call after each change it writes.
    public init(makeStore: (_ onDidChange: @escaping @Sendable () -> Void) -> any OutputInboxStore) {
        let link = ChangeLink()
        store = makeStore { link.storeDidChange() }
        link.model = self
    }

    /// A model over a store that reports no changes (a test fake): the caller refreshes
    /// with `requestRefresh(_:)`.
    public convenience init(store: any OutputInboxStore) {
        self.init(makeStore: { _ in store })
    }

    /// One tool's rows, newest first, at most `limit` (`nil` keeps every row).
    public func items(from tool: HubTool, limit: Int? = nil) -> [OutputInboxItem] {
        let rows = items.filter { $0.tool == tool }
        return limit.map { Array(rows.prefix($0)) } ?? rows
    }

    /// The Output Inbox panel is on screen: run its pass now and on each store change
    /// until `panelDidDisappear()`.
    public func panelDidAppear() {
        if lastErrorWasShown {
            lastError = nil
        }
        lastErrorWasShown = lastError != nil
        panelIsShown = true
        requestRefresh(.panel)
    }

    public func panelDidDisappear() {
        panelIsShown = false
    }

    /// Starts a pass, or marks one follow-up pass while one runs, and returns at once.
    public func requestRefresh(_ pass: Pass) {
        if refreshTask != nil {
            if pendingPass != .panel {
                pendingPass = pass
            }
            return
        }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await self?.runRefreshLoop(first: pass)
        }
    }

    /// Returns when no pass runs and none is pending. For tests.
    public func waitForIdle() async {
        while let task = refreshTask {
            await task.value
        }
    }

    fileprivate func storeDidChange() {
        requestRefresh(panelIsShown ? .panel : .snapshot)
    }

    private func runRefreshLoop(first: Pass) async {
        var pass = first
        while true {
            let outcome = await runOnePass(pass)
            guard !Task.isCancelled else { break }
            switch outcome {
            case .success(let snapshot):
                if snapshot != items {
                    items = snapshot
                }
                if pass == .panel {
                    // The store may have quarantined a corrupt inbox during this pass or an
                    // earlier `.snapshot` pass.
                    if let store = store as? JSONOutputInboxStore,
                       let warning = store.takeCorruptionWarning()
                    {
                        setLastError(warning)
                    } else if lastError != nil {
                        setLastError(nil)
                    }
                }
            case .failure(let message, let readOnlyRows):
                if let readOnlyRows, readOnlyRows != items {
                    items = readOnlyRows
                }
                if pass == .panel {
                    setLastError(message)
                }
            }
            guard let next = pendingPass, !Task.isCancelled else { break }
            pendingPass = nil
            pass = next
        }
        refreshTask = nil
        isRefreshing = false
    }

    private func setLastError(_ message: String?) {
        lastError = message
        lastErrorWasShown = message != nil && panelIsShown
    }

    /// Only `Sendable` values (the snapshot, an error message) cross the boundary.
    private enum RefreshOutcome: Sendable {
        case success([OutputInboxItem])
        /// `readOnlyRows`: a failed `.panel` pass's fallback `listItems()`, `nil` when that
        /// failed too or the pass was a `.snapshot`.
        case failure(String, readOnlyRows: [OutputInboxItem]?)
    }

    private func runOnePass(_ pass: Pass) async -> RefreshOutcome {
        let store = store
        return await Task.detached(priority: .utility) { () -> RefreshOutcome in
            do {
                let rows = switch pass {
                case .snapshot: try store.listItems()
                case .panel: try store.loadRefreshedItems()
                }
                return .success(Self.newestFirst(rows))
            } catch {
                let readOnlyRows = pass == .panel ? (try? store.listItems()).map(Self.newestFirst) : nil
                return .failure(error.localizedDescription, readOnlyRows: readOnlyRows)
            }
        }.value
    }

    /// Stable sort: a fake store's insertion order breaks ties.
    private nonisolated static func newestFirst(_ rows: [OutputInboxItem]) -> [OutputInboxItem] {
        rows.sorted { $0.createdAt > $1.createdAt }
    }
}

/// The store's callback reaches the model through this link, which holds it weakly: the
/// model owns the store, so the store must not own the model.
@MainActor
private final class ChangeLink {
    weak var model: OutputInboxModel?

    nonisolated func storeDidChange() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { model?.storeDidChange() }
        } else {
            Task { @MainActor [self] in model?.storeDidChange() }
        }
    }
}
