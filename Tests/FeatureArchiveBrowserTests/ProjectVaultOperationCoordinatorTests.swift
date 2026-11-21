import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Combine
import Foundation
import XCTest

/// Focused owner tests for `ProjectVaultOperationCoordinator`: serial
/// dispatch, cancel/requeue per-request accounting, bounded retry
/// cancellation/reset, and observation/lifetime. Deterministic entry gates;
/// every wait ends on a published change, a callback or a finished task.
@MainActor
final class ProjectVaultOperationCoordinatorTests: XCTestCase {
    final class StatusBox {
        var last: String?
        var all: [String] = []
    }

    private func makeTrackedCoordinator(rootIDs: [UUID?]) -> (ProjectVaultOperationCoordinator, StatusBox) {
        let box = StatusBox()
        let coordinator = ProjectVaultOperationCoordinator()
        coordinator.currentRootIDs = { rootIDs }
        coordinator.currentStatusBase = { box.last }
        coordinator.onStatus = {
            box.last = $0
            if let message = $0 { box.all.append(message) }
        }
        coordinator.refreshPresentationForDispatch = {}
        coordinator.onActiveChanged = {}
        coordinator.onLogStart = { _ in }
        coordinator.onLogFinish = { _, _, _ in }
        coordinator.onQueueDrained = {}
        return (coordinator, box)
    }

    // MARK: - Serial queue with deterministic entry

