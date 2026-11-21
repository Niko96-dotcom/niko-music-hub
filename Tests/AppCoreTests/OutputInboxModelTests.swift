import AppCore
import CoreTestSupport
import XCTest

/// `OutputInboxModel` is the app's one view of the Output Inbox. These tests prove a tool's
/// slice (tool, order, limit), that a store's write refreshes its own model at once (on the
/// main thread) or after one hop (off it), that two stores never refresh each other's model,
/// that a failed pass keeps the list, and that a released model is never kept alive by its
/// store. Coalescing, the off-main pass and the corruption warning are in
/// `OutputInboxRefreshTests`.
@MainActor
final class OutputInboxModelTests: XCTestCase {
    // MARK: - A tool's slice

    func testItemsFromAToolKeepOnlyItsRowsNewestFirstWithinTheLimit() async {
        let store = MemoryInboxStore(rows: [
            row("take-1", createdAt: 100),
            row("take-3", createdAt: 300),
            row("other", tool: .wavConverter, createdAt: 400),
            row("take-2", createdAt: 200),
        ])
        let model = OutputInboxModel(store: store)

        model.requestRefresh()
        await model.waitForIdle()

        XCTAssertEqual(names(model.items), ["other", "take-3", "take-2", "take-1"], "the panel gets every row, newest first")
        XCTAssertEqual(names(model.items(from: .audioRecorder, limit: 2)), ["take-3", "take-2"])
        XCTAssertEqual(names(model.items(from: .audioRecorder)), ["take-3", "take-2", "take-1"])
        XCTAssertTrue(model.items(from: .stemSeparation).isEmpty)
    }

    // MARK: - The store's change signal

    func testAWriteOnTheMainThreadStartsARefreshAtOnce() async throws {
        let (model, store) = makeModel()
        let take = row("take", createdAt: 100)

        // No `requestRefresh()`: the store's callback starts the pass before `addItem` returns.
        try store.addItem(take)
        XCTAssertTrue(model.isRefreshing, "a main-thread write must start the refresh with no hop")

        await model.waitForIdle()
        XCTAssertEqual(model.items.map(\.id), [take.id])
    }

    func testAWriteOffTheMainThreadRefreshesTheModel() async throws {
        let (model, store) = makeModel()
        let stems = [row("vocals", tool: .stemSeparation, createdAt: 100), row("drums", tool: .stemSeparation, createdAt: 200)]

        // As `StemSeparationService` and `BatchAudioConversionUseCase` write: inside a job, off the main actor.
        try await Task.detached(priority: .utility) { try store.addItems(stems) }.value

        try await waitUntil("the stems listed", on: model) { model.items(from: .stemSeparation).count == 2 }
        XCTAssertEqual(names(model.items(from: .stemSeparation)), ["drums", "vocals"])
    }

    func testTwoStoresNeverRefreshEachOthersModel() async throws {
        let (modelA, storeA) = makeModel()
        let (modelB, _) = makeModel()
        var announcementsOfB = 0
        let subscription = modelB.objectWillChange.sink { announcementsOfB += 1 }
        defer { subscription.cancel() }

        try storeA.addItem(row("on-main", createdAt: 100))
        XCTAssertTrue(modelA.isRefreshing)
        XCTAssertFalse(modelB.isRefreshing, "a write to store A must not start a refresh of model B")
        let offMain = row("off-main", createdAt: 200)
        try await Task.detached(priority: .utility) { try storeA.addItem(offMain) }.value
        try await waitUntil("store A's rows listed by model A", on: modelA) { modelA.items.count == 2 }
        // Every hop a store callback queued before this point has run.
        await drainMainQueue()

        XCTAssertEqual(announcementsOfB, 0, "model B must not refresh or publish for store A's writes")
        XCTAssertTrue(modelB.items.isEmpty)
    }

    func testAReleasedModelIsNotKeptAliveByItsStore() throws {
        weak var released: OutputInboxModel?
        var store: (any OutputInboxStore)?
        do {
            let (model, modelStore) = makeModel()
            released = model
            store = modelStore
        }

        XCTAssertNil(released, "the store holds its model weakly")
        // A write after the model is gone reports to no one and does not crash.
        try store?.addItem(row("late", createdAt: 100))
    }

    // MARK: - Failure

    func testAFailedPassKeepsTheItemsAndReportsTheError() async {
        let store = MemoryInboxStore(rows: [row("take", createdAt: 100)])
        let model = OutputInboxModel(store: store)
        model.requestRefresh()
        await model.waitForIdle()

        store.failLoading()
        model.requestRefresh()
        await model.waitForIdle()

        XCTAssertEqual(names(model.items), ["take"], "a failed pass must keep the last list")
        XCTAssertNotNil(model.lastError)
    }

    // MARK: - Helpers

    /// A model over a real store at a temp path, wired as `AppComposition` wires the app's.
    private func makeModel() -> (OutputInboxModel, any OutputInboxStore) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutputInboxModelTests")
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("inbox.json")
        let model = OutputInboxModel { onDidChange in
            JSONOutputInboxStore(storageURL: url, onDidChange: onDidChange)
        }
        return (model, model.store)
    }

    private func row(_ name: String, tool: HubTool = .audioRecorder, createdAt seconds: TimeInterval) -> OutputInboxItem {
        OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/tmp/OutputInboxModelTests/\(name).wav"),
            sourceToolID: tool,
            createdAt: Date(timeIntervalSince1970: seconds),
            status: .available
        )
    }

    private func names(_ items: [OutputInboxItem]) -> [String] {
        items.map { $0.fileURL.deletingPathExtension().lastPathComponent }
    }
}

/// In-memory store in insertion order (the model sorts) whose refresh can be made to fail.
/// Locked: the model's pass reads it off the main actor.
private final class MemoryInboxStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [OutputInboxItem]
    private var fails = false

    init(rows: [OutputInboxItem]) {
        self.rows = rows
    }

    func failLoading() {
        lock.withLock { fails = true }
    }

    func listItems() throws -> [OutputInboxItem] {
        try lock.withLock {
            if fails { throw CocoaError(.fileReadNoPermission) }
            return rows
        }
    }

    func addItem(_ item: OutputInboxItem) throws {
        lock.withLock { rows.append(item) }
    }

    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}
