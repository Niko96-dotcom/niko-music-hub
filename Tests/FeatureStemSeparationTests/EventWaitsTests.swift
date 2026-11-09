import Combine
import Testing

/// The waits in this target's `EventWaits.swift` end on the event and fail without it under
/// Swift Testing too, where `XCTWaiter` bounds the wait outside an XCTestCase.
@MainActor
struct EventWaitsTests {
    private final class Model: ObservableObject {
        @Published var value = 0
    }

    @Test
    func waitUntilReadsTheConditionAfterTheAnnouncedChangeIsStored() async throws {
        let model = Model()
        Task { @MainActor in
            model.value = 1
            model.value = 2
        }
        try await waitUntil("the second change", on: model) { model.value == 2 }
        #expect(model.value == 2)
    }

    @Test
    func waitUntilReadsTheConditionAtEachElementOfAnAsyncSequence() async throws {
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

    @Test
    func waitUntilRecordsAnIssueAndThrowsWithoutTheEvent() async {
        let model = Model()
        var thrown: (any Error)?
        await withKnownIssue("nothing ends the wait, so it must fail") {
            do {
                try await waitUntil("a change that never comes", on: model, timeout: 0.2) { model.value == 1 }
            } catch {
                thrown = error
            }
        } matching: { issue in
            namesTheTimeout(issue, of: "a change that never comes")
        }
        #expect(thrown is EventWaitTimedOut)
    }

    @Test
    func testEventCountsSignalsBeforeAndAfterTheWait() async throws {
        let event = TestEvent()
        event.signal()
        try await event.wait("the first signal")
        Task.detached {
            event.signal()
            event.signal()
        }
        try await event.wait("the third signal", times: 3)
        #expect(event.count == 3)
    }

    @Test
    func testEventRecordsAnIssueAndThrowsWithoutTheSignal() async {
        let event = TestEvent()
        var thrown: (any Error)?
        await withKnownIssue("nothing signals, so it must fail") {
            do {
                try await event.wait("a signal that never comes", timeout: 0.2)
            } catch {
                thrown = error
            }
        } matching: { issue in
            namesTheTimeout(issue, of: "a signal that never comes")
        }
        #expect(thrown is EventWaitTimedOut)
    }

    @Test
    func runUntilCancelledThrowsOnCancel() async {
        let running = Task.detached { try await runUntilCancelled() }
        running.cancel()
        await #expect(throws: CancellationError.self) { try await running.value }
    }
}

/// The bound records its timeout as an issue that names the event.
private func namesTheTimeout(_ issue: Issue, of what: String) -> Bool {
    issue.comments.contains { $0.rawValue == "timed out waiting for \(what)" }
}