    func testSerialDispatchRunsOneAtATimeInOrder() async throws {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gateA = TestGate()
        let gateB = TestGate()
        defer {
            gateA.open()
            gateB.open()
        }
        var order: [String] = []

        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "Starting A",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            await gateA.enterAndWait()
            order.append("a")
            return true
        }
        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "Starting B",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            await gateB.enterAndWait()
            order.append("b")
            return true
        }

        try await gateA.waitForEntry("the first operation at its gate")
        XCTAssertEqual(coordinator.activeOperation?.songID, "a")
        XCTAssertEqual(coordinator.pendingOperations.map(\.songID), ["b"])
        XCTAssertEqual(coordinator.busySongIDs, ["a", "b"])
        // Duplicate by song AND project identity is prevented.
        XCTAssertFalse(coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "dup",
            rootIDs: [nil, nil], trigger: .manual
        ) { true })
        XCTAssertFalse(coordinator.enqueue(
            songID: "other", projectKey: "key-a", songName: "Other",
            label: "Archive", startMessage: "dup",
            rootIDs: [nil, nil], trigger: .manual
        ) { true })

        gateA.open()
        try await gateB.waitForEntry("the second operation at its gate")
        XCTAssertEqual(coordinator.activeOperation?.songID, "b")
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
        gateB.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle && coordinator.activeOperation == nil }
        XCTAssertEqual(order, ["a", "b"])
        XCTAssertEqual(coordinator.queueBatchCount, 2)
        XCTAssertTrue(coordinator.queueFailures.isEmpty)
        XCTAssertNil(coordinator.queueTask)
    }

    // MARK: - Cancel / requeue per-request accounting

    func testCancelRequeueKeepsPerRequestCounts() async throws {
        let (coordinator, box) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gateA = TestGate()
        defer { gateA.open() }
        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "Starting A",
            rootIDs: [nil, nil], trigger: nil
        ) {
            await gateA.enterAndWait()
            return false
        }
        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "Starting B",
            rootIDs: [nil, nil], trigger: nil
        ) { true }
        try await waitUntil("song b's waiting request", on: coordinator) { coordinator.pendingOperations.contains(where: { $0.songID == "b" }) }

        coordinator.cancelQueued(songID: "b", songTitle: "B")
        XCTAssertFalse(coordinator.pendingOperations.contains(where: { $0.songID == "b" }))
        XCTAssertEqual(coordinator.canceledRequestCountForBatch, 1)
        XCTAssertEqual(coordinator.canceledIDsForBatch, ["b"])
        XCTAssertFalse(coordinator.busySongIDs.contains("b"))

        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "Starting B",
            rootIDs: [nil, nil], trigger: nil
        ) { true }
        XCTAssertEqual(coordinator.queueBatchCount, 3)
        coordinator.cancelQueued(songID: "b", songTitle: "B")
        XCTAssertEqual(coordinator.canceledRequestCountForBatch, 2)
        XCTAssertEqual(coordinator.canceledIDsForBatch, ["b"])

        coordinator.confirmStopActiveTransfer()
        gateA.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle }
        XCTAssertEqual(coordinator.stoppedRequestCountForBatch, 1)
        XCTAssertEqual(coordinator.stoppedIDsForBatch, ["a"])
        let footer = try XCTUnwrap(box.last)
        XCTAssertTrue(footer.contains("0 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("1 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("2 cancelled"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 3"), "footer was: \(footer)")
    }

    func testCancelAllPendingCountsEveryRequest() async throws {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gate = TestGate()
        defer { gate.open() }
        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "A",
            rootIDs: [nil, nil], trigger: nil
        ) {
            await gate.enterAndWait()
            return true
        }
        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "B",
            rootIDs: [nil, nil], trigger: nil
        ) { true }
        coordinator.enqueue(
            songID: "c", projectKey: "key-c", songName: "C",
            label: "Archive", startMessage: "C",
            rootIDs: [nil, nil], trigger: nil
        ) { true }
        try await waitUntil("two waiting requests", on: coordinator) { coordinator.pendingOperations.count == 2 }
        // Active holds the first; cancel-all records one request per pending item.
        coordinator.cancelAllPending()
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
        XCTAssertEqual(coordinator.canceledRequestCountForBatch, 2)
        XCTAssertEqual(coordinator.canceledIDsForBatch, ["b", "c"])
        XCTAssertTrue(coordinator.busySongIDs.contains("a"))
        gate.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle }
    }

    // MARK: - Done revoke preserves manual work

    /// Duplicate prevention (by song) means one song can never hold two
    /// pending requests, so Done/manual separation is exercised with distinct
    /// songs plus an active-manual same-song guard. Revoking the manual song
    /// leaves it untouched; revoking Done removes only Done.
    func testRevokeDonePreservesManualRequests() async throws {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gate = TestGate()
        defer { gate.open() }
        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "A",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            await gate.enterAndWait()
            return false
        }
        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive", startMessage: "B",
            rootIDs: [nil, nil], trigger: .workflowDone
        ) { true }
        coordinator.enqueue(
            songID: "c", projectKey: "key-c", songName: "C",
            label: "Archive", startMessage: "C manual",
            rootIDs: [nil, nil], trigger: .manual
        ) { true }
        try await waitUntil("two waiting requests", on: coordinator) { coordinator.pendingOperations.count == 2 }

        // Revoking the manual song is a no-op: Done-only revocation never
        // touches manual triggers.
        coordinator.revokeDoneWork(songID: "c")
        XCTAssertEqual(Set(coordinator.pendingOperations.map(\.songID)), ["b", "c"])
        XCTAssertTrue(coordinator.busySongIDs.contains("c"))
        XCTAssertEqual(
            coordinator.pendingOperations.first(where: { $0.songID == "c" })?.trigger,
            .manual
        )

        // Active manual same-song guard: revoking the active manual song
        // never stops its transfer.
        coordinator.revokeDoneWork(songID: "a")
        XCTAssertEqual(coordinator.activeOperation?.songID, "a")
        XCTAssertTrue(coordinator.busySongIDs.contains("a"))

        // Revoking Done removes only the Done request; the manual survivor
        // keeps the song busy with no spurious cancel message.
        coordinator.revokeDoneWork(songID: "b")
        XCTAssertEqual(coordinator.pendingOperations.map(\.songID), ["c"])
        XCTAssertFalse(coordinator.busySongIDs.contains("b"))
        XCTAssertTrue(coordinator.busySongIDs.contains("c"))
        XCTAssertNil(coordinator.retryTasks["b"])

        coordinator.cancelQueued(songID: "c", songTitle: "C")
        XCTAssertFalse(coordinator.busySongIDs.contains("c"))
        coordinator.confirmStopActiveTransfer()
        gate.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle }
    }

    // MARK: - Bounded retry + capacity

    func testBoundedRetryBudgetAndCancelReset() async throws {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        coordinator.doneRetryDelay = .milliseconds(20)
        var legitimateFires = 0
        var canceledFires = 0
        XCTAssertTrue(coordinator.scheduleRetry(for: "s") { canceledFires += 1 })
        let cancelledRetry = try XCTUnwrap(coordinator.retryTasks["s"])
        XCTAssertEqual(coordinator.retryAttemptCounts["s"], 1)
        // A second schedule while one waits is refused (same budget).
        XCTAssertFalse(coordinator.scheduleRetry(for: "s") { legitimateFires += 1 })
        coordinator.cancelPendingRetry(for: "s")
        XCTAssertNil(coordinator.retryTasks["s"])
        XCTAssertNil(coordinator.retryAttemptCounts["s"])
        // The cancelled timer ends without firing: a missed cancel would fire
        // and increment the canceled counter.
        await cancelledRetry.value
        XCTAssertEqual(canceledFires, 0, "cancelled retry must never fire")

        // Exhaust the budget: three schedules succeed, the fourth is refused.
        let fired = TestEvent()
        for attempt in 1...3 {
            XCTAssertTrue(coordinator.scheduleRetry(for: "s") {
                legitimateFires += 1
                fired.signal()
            })
            try await fired.wait("retry \(attempt)", times: attempt)
            XCTAssertNil(coordinator.retryTasks["s"])
        }
        XCTAssertEqual(coordinator.retryAttemptCounts["s"], 3)
        XCTAssertFalse(coordinator.scheduleRetry(for: "s") { legitimateFires += 1 })
        // Explicit confirmation restarts the budget.
        coordinator.cancelPendingRetry(for: "s")
        XCTAssertTrue(coordinator.scheduleRetry(for: "s") {
            legitimateFires += 1
            fired.signal()
        })
        try await fired.wait("the retry after the reset", times: 4)
        XCTAssertNil(coordinator.retryTasks["s"])
        XCTAssertEqual(legitimateFires, 4, "exactly 4 legitimate retries must fire")
        XCTAssertEqual(canceledFires, 0, "cancelled retry must never fire")
    }

    func testCapacityPostponementRelease() {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        XCTAssertFalse(coordinator.isCapacityPostponed(songID: "s"))
        coordinator.noteCapacityPostponed(songID: "s")
        XCTAssertTrue(coordinator.isCapacityPostponed(songID: "s"))
        coordinator.noteSuccessfulTransfer(for: "s")
        XCTAssertFalse(coordinator.isCapacityPostponed(songID: "s"))
        XCTAssertNil(coordinator.retryTasks["s"])

        coordinator.noteCapacityPostponed(songID: "s")
        coordinator.cancelDoneRetry(for: "s")
        XCTAssertFalse(coordinator.isCapacityPostponed(songID: "s"))
    }

    // MARK: - Missing folder validation fails closed

    /// Absent `currentRootIDs` must fail without running the transfer. The
    /// captured `rootIDs` are empty so a nil callback cannot fall back to an
    /// empty-ID match; cleanup, failure accounting, log finish, and drain run
    /// through the normal failure path.
    func testMissingFolderValidationFailsClosedWithoutRunningTransfer() async throws {
        let box = StatusBox()
        let coordinator = ProjectVaultOperationCoordinator()
        coordinator.currentStatusBase = { box.last }
        coordinator.onStatus = {
            box.last = $0
            if let message = $0 { box.all.append(message) }
        }
        var didRefresh = false
        coordinator.refreshPresentationForDispatch = { didRefresh = true }
        coordinator.onActiveChanged = {}
        coordinator.onLogStart = { _ in }
        var finishes: [(label: String, succeeded: Bool, stopped: Bool)] = []
        coordinator.onLogFinish = { label, succeeded, stopped in
            finishes.append((label, succeeded, stopped))
        }
        var didDrain = false
        coordinator.onQueueDrained = { didDrain = true }
        XCTAssertNil(coordinator.currentRootIDs, "folder-check callback must be absent for this test")

        var performRan = false
        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "Starting A",
            rootIDs: [], trigger: .manual
        ) {
            performRan = true
            return true
        }
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle && coordinator.activeOperation == nil }
        XCTAssertTrue(didRefresh, "dispatch must refresh presentation before the folder check")
        XCTAssertFalse(performRan, "no transfer may run without folder validation")
        XCTAssertEqual(coordinator.queueFailures, ["A"])
        XCTAssertTrue(coordinator.busySongIDs.isEmpty)
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
        XCTAssertNil(coordinator.queueTask)
        XCTAssertEqual(finishes.count, 1)
        XCTAssertEqual(finishes.first?.succeeded, false)
        XCTAssertEqual(finishes.first?.stopped, false)
        XCTAssertTrue(didDrain, "drain must run after the failed dispatch")
        XCTAssertTrue(
            box.all.contains(where: { $0.contains("folder validation was unavailable") }),
            "status must explain unavailable folder validation, got: \(box.all)"
        )
    }

    /// Removing the folder-check callback while a second request waits behind
    /// a gated first operation must fail only the waiting request: the gated
    /// operation already passed validation and completes, the waiter never
    /// performs and fails closed through normal advance/drain.
    func testRemovedFolderValidationFailsWaitingRequestBehindGatedOperation() async throws {
        let (coordinator, box) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gateA = TestGate()
        defer { gateA.open() }
        var order: [String] = []
        var finishes: [(label: String, succeeded: Bool, stopped: Bool)] = []
        coordinator.onLogFinish = { label, succeeded, stopped in
            finishes.append((label, succeeded, stopped))
        }
        var didDrain = false
        coordinator.onQueueDrained = { didDrain = true }

        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive A", startMessage: "Starting A",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            await gateA.enterAndWait()
            order.append("a")
            return true
        }
        coordinator.enqueue(
            songID: "b", projectKey: "key-b", songName: "B",
            label: "Archive B", startMessage: "Starting B",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            order.append("b")
            return true
        }

        // The first operation is already inside `perform`, so it passed the
        // folder check before the callback disappears.
        try await gateA.waitForEntry("the first operation at its gate")
        XCTAssertEqual(coordinator.pendingOperations.map(\.songID), ["b"])
        coordinator.currentRootIDs = nil
        gateA.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle && coordinator.activeOperation == nil }
        XCTAssertEqual(order, ["a"], "waiting request must never perform after validation disappears")
        XCTAssertEqual(coordinator.queueFailures, ["B"])
        XCTAssertTrue(coordinator.pendingOperations.isEmpty)
        XCTAssertTrue(coordinator.busySongIDs.isEmpty)
        XCTAssertNil(coordinator.queueTask)
        XCTAssertTrue(didDrain, "drain must run after the queue advances past the failed waiter")
        XCTAssertEqual(finishes.map(\.label), ["Archive A", "Archive B"])
        XCTAssertEqual(finishes.map(\.succeeded), [true, false])
        XCTAssertTrue(
            box.all.contains(where: { $0.contains("folder validation was unavailable") }),
            "status must explain unavailable folder validation, got: \(box.all)"
        )
    }

    // MARK: - Lifetime

    func testTeardownCancelsDelayedRetry() async throws {
        let (coordinator, _) = makeTrackedCoordinator(rootIDs: [nil, nil])
        coordinator.doneRetryDelay = .milliseconds(50)
        var fired = false
        XCTAssertTrue(coordinator.scheduleRetry(for: "s") { fired = true })
        let retry = try XCTUnwrap(coordinator.retryTasks["s"])
        coordinator.cancelForTeardown()
        XCTAssertNil(coordinator.retryTasks["s"])
        // The cancelled timer ends without firing.
        await retry.value
        XCTAssertFalse(fired)
    }

    // MARK: - Coordinator-to-VM notification forwarding

    /// Verifies the owner emits its narrow callbacks (status, active-change,
    /// logging, drain) across one serial operation without asserting exact
    /// publish counts. Views observe only pending/active/busy/messages; batch
    /// bookkeeping stays non-published.
    func testCoordinatorForwardsStatusActiveLogAndDrain() async throws {
        let (coordinator, box) = makeTrackedCoordinator(rootIDs: [nil, nil])
        let gate = TestGate()
        defer { gate.open() }
        var didEnterActive = false
        var didExitActive = false
        var didLogStart = false
        var didLogFinish = false
        var didDrain = false
        coordinator.onActiveChanged = { [weak coordinator] in
            guard let coordinator else { return }
            if coordinator.activeOperation != nil {
                didEnterActive = true
            } else {
                didExitActive = true
            }
        }
        coordinator.onLogStart = { _ in didLogStart = true }
        coordinator.onLogFinish = { _, _, _ in didLogFinish = true }
        coordinator.onQueueDrained = { didDrain = true }

        coordinator.enqueue(
            songID: "a", projectKey: "key-a", songName: "A",
            label: "Archive", startMessage: "Starting A",
            rootIDs: [nil, nil], trigger: .manual
        ) {
            await gate.enterAndWait()
            return true
        }
        try await gate.waitForEntry("the operation at its gate")
        XCTAssertTrue(didEnterActive, "active-change must fire on entry")
        XCTAssertTrue(didLogStart, "log-start must fire on entry")
        XCTAssertEqual(box.last, "Starting A")
        gate.open()
        try await waitUntil("the queue to finish", on: coordinator) { coordinator.isIdle && coordinator.activeOperation == nil }
        XCTAssertTrue(didExitActive, "active-change must fire on exit")
        XCTAssertTrue(didLogFinish, "log-finish must fire on exit")
        XCTAssertTrue(didDrain, "drain must fire after the last operation")
    }

    /// View-model forwarding: removing a per-song message through the owner
    /// emits `VM.objectWillChange` with no status callback involved. Fails if
    /// the view model's `forwardChanges(of: vaultOperations)` is removed; does not
    /// pass merely via VM status/other Published mutations because the removal
    /// path publishes only `operationMessages`.
    func testOperationMessageRemovalPublishes() async throws {
        let viewModel = ArchiveLibraryStore(
            context: TestToolContext.make(),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        defer { viewModel.vault.operations.cancelForTeardown() }
        let gate = TestGate()
        defer { gate.open() }
        let rootIDs = viewModel.vault.vaultQueueRootIDs
        viewModel.vault.operations.enqueue(
            songID: "fwd-a", projectKey: "fwd-key-a", songName: "Fwd A",
            label: "Archive", startMessage: "Starting Fwd A",
            rootIDs: rootIDs, trigger: .manual
        ) {
            await gate.enterAndWait()
            return true
        }
        viewModel.vault.operations.enqueue(
            songID: "fwd-b", projectKey: "fwd-key-b", songName: "Fwd B",
            label: "Archive", startMessage: "Starting Fwd B",
            rootIDs: rootIDs, trigger: .manual
        ) { true }
        try await waitUntil("the second request waiting", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == "fwd-b" }) }

        // Build a real per-song message by canceling the queued request while
        // a different operation is gated.
        viewModel.vault.operations.cancelQueued(songID: "fwd-b", songTitle: "Fwd B")
        XCTAssertEqual(
            viewModel.vault.operations.operationMessages["fwd-b"],
            "Queued request cancelled. No project files were changed."
        )

        final class ForwardFlag: @unchecked Sendable { var didNotify = false }
        let flag = ForwardFlag()
        let subscription = viewModel.ownerChanges.sink { _ in flag.didNotify = true }
        defer { subscription.cancel() }
        flag.didNotify = false

        // This mutation alone has no status callback, so a notification
        // proves the queue owner publishes it to the views that observe it.
        viewModel.vault.operations.removeOperationMessage(forKey: "fwd-b")
        XCTAssertNil(viewModel.vault.operations.operationMessages["fwd-b"])
        XCTAssertTrue(flag.didNotify, "the queue owner must publish an operationMessages removal")

        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.activeOperation == nil && viewModel.vault.operations.busySongIDs.isEmpty }
    }

    /// View-model mirror: the shell job row appears while the coordinator owns
    /// an active operation and clears when it drains. Asserts entry/exit
    /// presence only, never exact publish counts.
    func testViewModelMirrorsCoordinatorActiveJobEntryExit() async throws {
        let viewModel = ArchiveLibraryStore(
            context: TestToolContext.make(),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        defer { viewModel.vault.operations.cancelForTeardown() }
        let gate = TestGate()
        defer { gate.open() }
        let rootIDs = viewModel.vault.vaultQueueRootIDs
        viewModel.vault.operations.enqueue(
            songID: "vm-job", projectKey: "vm-job-key", songName: "VM Job",
            label: "Archive", startMessage: "Starting VM Job",
            rootIDs: rootIDs, trigger: .manual
        ) {
            await gate.enterAndWait()
            return true
        }
        try await waitUntil("the transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation != nil }
        XCTAssertTrue(
            viewModel.jobStatusCenter.jobs.contains(where: { $0.id == ShellJobExtraSourceID.vaultTransfer.rawValue }),
            "vault-transfer job must be present while active"
        )
        let vaultRow = try XCTUnwrap(viewModel.jobStatusCenter.jobs.first { $0.id == ShellJobExtraSourceID.vaultTransfer.rawValue })
        XCTAssertEqual(vaultRow.displayLine, "Transferring “VM Job”")
        XCTAssertEqual(vaultRow.cancelTarget, .vaultTransfer)
        XCTAssertNil(vaultRow.sourceToolID)
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.activeOperation == nil && viewModel.vault.operations.busySongIDs.isEmpty }
        try await waitUntil("the transfer row to leave the jobs", on: viewModel.jobStatusCenter) {
            !viewModel.jobStatusCenter.jobs.contains(where: { $0.id == ShellJobExtraSourceID.vaultTransfer.rawValue })
        }
    }

    // MARK: - Weak lifetime (owner release cancels pending retry)

    /// Releasing the coordinator cancels its sleeping retry directly via its
    /// Sendable task handles in `deinit`; the callback never fires after dealloc.
    func testWeakLifetimeCancelsPendingRetry() async throws {
        weak var weakCoordinator: ProjectVaultOperationCoordinator?
        var fired = false
        let retry: Task<Void, Never>
        do {
            let coordinator = ProjectVaultOperationCoordinator()
            weakCoordinator = coordinator
            coordinator.doneRetryDelay = .milliseconds(50)
            XCTAssertTrue(coordinator.scheduleRetry(for: "s") { fired = true })
            retry = try XCTUnwrap(coordinator.retryTasks["s"])
        }
        XCTAssertNil(weakCoordinator, "coordinator must deallocate with its owner scope")
        // The timer cancelled in `deinit` ends without firing.
        await retry.value
        XCTAssertTrue(retry.isCancelled, "deinit must cancel the pending retry")
        XCTAssertFalse(fired, "pending retry must not fire after owner released")
    }

    /// The view model solely owns its coordinator, so releasing the view
    /// model releases the owner and cancels any pending retry. The retry
    /// delay outlasts every wait here, so only the cancel can end the timer.
    func testViewModelReleaseCancelsPendingRetry() async throws {
        // The closure holds the weak references itself: capturing local `weak var`s in the
        // escaping condition fails region-based isolation checking in release builds.
        let released: @MainActor () -> Bool
        var fired = false
        let retry: Task<Void, Never>
        do {
            let viewModel = ArchiveLibraryStore(
                context: TestToolContext.make(),
                archiveRootWatcher: NoopArchiveRootWatcher()
            )
            let operations = viewModel.vault.operations
            released = { [weak viewModel, weak operations] in viewModel == nil && operations == nil }
            operations.doneRetryDelay = .seconds(60)
            XCTAssertTrue(operations.scheduleRetry(for: "vm-lifetime") { fired = true })
            retry = try XCTUnwrap(operations.retryTasks["vm-lifetime"])
        }
        // The view model goes once its launch work ends; its coordinator's `deinit`
        // then cancels the timer, which ends without firing.
        let retryEnded = TestEvent()
        Task {
            await retry.value
            retryEnded.signal()
        }
        try await retryEnded.wait("the released view model's retry to end")
        XCTAssertTrue(released())
        XCTAssertTrue(retry.isCancelled, "releasing the view model must cancel the pending retry")
        XCTAssertFalse(fired, "pending retry must not fire after view model released")
    }
}
