@testable import AppCore
import CoreTestSupport
import os
import XCTest

@MainActor
final class ShellJobStatusCenterTests: XCTestCase {
    func testEnqueueFakeJobAppearsInSnapshot() async throws {
        let runner = FakeJobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let job = runner.enqueue(
            title: "Track Mix",
            sourceToolID: "downloader",
            activityVerb: "Downloading",
            cancelTarget: .download
        ) { _ in }

        try await waitUntil("the job's row", on: center) { center.jobs.contains { $0.title == job.title } }

        XCTAssertEqual(center.jobs.count, 1)
        let status = try XCTUnwrap(center.jobs.first)
        XCTAssertEqual(status.title, job.title)
        XCTAssertEqual(status.percent, 0.42)
        XCTAssertEqual(status.displayLine, "Downloading “Track Mix” · 42%")
        XCTAssertEqual(status.cancelActionID, job.id.uuidString)
        XCTAssertEqual(status.sourceToolID, "downloader")
        XCTAssertEqual(status.cancelTarget, .download)

        center.cancel(id: try XCTUnwrap(status.cancelActionID))
        XCTAssertEqual(runner.canceledIDs, [job.id])
        try await waitUntil("the cancelled job's row to leave", on: center) { center.jobs.isEmpty }
        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
    }

    func testMultipleJobsTitle() async throws {
        let runner = FakeJobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        _ = runner.enqueue(title: "One", sourceToolID: "downloader") { _ in }
        _ = runner.enqueue(title: "Two", sourceToolID: "stem-separation") { _ in }

        try await waitUntil("both jobs' rows", on: center) { center.jobs.count == 2 }
        XCTAssertEqual(center.compactCopy, "2 jobs running")
        XCTAssertEqual(ShellJobStatusCopy.multipleJobsTitle(count: 2), "2 jobs running")
    }

    /// A runner job without a verb shows its title alone, and the keys never reach it.
    func testRunnerJobWithoutVerbOrTargetShowsItsTitle() async throws {
        let runner = FakeJobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        _ = runner.enqueue(title: "Sample Job", sourceToolID: "dev-tool") { _ in }

        try await waitUntil("the job's row", on: center) { center.jobs.count == 1 }
        XCTAssertEqual(center.jobs.first?.displayLine, "Sample Job · 42%")
        XCTAssertNil(center.jobs.first?.cancelTarget)
    }

    func testConverterExtraJobCancelMapsToStopAfterCurrent() async throws {
        let runner = FakeJobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let stopFlag = CancelFlag()
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.converter,
            status: converterRow(),
            cancel: { stopFlag.mark() }
        )

        try await waitUntil("the converter's row", on: center) {
            center.jobs.contains { $0.id == ShellJobExtraSourceID.converter.rawValue }
        }
        center.cancel(id: ShellJobExtraSourceID.converter.rawValue)
        XCTAssertTrue(stopFlag.isMarked)
    }

    func testQueuedRunnerUpdateDoesNotRestoreRemovedExtraJob() async throws {
        let runner = FakeJobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        // The second request means the center has read the first (empty) update.
        try await runner.updateRequested.wait("the center reading the runner's first update", times: 2)
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.converter,
            status: converterRow()
        )
        XCTAssertTrue(center.jobs.contains { $0.id == ShellJobExtraSourceID.converter.rawValue })

        // Main stays blocked until the center has read the runner update off main,
        // so the publish it queues lands behind the main-thread removal of the converter row.
        let job = runner.enqueue(title: "Track Mix", sourceToolID: "downloader") { _ in }
        blockUntil(runner.updateRequested, times: 3, "the center reading the job's update off main")
        center.setExtraJob(sourceID: ShellJobExtraSourceID.converter, status: nil)

        try await waitUntil("the job's row", on: center) { center.jobs.contains { $0.title == job.title } }
        // The publish the off-main read queued runs before this barrier.
        await drainMainQueue()
        XCTAssertFalse(center.jobs.contains { $0.id == ShellJobExtraSourceID.converter.rawValue })
    }

    func testRealJobRunnerCancelRemovesShellStatus() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let release = AsyncGate()
        let job = runner.enqueue(title: "Cancelable", sourceToolID: "downloader") { progress in
            progress.update(progress: 0.2, message: "Waiting")
            await release.wait()
        }

        try await waitUntil("the job's row", on: center) { center.jobs.contains { $0.title == job.title } }
        XCTAssertEqual(center.jobs.first?.title, job.title)
        center.cancel(id: job.id.uuidString)
        try await waitUntil("the cancelled job's row to leave", on: center) { center.jobs.isEmpty }
        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        release.open()
    }

    private func converterRow() -> ShellJobStatus {
        ShellJobStatus(
            id: ShellJobExtraSourceID.converter.rawValue,
            title: "Loop.m4a",
            cancelActionID: ShellJobExtraSourceID.converter.rawValue,
            activityVerb: "Converting"
        )
    }

}

