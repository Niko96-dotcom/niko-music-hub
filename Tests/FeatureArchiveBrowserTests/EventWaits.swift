import Combine
@testable import FeatureArchiveBrowser
import Foundation
import os
import XCTest

// This target's one place for waits (AGENTS.md row "Async tests"): a test waits for the
// event it needs, never for time. SwiftPM test targets share no code, so every XCTest
// target has a copy of this file, as with `VaultOffOutputFixture.swift`; keep the copies
// alike and put a target's own waits under "This target" at the end.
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
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    let objects = [object] + others
    let changes = Publishers.MergeMany(objects.map { announcedChanges(of: $0) }).eraseToAnyPublisher()
    try await waitUntil(what, onEachOf: changes, timeout: timeout, file: file, line: line, condition)
}

/// Returns once `condition` holds, read now and again after each value `publisher` sends
/// (one main-queue turn later, as above).
@MainActor
func waitUntil<Changes: Publisher>(
    _ what: String,
    onEachOf publisher: Changes,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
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
    try await waitForExpectation(met, what: what, timeout: timeout, file: file, line: line)
}

/// Returns once `condition` holds, read now and again after each element of `updates`
/// (for example `JobRunner.allUpdates()`). Make the sequence before the event can happen:
/// an `AsyncStream` subscribes when it is made, not when it is read.
@MainActor
func waitUntil<Update>(
    _ what: String,
    onEachOf updates: AsyncStream<Update>,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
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
    try await waitForExpectation(met, what: what, timeout: timeout, file: file, line: line)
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
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let expectation = XCTestExpectation(description: what)
        let alreadyHappened = state.withLock { state -> Bool in
            guard state.count < times else { return true }
            state.waiters.append(Waiter(times: times, expectation: expectation, continuation: nil))
            return false
        }
        if alreadyHappened { return }
        try await waitForExpectation(expectation, what: what, timeout: timeout, file: file, line: line)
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

/// Awaits `task` to its end, or records a failure after the bound: a task under test that
/// parks forever fails with a name instead of hanging the run.
@discardableResult
func waitFor<Value: Sendable>(
    _ what: String,
    _ task: Task<Value, Never>,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> Value {
    let finished = TestEvent()
    let watcher = Task {
        let value = await task.value
        finished.signal()
        return value
    }
    try await finished.wait(what, timeout: timeout, file: file, line: line)
    return await watcher.value
}

/// Awaits a throwing `task` to its end and returns its value or rethrows its error, or records
/// a failure after the bound.
@discardableResult
func waitFor<Value: Sendable>(
    _ what: String,
    _ task: Task<Value, any Error>,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> Value {
    try await waitFor(what, Task { await task.result }, timeout: timeout, file: file, line: line).get()
}

// MARK: - The bound

private func waitForExpectation(
    _ expectation: XCTestExpectation,
    what: String,
    timeout: TimeInterval,
    file: StaticString,
    line: UInt
) async throws {
    let result = await XCTWaiter().fulfillment(of: [expectation], timeout: timeout)
    guard result == .completed else {
        XCTFail("timed out waiting for \(what)", file: file, line: line)
        throw EventWaitTimedOut(what: what)
    }
}

// MARK: - This target

extension ArchiveBrowserViewModel {
    /// Awaits the Project Vault queue until it holds no operation: every operation queued so far,
    /// and each one queued after it, has finished. All Vault work an action starts runs there, so
    /// this is also the barrier after actions that must start nothing.
    func waitForVaultQueueToDrain(file: StaticString = #filePath, line: UInt = #line) async throws {
        while let queue = vaultOperations.queueTask {
            try await waitFor("the Project Vault queue", queue, file: file, line: line)
            if vaultOperations.queueTask == queue { return }
        }
    }

    /// The barrier after Vault actions that must start nothing. An authorization capture and a
    /// restore-options load start at once and run outside the queue, so neither may be in
    /// flight; the queue then runs whatever it holds, so a queued operation reaches the runtime
    /// before the caller counts the runtime's calls.
    func waitForRefusedVaultActionsToSettle(file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertNil(vaultDialogs.captureSongID, "a refused action started an authorization capture", file: file, line: line)
        XCTAssertFalse(vaultDialogs.restoreOptionsLoading, "a refused action started a restore-options load", file: file, line: line)
        try await waitForVaultQueueToDrain(file: file, line: line)
    }

    /// Awaits the scan orchestrator's drains of queued watcher work, and each drain one of them
    /// queued, until the last one has finished (or found nothing to do).
    func waitForQueuedScanDrains(file: StaticString = #filePath, line: UInt = #line) async throws {
        while let drain = scanOrchestrator.queuedDrain {
            try await waitFor("the queued scan drain", drain, file: file, line: line)
            if scanOrchestrator.queuedDrain == drain { return }
        }
    }
}

/// Returns once `condition` holds, read now and again after each signal of `event`, for a
/// fake that records its calls and signals each one: the test waits for the call it needs.
@MainActor
func waitUntil(
    _ what: String,
    onEachOf event: TestEvent,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @MainActor () -> Bool
) async throws {
    var signals = event.count
    while !condition() {
        signals += 1
        try await event.wait(what, times: signals, timeout: timeout, file: file, line: line)
    }
}

/// A step of a fake that the test holds: each arrival signals `entered` and parks until
/// the test calls `open()`; once open, later arrivals pass at once.
final class TestGate: Sendable {
    let entered = TestEvent()
    private let opened = TestEvent()

    init() {}

    func enterAndWait() async {
        entered.signal()
        await opened.parkUntilSignaled()
    }

    func open() {
        opened.signal()
    }

    /// Waits until `times` arrivals have entered. On a timeout it opens the gate, so a
    /// failed test does not leave a fake parked forever.
    func waitForEntry(
        _ what: String,
        times: Int = 1,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        do {
            try await entered.wait(what, times: times, file: file, line: line)
        } catch {
            open()
            throw error
        }
    }
}

/// Returns after `turns` passes of the main queue: each pass runs after the work the main
/// queue already holds, and so after the next hop of a reaction that went there before it.
/// A settings save reaches the archive in two hops (store to `appSettings`, then
/// `appSettings` to the archive, each `receive(on: DispatchQueue.main)`), so two turns
/// after a save the archive has followed it.
@MainActor
func passMainQueueTurns(_ turns: Int) async {
    for _ in 0..<turns {
        await withCheckedContinuation { (passed: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { passed.resume() }
        }
    }
}
