import NikoMusicHubKit
import CoreTestSupport
import XCTest

/// `OutputInboxModel` is the app's one view of the Output Inbox. These tests prove a tool's
/// slice (tool, order, limit), that a store's write refreshes its own model at once (on the
/// main thread) or after one hop (off it), that two stores never refresh each other's model,
/// that a failed pass keeps the list (a failed panel pass lists read-only), that a reopened
/// panel does not show an old notice again before its pass, that a released model is never
/// kept alive by its store, and that a `.snapshot` pass (tool pages, store changes) writes nothing and leaves
/// the recovery notice for the panel's `.panel` pass. Coalescing, the off-main pass and the
/// corruption warning are in `OutputInboxRefreshTests`.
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

        model.requestRefresh(.snapshot)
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
        model.requestRefresh(.panel)
        await model.waitForIdle()

        store.failLoading()
        model.requestRefresh(.snapshot)
        await model.waitForIdle()
        XCTAssertEqual(names(model.items), ["take"], "a failed snapshot must keep the last list")
        XCTAssertNil(model.lastError, "only the panel's pass reports a load error")

        model.requestRefresh(.panel)
        await model.waitForIdle()
        XCTAssertEqual(names(model.items), ["take"], "a failed pass must keep the last list")
        XCTAssertNotNil(model.lastError)
    }

    func testAFailedPanelPassListsTheRowsReadOnlyAndReportsTheError() async throws {
        let (model, _, storage) = makeModelAtFile()
        let folder = storage.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let earlierFile = folder.appendingPathComponent("earlier.wav")
        try Data("audio".utf8).write(to: earlierFile)
        let earlier = OutputInboxItem(
            fileURL: earlierFile,
            sourceToolID: .audioRecorder,
            createdAt: Date(timeIntervalSince1970: 100),
            status: .available
        )
        try JSONEncoder().encode([earlier]).write(to: storage, options: .atomic)
        model.panelDidAppear()
        await model.waitForIdle()
        XCTAssertEqual(model.items.map(\.id), [earlier.id])
        XCTAssertNil(model.lastError)

        // A take is saved (here written straight to the file, so no pass runs yet); its file
        // is gone, so the next panel pass must save `.missing`, and the folder becomes unwritable.
        let take = OutputInboxItem(
            fileURL: folder.appendingPathComponent("moved-away.wav"),
            sourceToolID: .audioRecorder,
            createdAt: Date(timeIntervalSince1970: 200),
            status: .available
        )
        try JSONEncoder().encode([earlier, take]).write(to: storage, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }

        model.requestRefresh(.panel)
        await model.waitForIdle()
        XCTAssertNotNil(model.lastError, "the panel pass reports the failed save")
        XCTAssertEqual(model.items.map(\.id), [take.id, earlier.id], "the new take must still be listed, read-only")
        XCTAssertEqual(model.items(from: .audioRecorder).map(\.id), [take.id, earlier.id], "the tool shelf shows it too")
    }

    func testANoticeShownInAnEarlierAppearanceIsNotShownAgainBeforeTheNextPass() async {
        let store = MemoryInboxStore(rows: [row("take", createdAt: 100)])
        store.failLoading()
        let model = OutputInboxModel(store: store)
        model.panelDidAppear()
        await model.waitForIdle()
        XCTAssertNotNil(model.lastError, "the notice is shown in the first appearance")

        model.panelDidDisappear()
        model.panelDidAppear()
        XCTAssertNil(model.lastError, "a reopened panel must not show the old notice before its pass ends")

        await model.waitForIdle()
        XCTAssertNotNil(model.lastError, "the new pass sets its own notice")
    }

    // MARK: - Snapshot and panel passes

    func testTheRecoveryNoticeWaitsForThePanelAndShowsOnce() async throws {
        let (model, store, storage) = makeModelAtFile()
        let badBytes = Data("{not-json".utf8)
        try FileManager.default.createDirectory(at: storage.deletingLastPathComponent(), withIntermediateDirectories: true)
        try badBytes.write(to: storage)
        var notices: [String] = []
        let subscription = model.$lastError.compactMap { $0 }.sink { notices.append($0) }
        defer { subscription.cancel() }

        // A tool page opens with the panel closed: its snapshot sets the corrupt file aside.
        model.requestRefresh(.snapshot)
        await model.waitForIdle()
        let quarantine = try XCTUnwrap((store as? JSONOutputInboxStore)?.lastQuarantineURL)
        XCTAssertEqual(try Data(contentsOf: quarantine), badBytes, "the bytes are set aside, not lost")
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNil(model.lastError, "a snapshot must not take the notice")

        // A take lands while the panel is closed: its clean snapshot must not clear the notice either.
        try store.addItem(row("take", createdAt: 100))
        await model.waitForIdle()
        XCTAssertEqual(names(model.items), ["take"])
        XCTAssertNil(model.lastError)

        // The panel opens later: its pass shows the notice.
        model.panelDidAppear()
        await model.waitForIdle()
        XCTAssertTrue(try XCTUnwrap(model.lastError).contains("unreadable"))

        // The next panel pass clears it: shown exactly once.
        model.requestRefresh(.panel)
        await model.waitForIdle()
        XCTAssertNil(model.lastError)
        XCTAssertEqual(notices.count, 1, "the notice must be shown exactly once, got \(notices)")
    }

    func testASnapshotNeitherRewritesNorTrimsAndThePanelPassDoes() async throws {
        let (model, _, storage) = makeModelAtFile()
        let folder = storage.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // More missing rows than the bound, in a folder that exists, so a panel pass trims;
        // each still says `.available`, so a panel pass also rewrites availability.
        let bound = JSONOutputInboxStore.maxRetainedMissingCount
        let seeded = (0..<(bound + 5)).map { index in
            OutputInboxItem(
                fileURL: folder.appendingPathComponent("moved-away-\(index).wav"),
                sourceToolID: .audioRecorder,
                createdAt: Date(timeIntervalSince1970: Double(index)),
                status: .available
            )
        }
        try JSONEncoder().encode(seeded).write(to: storage, options: .atomic)
        let before = try Data(contentsOf: storage)
        let trimmed = folder.appendingPathComponent("inbox.trimmed.json")

        model.requestRefresh(.snapshot)
        await model.waitForIdle()

        XCTAssertEqual(model.items.count, bound + 5, "a snapshot lists every row")
        XCTAssertTrue(model.items.allSatisfy { $0.status == .available }, "a snapshot reports the stored status")
        XCTAssertEqual(try Data(contentsOf: storage), before, "a snapshot must leave the inbox file byte-identical")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trimmed.path), "a snapshot must trim nothing")

        model.panelDidAppear()
        await model.waitForIdle()

        XCTAssertEqual(model.items.count, bound, "the panel pass trims missing rows past the bound")
        XCTAssertTrue(model.items.allSatisfy { $0.status == .missing })
        XCTAssertTrue(FileManager.default.fileExists(atPath: trimmed.path), "trimmed rows are kept beside the store")
        XCTAssertNotEqual(try Data(contentsOf: storage), before)
    }

    func testASnapshotListsTheRowsWhenNothingCanBeWritten() async throws {
        let (model, _, storage) = makeModelAtFile()
        let folder = storage.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // The take's file was moved away, so a panel pass would have to save `.missing`.
        let take = OutputInboxItem(
            fileURL: folder.appendingPathComponent("moved-away.wav"),
            sourceToolID: .audioRecorder,
            createdAt: Date(timeIntervalSince1970: 100),
            status: .available
        )
        try JSONEncoder().encode([take]).write(to: storage, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        model.requestRefresh(.snapshot)
        await model.waitForIdle()

        XCTAssertEqual(model.items.map(\.id), [take.id], "a tool page must list readable history")
        XCTAssertNil(model.lastError)

        // The panel pass cannot save the new status and says so.
        model.panelDidAppear()
        await model.waitForIdle()
        XCTAssertNotNil(model.lastError, "the panel pass reports the failed save")
        XCTAssertEqual(model.items.map(\.id), [take.id], "a failed pass keeps the list")
    }

    func testWhileThePanelIsShownAStoreChangeRunsThePanelPass() async throws {
        let (model, store, storage) = makeModelAtFile()
        let folder = storage.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Each take's file is on disk, so only a panel pass turns `.pending` into `.available`.
        func addPendingTake(_ name: String, createdAt seconds: TimeInterval) throws {
            let file = folder.appendingPathComponent("\(name).wav")
            try Data("audio".utf8).write(to: file)
            try store.addItem(OutputInboxItem(
                fileURL: file,
                sourceToolID: .audioRecorder,
                createdAt: Date(timeIntervalSince1970: seconds),
                status: .pending
            ))
        }

        try addPendingTake("closed", createdAt: 100)
        await model.waitForIdle()
        XCTAssertEqual(model.items.map(\.status), [.pending], "with the panel closed a change only lists")

        model.panelDidAppear()
        await model.waitForIdle()
        try addPendingTake("shown", createdAt: 200)
        await model.waitForIdle()
        XCTAssertEqual(model.items.map(\.status), [.available, .available], "a shown panel refreshes on each change")

        model.panelDidDisappear()
        try addPendingTake("closed-again", createdAt: 300)
        await model.waitForIdle()
        XCTAssertEqual(model.items.map(\.status), [.pending, .available, .available])
    }

    func testAPanelRequestDuringASnapshotGetsOnePanelFollowUp() async throws {
        let store = PassRecordingStore(rows: [row("take", createdAt: 100)])
        let model = OutputInboxModel(store: store)

        model.requestRefresh(.snapshot)
        try await store.passEntered.wait("the snapshot entering the store")
        model.requestRefresh(.panel)
        model.requestRefresh(.snapshot)
        store.releaseFirstPass()
        await model.waitForIdle()

        XCTAssertEqual(store.passes, ["list", "refresh"], "one follow-up, and it is the panel's pass")
    }

    // MARK: - Helpers

    /// As `makeModel()`, and returns the inbox file.
    private func makeModelAtFile() -> (OutputInboxModel, any OutputInboxStore, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("OutputInboxModelTests")
            .appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("inbox.json")
        let model = OutputInboxModel { onDidChange in
            JSONOutputInboxStore(storageURL: url, onDidChange: onDidChange)
        }
        return (model, model.store, url)
    }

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

/// Records each pass as "list" (`listItems()`) or "refresh" (`loadRefreshedItems()`) and holds
/// the first one until the test releases it. Locked: passes run off the main actor.
private final class PassRecordingStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private let rows: [OutputInboxItem]
    private var recorded: [String] = []
    private let gate = DispatchSemaphore(value: 0)
    /// Signalled as each pass starts.
    let passEntered = TestEvent()

    init(rows: [OutputInboxItem]) {
        self.rows = rows
    }

    var passes: [String] { lock.withLock { recorded } }

    func releaseFirstPass() {
        gate.signal()
    }

    func listItems() throws -> [OutputInboxItem] {
        pass("list")
    }

    func loadRefreshedItems() throws -> [OutputInboxItem] {
        pass("refresh")
    }

    private func pass(_ kind: String) -> [OutputInboxItem] {
        let isFirst = lock.withLock { () -> Bool in
            recorded.append(kind)
            return recorded.count == 1
        }
        passEntered.signal()
        if isFirst {
            gate.wait()
        }
        return rows
    }

    func addItem(_ item: OutputInboxItem) throws {}
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}
