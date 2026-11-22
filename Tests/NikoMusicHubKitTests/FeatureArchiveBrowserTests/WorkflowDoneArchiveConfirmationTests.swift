import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import HubTestSupport
import ProjectVaultRuntime
import XCTest

@MainActor
final class WorkflowDoneArchiveConfirmationTests: XCTestCase {
    func testDoneDropDoesNotEnqueueUntilConfirm() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        XCTAssertNotEqual(song.workflowStatus, .done)

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.trigger, .workflowDone)
        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.songID, song.id)
        XCTAssertTrue(viewModel.vault.dialogs.pendingArchiveConfirmation?.willRemoveActiveCopy == true)
        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.songID, song.id)
        XCTAssertEqual(bound.trigger, .workflowDone)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        XCTAssertNil(viewModel.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        viewModel.vault.confirmPendingArchive()

        let live = try XCTUnwrap(viewModel.songs.first { $0.id == song.id })
        XCTAssertEqual(live.workflowStatus, .done)
        let enqueued = [viewModel.vault.operations.activeOperation].compactMap { $0 }
            + viewModel.vault.operations.pendingOperations
        XCTAssertEqual(enqueued.map(\.trigger), [.workflowDone])
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    func testDoneDropCancelLeavesStatusAndFiles() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        XCTAssertNotNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        viewModel.vault.cancelPendingArchive()

        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertNil(viewModel.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testListMenuDoneUsesSameConfirmation() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.metadata.applyWorkflowStatus(.done, for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.trigger, .workflowDone)
        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.songID, song.id)
        XCTAssertNil(viewModel.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        viewModel.vault.cancelPendingArchive()
    }

    func testPrivateBetaDoneBacksUpAndKeepsActiveFolder() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the Done backup to finish", on: viewModel) {
            viewModel.vault.operations.busySongIDs.isEmpty
                && (try? fixture.transferStore().allTransferRecords().isEmpty) == false
        }
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testSchedulerOffDoneStillOffersFreeSpaceChoice() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        // The background inactivity scheduler stays off, but the explicit
        // free-space intent plus the backup acknowledgement remain: the
        // user-initiated Done offer must still present the archive + free-space
        // choice instead of silently degrading to a copy.
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.trigger, .workflowDone)
        XCTAssertEqual(pending.willRemoveActiveCopy, true)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.trigger, .workflowDone)
        XCTAssertEqual(bound.maximumDestructiveness, .mayRemoveActiveCopy)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)

        viewModel.vault.cancelPendingArchive()
        XCTAssertNil(viewModel.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testConfirmedDoneUndoRestoresStatusWithoutDeletingFiles() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.rolloutStage = .privateBeta }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .prod)

        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)
        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()

        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .done)
        XCTAssertEqual(undoManager.undoActionName, "Mark Done")
        undoManager.undo()

        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .prod)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testNonDoneStatusChangeRegistersUndo() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)
        viewModel.metadata.applyWorkflowStatus(.waitingFeedback, for: song)

        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .waitingFeedback)
        XCTAssertEqual(undoManager.undoActionName, "Change Workflow Status")
        undoManager.undo()
        XCTAssertNil(viewModel.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
    }

    func testAutomaticDoneWithoutAuthorizationIsCopyOnly() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: song), .saved)
        let doneSong = try XCTUnwrap(viewModel.songs.first(where: { $0.id == song.id }))
        XCTAssertEqual(doneSong.workflowStatus, .done)

        viewModel.vault.archiveInProjectVault(doneSong, trigger: .workflowDone)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(runtime.copyCalls.count, 1)
        XCTAssertEqual(runtime.copyCalls.first?.trigger, .workflowDone)
        XCTAssertTrue(runtime.authCalls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    /// While the settings refuse a copy (Emergency Stop), the automatic Done
    /// copy queues nothing: each refused copy refreshed the snapshots, and
    /// with two Done songs without a copy that refresh queued the other one,
    /// forever. The first refresh after the stop ends backs both up.
    func testAutomaticDoneCopyWaitsWhileEmergencyStopIsOn() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Done Song", extension: "cpr")
        try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = true }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        XCTAssertEqual(viewModel.songs.count, 2)
        for song in viewModel.songs {
            XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: song), .saved)
        }
        XCTAssertEqual(viewModel.vault.observation.context?.allowsDoneCopy, false)

        await viewModel.vault.refreshProjectVaultSnapshots()
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(runtime.copyCalls.isEmpty)

        try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = false }
        viewModel.followStoredSettings()
        XCTAssertEqual(viewModel.vault.observation.context?.allowsDoneCopy, true)
        await viewModel.vault.refreshProjectVaultSnapshots()
        try await runtime.copyArchiveCalled.wait("both Done copies", times: 2)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(runtime.copyCalls.count, 2)
        XCTAssertEqual(Set(runtime.copyCalls.map(\.songID)), Set(viewModel.songs.map(\.id)))
        XCTAssertTrue(runtime.copyCalls.allSatisfy { $0.trigger == .workflowDone })
    }

    func testCancelledAfterDestructiveBoundaryIsTruthful() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let songPath = song.folderPath
        runtime.archiveAuthImpl = { latest, _, _ in
            try? FileManager.default.removeItem(at: songPath)
            _ = latest
            throw CancellationError()
        }

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        XCTAssertFalse(FileManager.default.fileExists(atPath: songPath.path))
        let status = viewModel.statusMessage ?? ""
        let detail = viewModel.vault.operations.operationMessages[song.id] ?? ""
        XCTAssertFalse(status.contains("is not deleted"))
        XCTAssertFalse(detail.contains("is not deleted"))
        XCTAssertFalse(status.contains("not deleted"))
        XCTAssertTrue(status.contains("Restore & Open") || detail.contains("Restore & Open") || status.contains("Recover") || detail.contains("Recover"))
        XCTAssertTrue(status.contains("not verified") || detail.contains("not verified") || status.contains("review") || detail.contains("review"))
    }

    /// Keep Local and Emergency Stop both rule out a removal, so Done opens no
    /// dialog: it marks Done, queues no copy, and the footer says why.
    func testDoneWithKeepLocalOrEmergencyStopMarksDoneWithoutACopy() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let open = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(open.willRemoveActiveCopy, "a removal keeps its explicit choice")
        XCTAssertEqual(open.vaultFolderName, fixture.archive.lastPathComponent)
        viewModel.vault.cancelPendingArchive()

        viewModel.vault.setProjectKeepLocal(true, for: song)
        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the song marked Done", on: viewModel) { viewModel.songs.first { $0.id == song.id }?.workflowStatus == .done }
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.statusMessage, ProjectVaultConfirmationCopy.doneKeepLocalMessage)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(nil, for: song), .saved)
        viewModel.vault.setProjectKeepLocal(false, for: song)

        try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = true }
        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the song marked Done", on: viewModel) { viewModel.songs.first { $0.id == song.id }?.workflowStatus == .done }
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(
            viewModel.statusMessage,
            "Marked Done. \(ProjectVaultConfirmationCopy.backupPausedMessage(for: .emergencyStop))"
        )
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        let current = try XCTUnwrap(viewModel.songs.first { $0.id == song.id })
        XCTAssertNil(viewModel.vault.projectVaultSnapshot(for: current)?.transfer)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testWorkflowDoneFreeSpaceQueuesRemovalToken() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.willRemoveActiveCopy, true)
        let captured = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(captured.maximumDestructiveness, .mayRemoveActiveCopy)

        viewModel.vault.confirmWorkflowDoneFreeSpace()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .done)
        try await runtime.authorizedArchiveCalled.wait("the free-space archive")
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertEqual(runtime.authCalls.first?.auth, captured)
        XCTAssertEqual(runtime.authCalls.first?.auth.maximumDestructiveness, .mayRemoveActiveCopy)
        XCTAssertEqual(runtime.captureCalls.count, 1)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    /// With "Keep on this Mac" no removal is possible, so a Done drop marks
    /// Done and backs up at once with the captured copy-only token; the
    /// free-space choice has nothing to confirm.
    func testWorkflowDoneFreeSpaceRequiresRemovalToken() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await runtime.authorizedArchiveCalled.wait("the Done backup")
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        viewModel.vault.confirmWorkflowDoneFreeSpace()
        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .done)
        let call = try XCTUnwrap(runtime.authCalls.first)
        XCTAssertEqual(call.songID, song.id)
        XCTAssertEqual(call.trigger, .workflowDone)
        XCTAssertEqual(call.auth.maximumDestructiveness, .copyOnly)
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertTrue(runtime.copyCalls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testWorkflowDoneKeepCopyDowngradesBoundToken() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let captured = try XCTUnwrap(try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation).authorization)
        XCTAssertEqual(captured.maximumDestructiveness, .mayRemoveActiveCopy)

        viewModel.vault.confirmWorkflowDoneKeepCopy()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .done)
        try await runtime.authorizedArchiveCalled.wait("the keep-copy archive")
        XCTAssertEqual(runtime.authCalls.count, 1)
        let queued = try XCTUnwrap(runtime.authCalls.first?.auth)
        XCTAssertEqual(queued, captured.downgradedToCopyOnly())
        XCTAssertEqual(queued.maximumDestructiveness, .copyOnly)
        XCTAssertEqual(queued.songID, captured.songID)
        XCTAssertEqual(queued.trigger, captured.trigger)
        XCTAssertEqual(runtime.captureCalls.count, 1, "keep-copy must not mint a fresh removal token")
        XCTAssertTrue(runtime.copyCalls.isEmpty)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testWorkflowDoneKeepLocalPinsWithoutTransfer() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = BoundArchiveAuthorizationTests.DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        viewModel.vault.confirmWorkflowDoneKeepLocal()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .done)
        // No transfer queued for Mark Done Without Backup. The saved pin reaches the archive
        // two main-queue turns on, and following it starts no Vault work. Vault work starts
        // from a capture or the queue, both at once: neither may be in flight, the queue
        // runs whatever it holds, and no new confirmation opened.
        await passMainQueueTurns(2)
        try await viewModel.waitForRefusedVaultActionsToSettle()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(runtime.authCalls.isEmpty)
        XCTAssertTrue(runtime.copyCalls.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        // Keep Local persisted: presentation shows pinned, readiness never offers free-space.
        let settings = try fixture.settingsStore.loadSettings()
        XCTAssertFalse(settings.vault.keepLocalPins.storedForm.isEmpty)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    func testWorkflowDoneChoiceCopyIsConciseAndKeepsCancel() {
        XCTAssertEqual(ProjectVaultConfirmationCopy.workflowDoneCancelTitle, "Cancel")
        XCTAssertEqual(ProjectVaultConfirmationCopy.workflowDoneFreeSpaceTitle, "Back Up and Remove from Mac")
        XCTAssertEqual(ProjectVaultConfirmationCopy.workflowDoneKeepCopyTitle, "Mark Done and Back Up")
        XCTAssertEqual(ProjectVaultConfirmationCopy.workflowDoneKeepLocalTitle, "Mark Done Without Backup")
        let removal = ProjectVaultConfirmationCopy.workflowDoneChoiceMessage(songTitle: "Test Song", willRemoveActiveCopy: true)
        XCTAssertTrue(removal.contains("marked Done"))
        XCTAssertTrue(removal.contains("permanently deletes"))
        XCTAssertFalse(removal.contains("Welcome to"))
        let keep = ProjectVaultConfirmationCopy.workflowDoneChoiceMessage(songTitle: "Test Song", willRemoveActiveCopy: false)
        XCTAssertTrue(keep.contains("stays"))
        XCTAssertTrue(keep.contains("marked Done"))
    }
}
