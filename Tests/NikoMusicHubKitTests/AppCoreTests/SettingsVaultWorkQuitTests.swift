@testable import NikoMusicHubKit
import XCTest

/// ADR-019 for work that registers no cancel, such as the Settings ▸ Project Vault recovery copy
/// (`claimExtraJob`). Quit asks about it and says the truth: this work cannot stop part-way, so a
/// confirmed quit cancels nothing there, waits for it up to the deadline and then ends it unfinished.
/// Until 2026-11-09 it ran unregistered and quit cut it off without asking.
@MainActor
final class SettingsVaultWorkQuitTests: XCTestCase {
    func testWorkWithoutACancelAsksAndSaysQuitWaitsForIt() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        XCTAssertTrue(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.exportingRecoveryCopy))
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center)

        XCTAssertEqual(center.jobs, [], "Settings shows this progress itself; the jobs strip lists none of it")
        XCTAssertEqual(center.quitBlockingWork.map(\.id), ["recovery-copy"])
        XCTAssertEqual(center.quitBlockingWork.map(\.stopsAtQuit), [false])
        guard case .ask(let prompt) = coordinator.decision() else {
            return XCTFail("A recovery copy must ask before quitting")
        }
        XCTAssertEqual(prompt.message, """
        Exporting a recovery copy

        This work cannot stop part-way. Quitting waits up to 5 seconds for it to finish, then ends it unfinished.
        """)
        XCTAssertFalse(prompt.message.contains("Quitting stops them"), "nothing here stops on quit")
        XCTAssertEqual(prompt.quitButton, "Wait and Quit", "the button must not promise a stop the work does not have")
        XCTAssertEqual(prompt.keepOpenButton, "Keep Music Hub Open")

        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil)
        XCTAssertEqual(coordinator.decision(), .terminateNow, "finished work no longer holds quit")
    }

    func testMixedWorkSaysWhatStopsAndWhatQuitWaitsFor() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        center.setExtraJob(
            sourceID: ShellJobExtraSourceID.converter,
            status: ShellJobStatus(id: ShellJobExtraSourceID.converter.rawValue, title: "Loop.m4a", activityVerb: "Converting"),
            cancel: {}
        )
        XCTAssertTrue(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.exportingRecoveryCopy))
        let coordinator = HubTerminationCoordinator(jobStatusCenter: center, deadline: .milliseconds(1_500))

        guard case .ask(let prompt) = coordinator.decision() else { return XCTFail("Running work must ask") }
        // Extra sources come in the order of their IDs.
        XCTAssertEqual(prompt.message, """
        Exporting a recovery copy · cannot stop part-way
        Converting “Loop.m4a”

        Quitting stops the other work and waits up to 2 seconds for the work that cannot stop part-way to finish, then ends it unfinished.
        """)
        XCTAssertEqual(prompt.quitButton, "Stop and Quit", "quit stops the converter")
    }

    func testWorkThatStopsKeepsItsMessage() {
        let prompt = HubQuitPrompt(work: [ShellJobStatus(id: "job", title: "Track Mix", activityVerb: "Downloading")])
        XCTAssertEqual(prompt.message, "Downloading “Track Mix”\n\nQuitting stops them.")
        XCTAssertEqual(prompt.quitButton, "Stop and Quit")
    }

    /// The claim is the guard against a second run: it refuses while the source has an entry.
    func testAClaimIsRefusedWhileTheSourceHasAnEntry() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        XCTAssertTrue(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.exportingRecoveryCopy))
        XCTAssertFalse(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.openingRecoveryCopy))
        XCTAssertEqual(center.quitBlockingWork.map(\.title), ["Exporting a recovery copy"], "a refused claim leaves the entry")
        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil)
        XCTAssertTrue(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.openingRecoveryCopy))
    }

    /// `jobs` publishes listed rows only; the Settings buttons follow an unlisted entry through these changes.
    func testAnUnlistedEntryAnnouncesItsChangesForTheSettingsButtons() {
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        var changes: [ShellJobExtraSourceID] = []
        let subscription = center.extraJobChanges.sink { changes.append($0) }
        defer { subscription.cancel() }

        XCTAssertTrue(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.exportingRecoveryCopy))
        XCTAssertTrue(center.hasExtraJob(ShellJobExtraSourceID.recoveryCopy))
        XCTAssertFalse(center.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: ShellJobStatusCopy.openingRecoveryCopy))
        center.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil)

        XCTAssertFalse(center.hasExtraJob(ShellJobExtraSourceID.recoveryCopy))
        XCTAssertEqual(changes, [.recoveryCopy, .recoveryCopy], "the claim and the removal; a refused claim changes nothing")
        XCTAssertEqual(center.jobs, [], "the jobs strip still lists nothing")
    }
}
