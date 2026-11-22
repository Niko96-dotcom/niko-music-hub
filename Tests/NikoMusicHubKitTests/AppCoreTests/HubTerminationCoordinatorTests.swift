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
    func testNoRegisteredWorkTerminatesNow() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        // A background archive scan is shown in the jobs strip but is safe to cut off.
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.archiveScan,
            status: ShellJobStatus(
                id: ShellJobExtraSourceID.archiveScan.rawValue,
                title: ShellJobStatusCopy.scanningArchive,
                blocksQuit: false
            )
        )
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)

        XCTAssertEqual(coordinator.decision(), .terminateNow)
    }

    func testRunningDownloadAsksAndNamesTheWork() throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await runUntilCancelled()
        }
        defer { runner.cancelJob(id: job.id) }
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)

        guard case .ask(let prompt) = coordinator.decision() else {
            return XCTFail("A running download must ask before quitting")
        }
        XCTAssertEqual(prompt.work.map(\.id), [job.id.uuidString])
        XCTAssertTrue(prompt.message.contains("Downloading “Track Mix”"), prompt.message)
        XCTAssertEqual(prompt.keepOpenButton, "Keep Music Hub Open")
        XCTAssertEqual(prompt.quitButton, "Stop and Quit")
    }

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

    func testConfirmCancelsEveryJobAndRepliesAfterRegistryDrains() async throws {
        let taskFinished = TestEvent()
        let runner = JobRunner(taskFinished: { _ in taskFinished.signal() })
        let center = ShellJobStatusCenter(jobRunner: runner)
        let download = UnwindingDownload()
        defer { download.release.signal() } // A failed wait must not leave the cleanup parked.
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await download.run()
        }
        // Quit only once the download runs: a job cancelled before its task starts
        // never enters its cleanup, so the reply then rightly comes at once.
        try await download.started.wait("the download starts")
        let converterStopped = TestEvent()
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.converter,
            status: ShellJobStatus(id: ShellJobExtraSourceID.converter.rawValue, title: "Loop.m4a", activityVerb: "Converting"),
            cancel: { [weak center] in
                converterStopped.signal()
                center?.setExtraJob(sourceID: ShellJobExtraSourceID.converter, status: nil)
            }
        )
        let vaultQuitCancelled = TestEvent()
        let vaultSheetRequested = TestEvent()
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.vaultTransfer,
            status: ShellJobStatus(id: ShellJobExtraSourceID.vaultTransfer.rawValue, title: "Summer Song"),
            cancel: { vaultSheetRequested.signal() },
            quitCancel: { [weak center] in
                Task { @MainActor in
                    center?.setExtraJob(sourceID: ShellJobExtraSourceID.vaultTransfer, status: nil)
                    vaultQuitCancelled.signal()
                }
            }
        )
        let clock = ManualPollClock()
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(30),
            pollInterval: .milliseconds(10),
            sleep: clock.sleep
        )
        guard case .ask = coordinator.decision() else { return XCTFail("Running work must ask") }

        let replied = TestEvent()
        coordinator.cancelRunningWork {
            XCTAssertTrue(download.unwound.hasHappened, "reply must wait until the cancelled download has unwound")
            XCTAssertFalse(center.hasUnfinishedQuitBlockingWork)
            replied.signal()
        }

        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        XCTAssertTrue(converterStopped.hasHappened)
        XCTAssertFalse(vaultSheetRequested.hasHappened, "quit must not open the Vault stop sheet")
        try await clock.polled.wait("the coordinator's poll while the cancelled download unwinds")
        XCTAssertFalse(replied.hasHappened, "no reply while the cancelled download unwinds")
        // A poll that returns while the work still unwinds must lead to another check and poll,
        // not to the reply.
        clock.letPollReturn()
        try await clock.polled.wait("the coordinator's next poll while the download still unwinds", times: 2)
        XCTAssertFalse(replied.hasHappened, "no reply after a poll while the download still unwinds")

        download.release.signal()
        try await taskFinished.wait("the runner finishes the unwound download's task")
        try await vaultQuitCancelled.wait("the Vault's quit cancel unregistering the transfer")
        clock.letPollReturn()
        try await replied.wait("the reply once the work has unwound")
        XCTAssertTrue(vaultQuitCancelled.hasHappened)
    }

    /// Review finding: a download cancelled from the jobs strip leaves the list at
    /// once, but its partial-file cleanup is still running. Quit waits for it.
    func testCancelledDownloadStillUnwindingWaitsWithoutAsking() async throws {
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

        let replied = TestEvent()
        coordinator.cancelRunningWork {
            XCTAssertTrue(download.unwound.hasHappened, "reply must wait for the cancelled download's cleanup")
            replied.signal()
        }
        try await clock.polled.wait("the coordinator's poll while the download's cleanup runs")
        XCTAssertFalse(replied.hasHappened, "no reply while the download's cleanup runs")
        // A poll that returns while the cleanup still runs must lead to another check and poll,
        // not to the reply.
        clock.letPollReturn()
        try await clock.polled.wait("the coordinator's next poll while the cleanup still runs", times: 2)
        XCTAssertFalse(replied.hasHappened, "no reply after a poll while the cleanup still runs")

        download.release.signal()
        try await taskFinished.wait("the runner finishes the cleaned-up download's task")
        clock.letPollReturn()
        try await replied.wait("the reply once the cleanup has finished")
        XCTAssertEqual(coordinator.decision(), .terminateNow)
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

    func testSecondConfirmDoesNotReplyTwice() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.converter,
            status: ShellJobStatus(id: ShellJobExtraSourceID.converter.rawValue, title: "Loop.m4a"),
            cancel: { [weak center] in
                center?.setExtraJob(sourceID: ShellJobExtraSourceID.converter, status: nil)
            }
        )
        let clock = ManualPollClock()
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center, pollInterval: .milliseconds(10), sleep: clock.sleep)
        let replies = TestEvent()
        coordinator.cancelRunningWork { replies.signal() }
        XCTAssertTrue(coordinator.isStoppingWork)
        coordinator.cancelRunningWork { replies.signal() }
        try await replies.wait("the reply to the first confirm")
        // A reply for the second confirm would come from a main-actor task queued
        // before this barrier.
        await drainMainQueue()
        XCTAssertEqual(replies.count, 1)
    }

    func testAnswerTerminateRequestWithNoWorkTerminatesNow() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)
        var confirmCalls = 0
        let replies = TestEvent()

        let answer = coordinator.answerTerminateRequest(
            confirm: { _ in
                confirmCalls += 1
                return true
            },
            reply: { replies.signal() }
        )

        XCTAssertEqual(answer, .now)
        XCTAssertEqual(confirmCalls, 0, "nothing registered: no prompt")
        XCTAssertFalse(coordinator.isStoppingWork)
        // A reply would come from a main-actor task queued before this barrier.
        await drainMainQueue()
        XCTAssertEqual(replies.count, 0, "nothing cancelled: no reply")
    }

    func testAnswerTerminateRequestDeclinedKeepsWork() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await runUntilCancelled()
        }
        defer { runner.cancelJob(id: job.id) }
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)
        var confirmCalls = 0
        var seenPrompt: HubQuitPrompt?
        let replies = TestEvent()

        let answer = coordinator.answerTerminateRequest(
            confirm: { prompt in
                confirmCalls += 1
                seenPrompt = prompt
                return false
            },
            reply: { replies.signal() }
        )

        XCTAssertEqual(answer, .cancel)
        XCTAssertEqual(confirmCalls, 1)
        let prompt = try XCTUnwrap(seenPrompt)
        XCTAssertTrue(prompt.work.map(\.id).contains(job.id.uuidString))
        XCTAssertTrue(prompt.message.contains("Downloading “Track Mix”"), prompt.message)
        XCTAssertNotEqual(runner.job(id: job.id)?.state, .canceled, "declined quit must not cancel")
        XCTAssertFalse(coordinator.isStoppingWork)
        // A reply would come from a main-actor task queued before this barrier.
        await drainMainQueue()
        XCTAssertEqual(replies.count, 0, "declined quit schedules no reply")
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

    func testSecondAnswerWhileWaitingDoesNotAskAgain() async throws {
        let taskFinished = TestEvent()
        let runner = JobRunner(taskFinished: { _ in taskFinished.signal() })
        let center = ShellJobStatusCenter(jobRunner: runner)
        let download = UnwindingDownload()
        defer { download.release.signal() } // A failed wait must not leave the cleanup parked.
        let job = runner.enqueue(title: "Track Mix", sourceToolID: .downloader, activityVerb: "Downloading", cancelTarget: .download) { _ in
            try await download.run()
        }
        defer { runner.cancelJob(id: job.id) }
        try await download.started.wait("the download starts")
        let clock = ManualPollClock()
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(30),
            pollInterval: .milliseconds(10),
            sleep: clock.sleep
        )
        let confirmCalls = TestEvent()
        let replies = TestEvent()

        let first = coordinator.answerTerminateRequest(
            confirm: { _ in
                confirmCalls.signal()
                return true
            },
            reply: { replies.signal() }
        )
        XCTAssertEqual(first, .later)
        XCTAssertEqual(confirmCalls.count, 1)
        XCTAssertTrue(coordinator.isStoppingWork)

        let second = coordinator.answerTerminateRequest(
            confirm: { _ in
                confirmCalls.signal()
                return true
            },
            reply: { replies.signal() }
        )
        XCTAssertEqual(second, .later)
        XCTAssertEqual(confirmCalls.count, 1, "a second quit while waiting must not ask again")

        download.release.signal()
        try await taskFinished.wait("the runner finishes the unwound download's task")
        // The coordinator may have polled before the task finished; let that poll return.
        clock.letPollReturn()
        try await replies.wait("the reply to the confirmed quit")
        // A second reply would come from a main-actor task queued before this barrier.
        await drainMainQueue()
        XCTAssertEqual(replies.count, 1, "reply must run exactly once per confirmed quit")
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
