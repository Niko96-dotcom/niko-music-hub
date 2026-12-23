@testable import NikoMusicHubKit
import CoreTestSupport
import HubTestSupport
import XCTest

/// ENG-04 / ADR-019: quit reads the job center, asks when work is running, cancels
/// every job on confirm and replies once the work has unwound or at a deadline.
///
/// The coordinator counts its wait in polls of an injected sleep; these tests drive it
/// with a `ManualPollClock`, so "the reply waits for the unwind" is shown by a poll the
/// coordinator parked while the work was unfinished, with no reply yet.
@MainActor
final class HubTerminationCoordinatorTests: XCTestCase {
    func testVaultTransferNamesItsRecoveryCopy() throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.vaultTransfer,
            status: ShellJobStatus(
                id: ShellJobExtraSourceID.vaultTransfer.rawValue,
                title: "Summer Song",
                activityVerb: "Transferring"
            )
        )
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)

        guard case .ask(let prompt) = coordinator.decision() else {
            return XCTFail("A Vault transfer must ask before quitting")
        }
        XCTAssertTrue(prompt.message.contains("Transferring “Summer Song”"), prompt.message)
        XCTAssertTrue(prompt.message.contains("recovery"), prompt.message)
    }

    func testConfirmRepliesAtDeadlineWhenACancelNeverFinishes() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let cancelled = TestEvent()
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.vaultTransfer,
            status: ShellJobStatus(id: ShellJobExtraSourceID.vaultTransfer.rawValue, title: "Hung Transfer"),
            cancel: { cancelled.signal() } // never unregisters (a hung stop, ENG-14)
        )
        let ticks = TestEvent()
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(5),
            pollInterval: .milliseconds(50),
            // Each poll returns at once: the 5 s deadline passes in 100 polls and no real time.
            sleep: { _ in ticks.signal() }
        )

        let replied = TestEvent()
        coordinator.cancelRunningWork { replied.signal() }
        try await replied.wait("the reply at the deadline")

        XCTAssertTrue(cancelled.hasHappened)
        XCTAssertTrue(center.hasUnfinishedQuitBlockingWork, "the hung work is still registered")
        XCTAssertEqual(ticks.count, 100, "the deadline is 5 s in 50 ms polls")
    }

    func testAnswerTerminateRequestConfirmedCancelsAndRepliesOnce() async throws {
        let taskFinished = TestEvent()
        let runner = JobRunner(taskFinished: { _ in taskFinished.signal() })
        let center = ShellJobStatusCenter(jobRunner: runner)
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await runUntilCancelled()
        }
        let clock = ManualPollClock()
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(30),
            pollInterval: .milliseconds(10),
            sleep: clock.sleep
        )
        let confirmCalls = TestEvent()
        let replies = TestEvent()

        let answer = coordinator.answerTerminateRequest(
            confirm: { _ in
                confirmCalls.signal()
                return true
            },
            reply: { replies.signal() }
        )

        XCTAssertEqual(answer, .later)
        XCTAssertEqual(confirmCalls.count, 1)
        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        try await taskFinished.wait("the runner finishes the cancelled download's task")
        // The coordinator may have polled before the task finished; let that poll return.
        clock.letPollReturn()
        try await replies.wait("the reply once the download has stopped")
        // A second reply would come from a main-actor task queued before this barrier.
        await drainMainQueue()
        XCTAssertEqual(replies.count, 1)
    }

    func testAnswerTerminateRequestWithUnwindingWorkWaitsWithoutAsking() async throws {
        let taskFinished = TestEvent()
        let runner = JobRunner(taskFinished: { _ in taskFinished.signal() })
        let center = ShellJobStatusCenter(jobRunner: runner)
        let download = UnwindingDownload()
        defer { download.release.signal() } // A failed wait must not leave the cleanup parked.
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await download.run()
        }
        try await download.started.wait("the download starts")
        center.cancel(id: job.id.uuidString)
        let clock = ManualPollClock()
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(30),
            pollInterval: .milliseconds(10),
            sleep: clock.sleep
        )

        XCTAssertTrue(center.quitBlockingWork.isEmpty)
        XCTAssertEqual(coordinator.decision(), .waitForCancelledWork)

        let confirmCalls = TestEvent()
        let replied = TestEvent()
        let answer = coordinator.answerTerminateRequest(
            confirm: { _ in
                confirmCalls.signal()
                return true
            },
            reply: { replied.signal() }
        )
        XCTAssertEqual(answer, .later)
        XCTAssertEqual(confirmCalls.count, 0, "unwinding work waits without asking")

        try await clock.polled.wait("the coordinator's poll while the cancelled download unwinds")
        XCTAssertFalse(replied.hasHappened, "no reply while the cancelled download unwinds")
        download.release.signal()
        try await taskFinished.wait("the runner finishes the unwound download's task")
        clock.letPollReturn()
        try await replied.wait("the reply once the download has unwound")
        XCTAssertEqual(coordinator.decision(), .terminateNow)
    }
}

/// A download job that runs until cancelled, then holds its cleanup until the test
/// signals `release`: a timed sleep would return at once in a cancelled task.
private final class UnwindingDownload: Sendable {
    let started = TestEvent()
    let release = TestEvent()
    let unwound = TestEvent()

    func run() async throws {
        started.signal()
        do {
            try await runUntilCancelled()
        } catch {
            // The cancel path still has cleanup to do after the job reads as cancelled.
            await release.parkUntilSignaled()
            unwound.signal()
            throw error
        }
    }
}
