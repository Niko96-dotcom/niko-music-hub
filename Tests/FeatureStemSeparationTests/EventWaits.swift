import AppCore
import Combine
import Foundation
import os
import Testing
// Only the bound: XCTWaiter waits on an expectation outside an XCTestCase too.
import XCTest

// This target's one place for waits (AGENTS.md row "Async tests"): a test waits for the
// event it needs, never for time. This target uses Swift Testing, so this is the Swift
// Testing form of the XCTest targets' `EventWaits.swift`: the same names and meaning, with
// `sourceLocation` instead of `file`/`line` and `Issue.record` instead of `XCTFail`.
// `EventWaitsTests` proves the bound here. Put this target's own waits under "This target".
// `AsyncTestWaitSourceTests` (RepoRuleTests) fails on a sleep under Tests/ outside its list.

/// The bound on every wait in this file. It is a failure deadline, not a pace: the event
/// ends the wait at once, so the bound only decides how long a broken test takes to fail.
let eventWaitTimeout: TimeInterval = 10

/// Thrown after a wait timed out and recorded its failure, so the test stops there.
struct EventWaitTimedOut: Error, CustomStringConvertible {
    let what: String
    var description: String { "timed out waiting for \(what)" }
}

// MARK: - A model's change

/// Returns once `condition` holds. The condition is read now and again after every change
/// that `object` or one of `others` announces. `objectWillChange` fires before the new
/// value is stored, so each check runs one main-queue turn after the announcement.
@MainActor
func waitUntil(
    _ what: String,
    on object: any ObservableObject,
    _ others: any ObservableObject...,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    let objects = [object] + others
    let changes = Publishers.MergeMany(objects.map { announcedChanges(of: $0) }).eraseToAnyPublisher()
    try await waitUntil(what, onEachOf: changes, timeout: timeout, sourceLocation: sourceLocation, condition)
}

