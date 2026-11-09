@testable import AppCore
import XCTest

/// ADR-019 for the Settings ▸ Project Vault work: exporting or opening a recovery copy and the test restore
/// register with the job center, unlisted and with no cancel. Quit asks about them, and a confirmed quit
/// cancels nothing there and waits until the work has finished (up to the deadline). Until 2026-11-09 they
/// ran unregistered and quit cut them off without asking.
@MainActor
final class SettingsVaultWorkQuitTests: XCTestCase {
    func testRecoveryCopyAndTestRestoreAskBeforeQuitAndStayOutOfTheJobsStrip() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.exportingRecoveryCopy)
        center.setExtraJob(sourceID: ShellJobExtraSourceID.restoreDrill, status: ShellJobStatusCopy.testingRestore)
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)

        XCTAssertEqual(center.jobs, [], "Settings shows this progress itself; the jobs strip lists none of it")
        XCTAssertEqual(center.quitBlockingWork.map(\.id), ["recovery-copy", "restore-drill"])
        guard case .ask(let prompt) = coordinator.decision() else {
            return XCTFail("A recovery copy and a test restore must ask before quitting")
        }
        XCTAssertTrue(prompt.message.contains("Exporting a recovery copy"), prompt.message)
        XCTAssertTrue(prompt.message.contains("Testing a restore"), prompt.message)

        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil)
        center.setExtraJob(sourceID: ShellJobExtraSourceID.restoreDrill, status: nil)
        XCTAssertEqual(coordinator.decision(), .terminateNow, "finished work no longer holds quit")
    }

    func testConfirmedQuitWaitsUntilTheRecoveryCopyHasFinished() async {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.openingRecoveryCopy)
        let (polls, poll) = AsyncStream.makeStream(of: Void.self)
        let coordinator = HubTerminationCoordinator(
            jobStatusCenter: center,
            deadline: .seconds(30),
            pollInterval: .milliseconds(10),
            sleep: { interval in
                poll.yield()
                try? await Task.sleep(for: interval)
            }
        )
        guard case .ask = coordinator.decision() else { return XCTFail("A recovery copy must ask before quitting") }

        var copyFinished = false
        let replied = expectation(description: "quit replies once the recovery copy has finished")
        coordinator.cancelRunningWork {
            XCTAssertTrue(copyFinished, "quit replied while the recovery copy was still running")
            replied.fulfill()
        }
        // The coordinator is waiting: it has polled at least once.
        for await _ in polls { break }
        XCTAssertTrue(center.hasUnfinishedQuitBlockingWork, "quit cancels nothing here: the copy cannot stop part-way")

        // What the Settings section does when the copy is done (`setWork(nil)`).
        copyFinished = true
        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil)
        await fulfillment(of: [replied], timeout: 10)
    }
}
