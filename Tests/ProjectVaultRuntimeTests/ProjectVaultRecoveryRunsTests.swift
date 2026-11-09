import AppCore
import Foundation
import os
@testable import ProjectVaultRuntime
import XCTest

/// The Settings ▸ Project Vault runs (ADR-019): the test restore and the recovery copy run off the main
/// actor, hold their job center entry exactly while their file work runs, and the entry refuses a
/// second run, also from a rebuilt Settings section. Each test holds the work at a gate and waits for
/// the work to reach it.
@MainActor
final class ProjectVaultRecoveryRunsTests: XCTestCase {
    func testTestRestoreRunsOffTheMainActorAndHoldsItsQuitEntryWhileItRuns() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let temporary = try Self.temporaryDirectory()
        let reachedLastStep = expectation(description: "the test restore reached its last step")
        let release = DispatchSemaphore(value: 0)
        // Every way out of this test opens the gate, so a failed check leaves no parked thread.
        defer { release.signal() }
        let ranOnMainThread = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        // `now` is the drill's last step: it records the thread and holds the drill there.
        let drill = ProjectVaultRestoreDrill(temporaryDirectory: temporary, now: {
            ranOnMainThread.withLock { $0 = Thread.isMainThread }
            reachedLastStep.fulfill()
            release.wait()
            return Date(timeIntervalSince1970: 1_800_000_000)
        })

        let run = Task { await ProjectVaultRecoveryRuns(jobStatusCenter: center).testRestore(using: drill) }
        // This test runs on the main actor: it gets here only because the drill does not hold the main thread.
        await fulfillment(of: [reachedLastStep], timeout: 10)

        XCTAssertEqual(ranOnMainThread.withLock { $0 }, false, "the test restore must run off the main thread")
        XCTAssertEqual(center.quitBlockingWork.map(\.id), [ShellJobExtraSourceID.restoreDrill.rawValue])
        XCTAssertEqual(center.jobs, [], "Settings shows Testing… itself; the jobs strip lists nothing")
        guard case .ask(let prompt) = HubTerminationCoordinator(jobStatusCenter: center).decision() else {
            return XCTFail("quit must ask while the test restore runs")
        }
        XCTAssertTrue(prompt.message.contains("Testing a restore"), prompt.message)
        let second = await ProjectVaultRecoveryRuns(jobStatusCenter: center)
            .testRestore(using: ProjectVaultRestoreDrill(temporaryDirectory: temporary))
        XCTAssertNil(second, "a second test restore must be refused while the first runs")

        release.signal()
        let outcome = await run.value
        let result = try XCTUnwrap(try outcome?.get())
        XCTAssertEqual(result.fileCount, 2)
        XCTAssertEqual(result.completedAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(center.quitBlockingWork, [], "the entry ends with the test restore")
        XCTAssertEqual(HubTerminationCoordinator(jobStatusCenter: center).decision(), .terminateNow)
    }

    /// The export and the open share one entry, so the guard holds when SwiftUI rebuilt the Settings
    /// section and its `isWorking` started over: the center refuses the second run before it does any file work.
    func testExportAndOpenShareOneEntrySoASecondRunIsRefused() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let section = ProjectVaultRecoveryRuns(jobStatusCenter: center)
        let started = expectation(description: "the export's file work started")
        let release = DispatchSemaphore(value: 0)
        // Every way out of this test opens the gate, so a failed check leaves no parked thread.
        defer { release.signal() }
        let export = Task {
            await section.runRecoveryCopy(ShellJobStatusCopy.exportingRecoveryCopy) { () -> Int in
                started.fulfill()
                release.wait()
                return 1
            }
        }
        await fulfillment(of: [started], timeout: 10)

        let rebuiltSection = ProjectVaultRecoveryRuns(jobStatusCenter: center)
        let open = await rebuiltSection.openRecoveryCopy(at: URL(fileURLWithPath: "/nonexistent/recovery-copy")) { _ in
            XCTFail("a refused open must not launch anything")
        }
        XCTAssertNil(open, "opening must be refused while the export runs, before it reads any file")
        XCTAssertEqual(center.quitBlockingWork.map(\.title), ["Exporting a recovery copy"], "the refusal leaves the export's entry")

        release.signal()
        let exported = await export.value
        XCTAssertEqual(try exported?.get(), 1)
        XCTAssertEqual(center.quitBlockingWork, [], "the entry ends with the export")

        let next = await rebuiltSection.runRecoveryCopy(ShellJobStatusCopy.openingRecoveryCopy) { 2 }
        XCTAssertEqual(try next?.get(), 2, "once the export has ended, the next run claims the entry")
    }

    /// Opening a copy ends with launching it as a separate library; the entry holds until that launch has
    /// answered, so Settings offers no second run while the library starts.
    func testTheOpenHoldsItsEntryUntilTheLaunchHasAnswered() async throws {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let runs = ProjectVaultRecoveryRuns(jobStatusCenter: center)
        let launching = expectation(description: "the launch step runs")
        let (answers, answer) = AsyncStream.makeStream(of: Void.self)
        let open = Task {
            await runs.runRecoveryCopy(ShellJobStatusCopy.openingRecoveryCopy, then: { _ in
                launching.fulfill()
                for await _ in answers { break }
            }) { 7 }
        }
        await fulfillment(of: [launching], timeout: 10)

        XCTAssertTrue(center.hasExtraJob(ShellJobExtraSourceID.recoveryCopy), "the entry holds while the library starts")
        let second = await runs.runRecoveryCopy(ShellJobStatusCopy.exportingRecoveryCopy) { 1 }
        XCTAssertNil(second, "no second run while the launch has not answered")

        answer.yield()
        let opened = await open.value
        XCTAssertEqual(try opened?.get(), 7)
        XCTAssertFalse(center.hasExtraJob(ShellJobExtraSourceID.recoveryCopy), "the entry ends once the launch answered")
    }

    func testAFailedRunEndsItsEntry() async {
        struct CopyFailed: Error {}
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let outcome = await ProjectVaultRecoveryRuns(jobStatusCenter: center)
            .runRecoveryCopy(ShellJobStatusCopy.exportingRecoveryCopy) { () throws -> Int in throw CopyFailed() }

        guard case .failure(let error)? = outcome else { return XCTFail("the failure must come back to Settings") }
        XCTAssertTrue(error is CopyFailed)
        XCTAssertEqual(center.quitBlockingWork, [])
    }

    private static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProjectVaultRecoveryRunsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
