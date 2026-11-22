@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import XCTest

final class JobRunnerTests: XCTestCase {
    func testCompletesSuccessfulJob() async throws {
        let runner = JobRunner()
        let queued = runner.enqueue(title: "Success", sourceToolID: .wavConverter) { progress in
            progress.update(progress: 0.5, message: "Halfway")
            progress.log("Work started")
        }

        XCTAssertEqual(queued.state, .queued)

        let completed = try await waitForJob(queued.id, in: runner, state: .completed)
        XCTAssertEqual(completed.progress, 1.0)
        XCTAssertEqual(completed.message, "Halfway")
        XCTAssertEqual(completed.logEntries.map(\.message), ["Work started"])
        XCTAssertNotNil(completed.startedAt)
        XCTAssertNotNil(completed.finishedAt)
    }

    func testFailsJobWithMessage() async throws {
        let runner = JobRunner()
        let queued = runner.enqueue(title: "Failure", sourceToolID: .wavConverter) { _ in
            throw SampleJobError.expected
        }

        let failed = try await waitForJob(queued.id, in: runner, state: .failed)
        XCTAssertEqual(failed.message, SampleJobError.expected.localizedDescription)
        XCTAssertNotNil(failed.finishedAt)
    }

    func testCancelTransitionsRunningJob() async throws {
        let runner = JobRunner()
        let queued = runner.enqueue(title: "Cancelable", sourceToolID: .wavConverter) { progress in
            progress.update(progress: 0.2, message: "Waiting")
            try await runUntilCancelled()
        }

        _ = try await waitForJob(queued.id, in: runner, state: .running)
        runner.cancelJob(id: queued.id)

        let canceled = try await waitForJob(queued.id, in: runner, state: .canceled)
        XCTAssertEqual(canceled.message, "Canceled")
        XCTAssertNotNil(canceled.finishedAt)
    }

    func testCancelDoesNotRewriteCompletedOrFailedJobs() async throws {
        let runner = JobRunner()
        let completedID = runner.enqueue(title: "Done", sourceToolID: .wavConverter) { _ in }.id
        let failedID = runner.enqueue(title: "Failed", sourceToolID: .wavConverter) { _ in
            throw SampleJobError.expected
        }.id

        let completed = try await waitForJob(completedID, in: runner, state: .completed)
        let failed = try await waitForJob(failedID, in: runner, state: .failed)
        runner.cancelJob(id: completedID)
        runner.cancelJob(id: failedID)

        XCTAssertEqual(runner.job(id: completedID), completed)
        XCTAssertEqual(runner.job(id: failedID), failed)
    }

    func testImmediateCompletionRemovesTaskHandle() async throws {
        let taskFinished = TestEvent()
        let runner = JobRunner(taskFinished: { _ in taskFinished.signal() })
        let id = runner.enqueue(title: "Immediate", sourceToolID: .wavConverter) { _ in }.id

        _ = try await waitForJob(id, in: runner, state: .completed)
        try await taskFinished.wait("the runner finishes the job's task")
        XCTAssertEqual(runner.activeTaskCount, 0)
    }

    func testLogRetentionKeepsNewestEntries() async throws {
        let runner = JobRunner(maximumLogEntriesPerJob: 3)
        let id = runner.enqueue(title: "Logs", sourceToolID: .wavConverter) { progress in
            for index in 0..<5 {
                progress.log("entry-\(index)")
            }
        }.id

        let completed = try await waitForJob(id, in: runner, state: .completed)
        XCTAssertEqual(completed.logEntries.map(\.message), ["entry-2", "entry-3", "entry-4"])
    }

    func testLogRetentionHonorsByteBudgetAndKeepsNewestEntries() async throws {
        let runner = JobRunner(
            maximumLogEntriesPerJob: 10,
            maximumLogBytesPerJob: 12,
            maximumLogEntryBytes: 12
        )
        let id = runner.enqueue(title: "Logs", sourceToolID: .wavConverter) { progress in
            progress.log("first")
            progress.log("second")
            progress.log("third")
        }.id

        let completed = try await waitForJob(id, in: runner, state: .completed)
        XCTAssertEqual(completed.logEntries.map(\.message), ["second", "third"])
        XCTAssertLessThanOrEqual(
            completed.logEntries.reduce(into: 0) { $0 += $1.message.utf8.count },
            12
        )
    }

    func testFailureMessageIsBoundedWithoutChangingTerminalState() async throws {
        let runner = JobRunner(maximumSnapshotTextBytes: 12)
        let id = runner.enqueue(title: "Failure", sourceToolID: .wavConverter) { _ in
            throw LongFailureError()
        }.id

        let failed = try await waitForJob(id, in: runner, state: .failed)
        XCTAssertEqual(failed.state, .failed)
        XCTAssertLessThanOrEqual(failed.message.utf8.count, 12)
        XCTAssertTrue(failed.message.hasSuffix("…"))
    }

