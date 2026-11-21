import Combine
import Foundation

/// The app's one view of the Output Inbox: the Output Inbox panel reads the whole list, a
/// tool page reads its own rows (`items(from:limit:)`). Built once in `AppComposition` and
/// held on `ToolContext`; writers use its `store`.
///
/// - The store reports each change through the callback it was built with
///   (`init(makeStore:)`), so a write refreshes this model and no other: two stores never
///   refresh each other's model. A change reported on the main thread starts the refresh
///   at once; one reported off it hops to the main actor first.
/// - A pass runs the blocking `loadRefreshedItems()` off the main actor
///   (`Task.detached`, `.utility`); `requestRefresh()` itself never blocks.
/// - Requests coalesce: a request while a pass runs forces exactly one follow-up pass, so
///   the last write is never lost and a burst never queues more passes.
/// - Corruption is quarantined by the store, never masked or deleted: the store's one-time
///   warning surfaces through `lastError`, and the next clean pass clears it. A failed
///   pass keeps the last `items`.
@MainActor
public final class OutputInboxModel: ObservableObject {
    /// Every row, newest first (`createdAt`).
    @Published public private(set) var items: [OutputInboxItem] = []
    @Published public private(set) var lastError: String?
    @Published public private(set) var isRefreshing = false

    /// The store the writers use. It reports its changes to this model.
    public nonisolated let store: any OutputInboxStore

    private var refreshTask: Task<Void, Never>?
    private var needsAnotherPass = false

    /// `makeStore` gets the callback the store must call after each change it writes.
    public init(makeStore: (_ onDidChange: @escaping @Sendable () -> Void) -> any OutputInboxStore) {
        let link = ChangeLink()
        store = makeStore { link.storeDidChange() }
        link.model = self
    }

    /// A model over a store that reports no changes (a test fake): the caller refreshes
    /// with `requestRefresh()`.
    public convenience init(store: any OutputInboxStore) {
        self.init(makeStore: { _ in store })
    }

    /// One tool's rows, newest first, at most `limit` (`nil` keeps every row).
    public func items(from tool: HubTool, limit: Int? = nil) -> [OutputInboxItem] {
        let rows = items.filter { $0.tool == tool }
        return limit.map { Array(rows.prefix($0)) } ?? rows
    }

    /// Starts a pass, or marks one follow-up pass while one runs, and returns at once.
    public func requestRefresh() {
        if refreshTask != nil {
            needsAnotherPass = true
            return
        }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            await self?.runRefreshLoop()
        }
    }

    /// Returns when no pass runs and none is pending. For tests.
    public func waitForIdle() async {
        while let task = refreshTask {
            await task.value
        }
    }

    private func runRefreshLoop() async {
        repeat {
            needsAnotherPass = false
            let outcome = await runOnePass()
            guard !Task.isCancelled else { break }
            switch outcome {
            case .success(let snapshot):
                if snapshot != items {
                    items = snapshot
                }
                // The store may have quarantined a corrupt inbox during this pass.
                if let store = store as? JSONOutputInboxStore,
                   let warning = store.takeCorruptionWarning()
                {
                    lastError = warning
                } else if lastError != nil {
                    lastError = nil
                }
            case .failure(let message):
                lastError = message
            }
        } while needsAnotherPass && !Task.isCancelled
        refreshTask = nil
        isRefreshing = false
    }

    /// Only `Sendable` values (the snapshot, an error message) cross the boundary.
    private enum RefreshOutcome: Sendable {
        case success([OutputInboxItem])
        case failure(String)
    }

    private func runOnePass() async -> RefreshOutcome {
        let store = store
        return await Task.detached(priority: .utility) { () -> RefreshOutcome in
            do {
                // Stable sort: a fake store's insertion order breaks ties.
                return .success(try store.loadRefreshedItems().sorted { $0.createdAt > $1.createdAt })
            } catch {
                return .failure(error.localizedDescription)
            }
        }.value
    }
}

/// The store's callback reaches the model through this link, which holds it weakly: the
/// model owns the store, so the store must not own the model.
@MainActor
private final class ChangeLink {
    weak var model: OutputInboxModel?

    nonisolated func storeDidChange() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { model?.requestRefresh() }
        } else {
            Task { @MainActor [self] in model?.requestRefresh() }
        }
    }
}
