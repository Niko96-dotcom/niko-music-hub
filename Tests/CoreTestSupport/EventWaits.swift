import Combine
import Foundation
import os
import XCTest

// The one place for waits (AGENTS.md row "Async tests"): a test waits for the event it
// needs, never for time. Every test target imports this file from `CoreTestSupport`; waits
// that need a hub type (a job of `JobRunner`) are in `HubTestSupport/JobWaits.swift`.

/// The bound on every wait in this file. It is a failure deadline, not a pace: the event
/// ends the wait at once, so the bound only decides how long a broken test takes to fail.
package let eventWaitTimeout: TimeInterval = 10

/// Thrown after a wait timed out and recorded its failure, so the test stops there.
package struct EventWaitTimedOut: Error, CustomStringConvertible {
    package let what: String
    package var description: String { "timed out waiting for \(what)" }
}

// MARK: - A model's change

/// Returns once `condition` holds. The condition is read now and again after every change
/// that `object` or one of `others` announces. `objectWillChange` fires before the new
/// value is stored, so each check runs one main-queue turn after the announcement.
@MainActor
package func waitUntil(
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
package func waitUntil<Changes: Publisher>(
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
package func waitUntil<Update>(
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
package final class TestEvent: Sendable {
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

    package init() {}

    /// How often the event has happened so far.
    package var count: Int { state.withLock { $0.count } }
    package var hasHappened: Bool { count > 0 }

    package func signal() {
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
    package func wait(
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
    package func parkUntilSignaled(times: Int = 1) async {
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
package func runUntilCancelled() async throws {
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
package func waitFor<Value: Sendable>(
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
package func waitFor<Value: Sendable>(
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

// MARK: - More waits (each used by some targets)

/// Returns once `condition` holds, read now and again after each signal of `event`, for a
/// fake that records its calls and signals each one: the test waits for the call it needs.
@MainActor
package func waitUntil(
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

/// Returns once `condition` holds, read now and again each time the kernel reports that
/// the entries of `directory` changed (a file created, removed or renamed in it). The
/// directory must exist before the call.
@MainActor
package func waitUntil(
    _ what: String,
    onEntryChangesIn directory: URL,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    let descriptor = open(directory.path, O_EVTONLY)
    guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let (changes, announce) = AsyncStream<Void>.makeStream()
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
    source.setEventHandler { announce.yield() }
    source.setCancelHandler { close(descriptor) }
    source.resume()
    defer { source.cancel() }
    try await waitUntil(what, onEachOf: changes, timeout: timeout, file: file, line: line, condition)
}

/// Returns once a file exists at `url`, for a real process that marks a step by creating a
/// file. The kernel announces each change of the file's folder (an entry made in it), and
/// the check reruns then; a file that is already there ends the wait at once.
package func waitUntilFileExists(
    _ what: String,
    at url: URL,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let folder = open(url.deletingLastPathComponent().path, O_EVTONLY)
    guard folder >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let appeared = TestEvent()
    let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: .write, queue: .global())
    source.setEventHandler {
        if FileManager.default.fileExists(atPath: url.path) { appeared.signal() }
    }
    source.setCancelHandler { close(folder) }
    source.resume()
    defer { source.cancel() }
    if FileManager.default.fileExists(atPath: url.path) { return }
    try await appeared.wait(what, timeout: timeout, file: file, line: line)
}

/// A step of a fake that the test holds: each arrival signals `entered` and parks until
/// the test calls `open()`; once open, later arrivals pass at once.
package final class TestGate: Sendable {
    package let entered = TestEvent()
    private let opened = TestEvent()

    package init() {}

    package func enterAndWait() async {
        entered.signal()
        await opened.parkUntilSignaled()
    }

    package func open() {
        opened.signal()
    }

    /// Waits until `times` arrivals have entered. On a timeout it opens the gate, so a
    /// failed test does not leave a fake parked forever.
    package func waitForEntry(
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
package func passMainQueueTurns(_ turns: Int) async {
    for _ in 0..<turns {
        await withCheckedContinuation { (passed: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { passed.resume() }
        }
    }
}

/// Returns after every block and main-actor job queued on the main queue before this
/// call has run: the main queue is serial and runs them in order. A barrier for "this
/// queued work would have happened by now".
@MainActor
package func drainMainQueue() async {
    await withCheckedContinuation { continuation in
        DispatchQueue.main.async { continuation.resume() }
    }
}

/// Blocks the calling thread, without running its run loop or queue, until `event` has
/// happened `times` times in all, or records a failure after the timeout. For a test that
/// must hold the main thread while work off main happens.
package func blockUntil(
    _ event: TestEvent,
    times: Int = 1,
    _ what: String,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let happened = DispatchSemaphore(value: 0)
    Task.detached {
        await event.parkUntilSignaled(times: times)
        happened.signal()
    }
    if happened.wait(timeout: .now() + timeout) == .timedOut {
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }
}