    func testUpdateStreamEmitsTerminalStateAndFinishes() async throws {
        let runner = JobRunner()
        let release = AsyncGate()
        let id = runner.enqueue(title: "Stream", sourceToolID: .wavConverter) { progress in
            progress.update(progress: 0.5, message: "Halfway")
            await release.wait()
        }.id
        let stream = runner.updates(for: id)
        let collector = Task { () -> [JobState] in
            var states: [JobState] = []
            for await update in stream {
                states.append(update.state)
            }
            return states
        }

        _ = try await waitForJob(id, in: runner, state: .running)
        release.open()
        let states = await collector.value

        XCTAssertEqual(states.last, .completed)
        XCTAssertTrue(states.contains(.running))
        XCTAssertEqual(states.filter(\.isTerminal).count, 1)
    }

    func testSlowUpdateStreamCoalescesToLatestFailedSnapshot() async throws {
        let runner = JobRunner()
        let release = AsyncGate()
        let id = runner.enqueue(title: "Stream", sourceToolID: .wavConverter) { progress in
            await release.wait()
            for index in 0..<1_000 {
                progress.update(progress: Double(index) / 1_000, message: "Update \(index)")
                progress.log("log-\(index)")
            }
            throw SampleJobError.expected
        }.id
        let stream = runner.updates(for: id)

        _ = try await waitForJob(id, in: runner, state: .running)
        release.open()
        _ = try await waitForJob(id, in: runner, state: .failed)

        var iterator = stream.makeAsyncIterator()
        let terminal = await iterator.next()
        XCTAssertEqual(terminal?.state, .failed)
        XCTAssertEqual(terminal?.message, SampleJobError.expected.localizedDescription)
        let following = await iterator.next()
        XCTAssertNil(following)
    }

    func testTenThousandImmediateJobsRemainBoundedAndReleaseHandles() async throws {
        let tasksFinished = TestEvent()
        let runner = JobRunner(maximumRetainedJobs: 100, taskFinished: { _ in tasksFinished.signal() })
        for index in 0..<10_000 {
            runner.enqueue(title: "Job \(index)", sourceToolID: .wavConverter) { _ in }
        }

        try await tasksFinished.wait("the runner finishes all 10,000 tasks", times: 10_000)
        XCTAssertLessThanOrEqual(runner.listJobs().count, 100)
        XCTAssertEqual(runner.activeTaskCount, 0)
        XCTAssertTrue(runner.listJobs().allSatisfy { $0.state.isTerminal })
    }

    func testTypedReasonSurvivesArbitraryWording() async throws {
        let runner = JobRunner()
        let wording = "helper exploded (code 7) at /tmp/custom-helper XYZ"
        let queued = runner.enqueue(title: "Typed", sourceToolID: .wavConverter) { _ in
            throw TypedHelperUnavailableError(wording: wording)
        }

        let failed = try await waitForJob(queued.id, in: runner, state: .failed)
        XCTAssertEqual(failed.message, wording)
        XCTAssertEqual(failed.failureReason, .helperUnavailable)
    }

    func testUntypedIdenticalWordingHasNilReason() async throws {
        let runner = JobRunner()
        let wording = "helper exploded (code 7) at /tmp/custom-helper XYZ"
        let queued = runner.enqueue(title: "Untyped", sourceToolID: .wavConverter) { _ in
            throw UntypedSameWordingError(wording: wording)
        }

        let failed = try await waitForJob(queued.id, in: runner, state: .failed)
        XCTAssertEqual(failed.message, wording)
        XCTAssertNil(failed.failureReason)
    }

    func testLegacyPayloadWithoutReasonDecodesAsNil() throws {
        let job = Job(sourceToolID: .wavConverter, title: "Legacy", state: .failed, message: "old failure")
        let encoded = try JSONEncoder().encode(job)
        var payload = try JSONSerialization.jsonObject(with: encoded) as? [String: Any] ?? [:]
        payload.removeValue(forKey: "failureReason")
        let legacyData = try JSONSerialization.data(withJSONObject: payload)
        let decoded = try JSONDecoder().decode(Job.self, from: legacyData)
        XCTAssertNil(decoded.failureReason)
        XCTAssertEqual(decoded.message, "old failure")
        XCTAssertEqual(decoded.state, .failed)
    }

    func testTypedPayloadRoundtrips() throws {
        let job = Job(
            sourceToolID: .wavConverter,
            title: "Typed",
            state: .failed,
            message: "helper exploded (code 7)",
            failureReason: .helperUnavailable
        )
        let data = try JSONEncoder().encode(job)
        let decoded = try JSONDecoder().decode(Job.self, from: data)
        XCTAssertEqual(decoded, job)
        XCTAssertEqual(decoded.failureReason, .helperUnavailable)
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

private enum SampleJobError: LocalizedError {
    case expected

    var errorDescription: String? {
        switch self {
        case .expected:
            "Expected failure"
        }
    }
}

private struct LongFailureError: LocalizedError {
    var errorDescription: String? {
        String(repeating: "failure", count: 100)
    }
}

private struct TypedHelperUnavailableError: LocalizedError, JobFailureReasonProviding {
    let wording: String
    var errorDescription: String? { wording }
    var jobFailureReason: JobFailureReason? { .helperUnavailable }
}

private struct UntypedSameWordingError: LocalizedError {
    let wording: String
    var errorDescription: String? { wording }
}