private final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var marked = false

    func mark() {
        lock.withLock { marked = true }
    }

    var isMarked: Bool {
        lock.withLock { marked }
    }
}

private final class FakeJobRunner: JobRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Job] = []
    private var subscriptions: [SnapshotSubscription] = []
    private(set) var canceledIDs: [Job.ID] = []
    /// Signalled each time a reader of `allUpdates()` asks for its next update, so the
    /// n-th signal shows that it has finished with update n - 1.
    let updateRequested = TestEvent()

    func listJobs() -> [Job] {
        lock.withLock { stored }
    }

    func job(id: Job.ID) -> Job? {
        lock.withLock { stored.first { $0.id == id } }
    }

    func snapshot() -> [Job] {
        lock.withLock { stored.filter { !$0.state.isTerminal } }
    }

    /// Each update is made when the reader asks for it (`updateRequested`); a reader
    /// gets the newest snapshot, as from the runner's `bufferingNewest(1)` stream.
    func allUpdates() -> AsyncStream<[Job]> {
        let subscription = lock.withLock { () -> SnapshotSubscription in
            let subscription = SnapshotSubscription(first: stored.filter { !$0.state.isTerminal })
            subscriptions.append(subscription)
            return subscription
        }
        let updateRequested = updateRequested
        return AsyncStream(
            unfolding: {
                updateRequested.signal()
                return await subscription.next()
            },
            onCancel: { subscription.finish() }
        )
    }

    @discardableResult
    func enqueue(
        title: String,
        sourceToolID: ToolFeatureID,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        let job = Job(
            sourceToolID: sourceToolID,
            title: title,
            activityVerb: activityVerb,
            cancelTarget: cancelTarget,
            state: .running,
            progress: 0.42,
            message: "Running"
        )
        _ = operation
        lock.withLock {
            stored.append(job)
        }
        emitSnapshot()
        return job
    }

    func cancelJob(id: Job.ID) {
        lock.withLock {
            canceledIDs.append(id)
            if let index = stored.firstIndex(where: { $0.id == id }) {
                stored[index].state = .canceled
                stored[index].message = "Canceled"
                stored[index].finishedAt = Date()
            }
        }
        emitSnapshot()
    }

    private func emitSnapshot() {
        let payload = lock.withLock { () -> ([SnapshotSubscription], [Job]) in
            (subscriptions, stored.filter { !$0.state.isTerminal })
        }
        for subscription in payload.0 {
            subscription.push(payload.1)
        }
    }
}

/// One reader's runner updates: the newest snapshot waits until the reader asks for it.
private final class SnapshotSubscription: Sendable {
    private enum Next: Sendable {
        case snapshot([Job])
        case finished
    }

    private struct State: Sendable {
        var pending: [Job]?
        var reader: CheckedContinuation<[Job]?, Never>?
        var isFinished = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(first: [Job]) {
        state = OSAllocatedUnfairLock(initialState: State(pending: first))
    }

    func push(_ jobs: [Job]) {
        let reader = state.withLock { state -> CheckedContinuation<[Job]?, Never>? in
            guard let reader = state.reader else {
                state.pending = jobs
                return nil
            }
            state.reader = nil
            return reader
        }
        reader?.resume(returning: jobs)
    }

    func finish() {
        let reader = state.withLock { state -> CheckedContinuation<[Job]?, Never>? in
            state.isFinished = true
            let reader = state.reader
            state.reader = nil
            return reader
        }
        reader?.resume(returning: nil)
    }

    func next() async -> [Job]? {
        await withCheckedContinuation { reader in
            let ready = state.withLock { state -> Next? in
                if state.isFinished { return .finished }
                if let pending = state.pending {
                    state.pending = nil
                    return .snapshot(pending)
                }
                state.reader = reader
                return nil
            }
            switch ready {
            case .snapshot(let jobs): reader.resume(returning: jobs)
            case .finished: reader.resume(returning: nil)
            case nil: break
            }
        }
    }
}

private actor AsyncGate {
    private var isOpen = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { continuation in
            continuations.append(continuation)
        }
    }

    nonisolated func open() {
        Task { await openIsolated() }
    }

    private func openIsolated() {
        guard !isOpen else { return }
        isOpen = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}