/// Returns once `condition` holds, read now and again after each value `publisher` sends
/// (one main-queue turn later, as above).
@MainActor
func waitUntil<Changes: Publisher>(
    _ what: String,
    onEachOf publisher: Changes,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async throws where Changes.Failure == Never {
    let met = XCTestExpectation(description: what)
    met.assertForOverFulfill = false
    let subscription = publisher
        .receive(on: DispatchQueue.main)
        .sink { _ in
            MainActor.assumeIsolated {
                if condition() { met.fulfill() }
            }
        }
    defer { subscription.cancel() }
    if condition() { return }
    try await waitForExpectation(met, what: what, timeout: timeout, sourceLocation: sourceLocation)
}

/// Returns once `condition` holds, read now and again after each element of `updates`
/// (for example `JobRunner.allUpdates()`). Make the sequence before the event can happen:
/// an `AsyncStream` subscribes when it is made, not when it is read.
@MainActor
func waitUntil<Update>(
    _ what: String,
    onEachOf updates: AsyncStream<Update>,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    if condition() { return }
    let met = XCTestExpectation(description: what)
    let reader = Task { @MainActor in
        for await _ in updates where condition() {
            met.fulfill()
            return
        }
    }
    defer { reader.cancel() }
    try await waitForExpectation(met, what: what, timeout: timeout, sourceLocation: sourceLocation)
}

private func announcedChanges<Object: ObservableObject>(of object: Object) -> AnyPublisher<Void, Never> {
    object.objectWillChange.map { _ in () }.eraseToAnyPublisher()
}

// MARK: - An event in a fake, a hook or a job

/// Something the code under test does that a test waits for: the fake, hook or job calls
/// `signal()`; the test awaits `wait(_:times:)`. It counts, so a test can wait for the
/// third call. A fake can also park on it (`parkUntilSignaled()`) as a gate the test opens.
final class TestEvent: Sendable {
    private struct Waiter: Sendable {
        let times: Int
        let expectation: XCTestExpectation?
        let continuation: CheckedContinuation<Void, Never>?
    }

    private struct State: Sendable {
        var count = 0
        var waiters: [Waiter] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// How often the event has happened so far.
    var count: Int { state.withLock { $0.count } }
    var hasHappened: Bool { count > 0 }

    func signal() {
        let due = state.withLock { state -> [Waiter] in
            state.count += 1
            let count = state.count
            let due = state.waiters.filter { $0.times <= count }
            state.waiters.removeAll { $0.times <= count }
            return due
        }
        for waiter in due {
            waiter.expectation?.fulfill()
            waiter.continuation?.resume()
        }
    }

    /// The test's side: returns once the event has happened `times` times in all, or
    /// records a failure after the timeout.
    func wait(
        _ what: String,
        times: Int = 1,
        timeout: TimeInterval = eventWaitTimeout,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let expectation = XCTestExpectation(description: what)
        let alreadyHappened = state.withLock { state -> Bool in
            guard state.count < times else { return true }
            state.waiters.append(Waiter(times: times, expectation: expectation, continuation: nil))
            return false
        }
        if alreadyHappened { return }
        try await waitForExpectation(expectation, what: what, timeout: timeout, sourceLocation: sourceLocation)
    }

    /// A fake's side: parks until the event has happened `times` times in all. It has no
    /// bound of its own; the test that signals it bounds the wait.
    func parkUntilSignaled(times: Int = 1) async {
        await withCheckedContinuation { continuation in
            let alreadyHappened = state.withLock { state -> Bool in
                guard state.count < times else { return true }
                state.waiters.append(Waiter(times: times, expectation: nil, continuation: continuation))
                return false
            }
            if alreadyHappened { continuation.resume() }
        }
    }
}

/// A fake's long-running work: suspends until its task is cancelled, then throws
/// `CancellationError`, as `Task.sleep` does when cancelled. Use it where a fake job or
/// helper runs until the test cancels it.
func runUntilCancelled() async throws {
    let cancelled = TestEvent()
    await withTaskCancellationHandler {
        await cancelled.parkUntilSignaled()
    } onCancel: {
        cancelled.signal()
    }
    throw CancellationError()
}

// MARK: - A task under test

/// Awaits `task` to its end, or records an issue after the bound: a task under test that
/// parks forever fails with a name instead of hanging the run.
@discardableResult
func waitFor<Value: Sendable>(
    _ what: String,
    _ task: Task<Value, Never>,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> Value {
    let finished = TestEvent()
    let watcher = Task {
        let value = await task.value
        finished.signal()
        return value
    }
    try await finished.wait(what, timeout: timeout, sourceLocation: sourceLocation)
    return await watcher.value
}

/// Awaits a throwing `task` to its end and returns its value or rethrows its error, or records
/// an issue after the bound.
@discardableResult
func waitFor<Value: Sendable>(
    _ what: String,
    _ task: Task<Value, any Error>,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> Value {
    try await waitFor(what, Task { await task.result }, timeout: timeout, sourceLocation: sourceLocation).get()
}

// MARK: - The bound

/// XCTWaiter without a test case records nothing on its own, so a timeout is recorded
/// here as a Swift Testing issue.
private func waitForExpectation(
    _ expectation: XCTestExpectation,
    what: String,
    timeout: TimeInterval,
    sourceLocation: SourceLocation
) async throws {
    let result = await XCTWaiter().fulfillment(of: [expectation], timeout: timeout)
    guard result == .completed else {
        Issue.record("timed out waiting for \(what)", sourceLocation: sourceLocation)
        throw EventWaitTimedOut(what: what)
    }
}

// MARK: - This target

/// Returns once `job` has ended (completed, failed or canceled), read at each update of
/// `runner`.
@MainActor
func waitUntilEnded(
    _ job: Job,
    on runner: JobRunner,
    timeout: TimeInterval = eventWaitTimeout,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let ended: Set<JobState> = [.completed, .failed, .canceled]
    try await waitUntil(
        "the end of the job “\(job.title)”",
        onEachOf: runner.allUpdates(),
        timeout: timeout,
        sourceLocation: sourceLocation
    ) {
        runner.job(id: job.id).map { ended.contains($0.state) } == true
    }
}
