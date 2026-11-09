import Combine
import XCTest

/// The waits in `EventWaits.swift` end on the event and fail without it. Every XCTest target has
/// the same copy of that file (`AsyncTestWaitSourceTests.testEveryTargetThatWaitsHasTheSameEventWaits`),
/// so these tests cover all of them.
@MainActor
final class EventWaitsTests: XCTestCase {
    private final class Model: ObservableObject {
        @Published var value = 0
    }

    /// The bound records its failure off the main actor, so the matcher must not be main-actor
    /// isolated: Swift 6 traps when XCTest calls an isolated closure from another thread.
    private func expectTimeoutFailure(naming what: String) {
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { @Sendable issue in
            issue.compactDescription.contains("timed out waiting for \(what)")
        }
        XCTExpectFailure("nothing ends the wait, so it must fail", options: options)
    }

    func testWaitUntilReturnsAtOnceWhenTheConditionAlreadyHolds() async throws {
        let model = Model()
        model.value = 1
        try await waitUntil("a value that is already set", on: model) { model.value == 1 }
    }

    func testWaitUntilReadsTheConditionAfterTheAnnouncedChangeIsStored() async throws {
        let model = Model()
        Task { @MainActor in
            model.value = 1
            model.value = 2
        }
        try await waitUntil("the second change", on: model) { model.value == 2 }
        XCTAssertEqual(model.value, 2)
    }

    func testWaitUntilFollowsEveryObjectItIsGiven() async throws {
        let first = Model()
        let second = Model()
        Task { @MainActor in second.value = 1 }
        try await waitUntil("a change of the second model", on: first, second) { second.value == 1 }
    }

    func testWaitUntilReadsTheConditionAtEachElementOfAnAsyncSequence() async throws {
        let model = Model()
        let (updates, announce) = AsyncStream.makeStream(of: Void.self)
        Task { @MainActor in
            model.value = 1
            announce.yield()
            model.value = 2
            announce.yield()
        }
        try await waitUntil("the second update", onEachOf: updates) { model.value == 2 }
    }

    func testWaitUntilFailsAndThrowsWithoutTheEvent() async {
        let model = Model()
        expectTimeoutFailure(naming: "a change that never comes")
        do {
            try await waitUntil("a change that never comes", on: model, timeout: 0.2) { model.value == 1 }
            XCTFail("the wait must throw after its bound")
        } catch {
            XCTAssertTrue(error is EventWaitTimedOut, "\(error)")
        }
    }

    func testTestEventCountsSignalsBeforeAndAfterTheWait() async throws {
        let event = TestEvent()
        event.signal()
        try await event.wait("the first signal")
        Task.detached {
            event.signal()
            event.signal()
        }
        try await event.wait("the third signal", times: 3)
        XCTAssertEqual(event.count, 3)
    }

    func testTestEventFailsAndThrowsWithoutTheSignal() async {
        let event = TestEvent()
        expectTimeoutFailure(naming: "a signal that never comes")
        do {
            try await event.wait("a signal that never comes", timeout: 0.2)
            XCTFail("the wait must throw after its bound")
        } catch {
            XCTAssertTrue(error is EventWaitTimedOut, "\(error)")
        }
    }

    func testParkedFakeResumesOnTheSignal() async throws {
        let gate = TestEvent()
        let passed = TestEvent()
        let fake = Task.detached {
            await gate.parkUntilSignaled()
            passed.signal()
        }
        XCTAssertFalse(passed.hasHappened)
        gate.signal()
        try await passed.wait("the fake past its gate")
        await fake.value
    }

    func testRunUntilCancelledThrowsOnCancelEvenWhenCancelledFirst() async {
        let running = Task.detached { try await runUntilCancelled() }
        running.cancel()
        let late = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            try await runUntilCancelled()
        }
        for task in [running, late] {
            do {
                try await task.value
                XCTFail("runUntilCancelled must throw once its task is cancelled")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
    }
}
