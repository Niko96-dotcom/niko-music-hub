import NikoMusicHubKit
import CoreTestSupport
import Foundation
import os
import XCTest

// Waits that need a hub type; the general waits are in `CoreTestSupport/EventWaits.swift`.

/// A clock for code that counts time in polls of an injected `sleep`, such as
/// `HubTerminationCoordinator(sleep:)`: each poll parks until the test lets it return,
/// so "it polled and did not act yet" needs no real time.
package final class ManualPollClock: Sendable {
    /// Signalled each time the code under test starts a poll and parks.
    package let polled = TestEvent()
    private let returns = TestEvent()
    private let polls = OSAllocatedUnfairLock(initialState: 0)

    package init() {}

    /// The `sleep` to inject. Poll `n` returns once `letPollReturn()` has been called `n` times.
    package var sleep: @Sendable (Duration) async -> Void {
        { [polled, returns, polls] _ in
            let poll = polls.withLock { count -> Int in
                count += 1
                return count
            }
            polled.signal()
            await returns.parkUntilSignaled(times: poll)
        }
    }

    /// Lets the next poll return (at once if it has not started yet); the code under
    /// test then checks again.
    package func letPollReturn() {
        returns.signal()
    }
}

/// Returns job `id` once it is in `state`, read after each snapshot the runner
/// publishes; the update stream is made before the first read, so no change is missed.
@MainActor
package func waitForJob(
    _ id: Job.ID,
    in runner: JobRunner,
    state: JobState,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws -> Job {
    let updates = runner.allUpdates()
    try await waitUntil("job state \(state)", onEachOf: updates, file: file, line: line) {
        runner.job(id: id)?.state == state
    }
    return try XCTUnwrap(runner.job(id: id), file: file, line: line)
}

/// Returns once `job` has ended (completed, failed or canceled), read at each update of
/// `runner`.
@MainActor
package func waitUntilEnded(
    _ job: Job,
    on runner: JobRunner,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    let ended: Set<JobState> = [.completed, .failed, .canceled]
    try await waitUntil(
        "the end of the job “\(job.title)”",
        onEachOf: runner.allUpdates(),
        timeout: timeout,
        file: file,
        line: line
    ) {
        runner.job(id: job.id).map { ended.contains($0.state) } == true
    }
}
