@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import NikoMusicCore
import XCTest

/// Package 3: Keep Local pins survive under every identity key, copy-only
/// verified Active projects report a persistent Verified copy status without
/// hiding, the board hides only completed archive-only projects, the free-space
/// offer composes the removal gate, and Resume work is the only path that
/// changes workflow after a restore. Fixture-only; no real music.
@MainActor
final class ProjectVaultRestoreBoardTests: XCTestCase {
    func testPinsPreservedUnderProjectIDKey() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        model.vault.archiveInProjectVault(song, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        await model.vault.refreshProjectVaultSnapshots()

        // Keep Local stored by catalog project ID alone must still pin the card.
        // The runtime honors it; the card cache must not clear it with a
        // source-path-only check.
        let projectID = try XCTUnwrap(try fixture.catalogStore().loadEntries().first?.record.id)
        try fixture.settingsStore.updateSettings { $0.vault.keepLocalPins.pin(KeepLocalPins.Project(projectIDs: [projectID])) }
        model.vault.refreshProjectVaultPresentationContext()
        let presentation = try XCTUnwrap(model.vault.projectVaultPresentation(for: song))
        XCTAssertTrue(presentation.isKeepLocal)
        XCTAssertEqual(presentation.state, .keepLocal)
        XCTAssertEqual(presentation.primaryAction, .openInCubase)
    }

    func testCopyOnlyShowsVerifiedCopyWithoutHiding() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        model.vault.archiveInProjectVault(song, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        await model.vault.refreshProjectVaultSnapshots()

        // Archive verification is reported separately from workflow status and
        // the project stays visible without opting into archived projects.
        let ready = try XCTUnwrap(model.songs.first { $0.id == song.id })
        let presentation = try XCTUnwrap(model.vault.projectVaultPresentation(for: ready))
        XCTAssertTrue(presentation.isVerifiedCopy)
        XCTAssertEqual(presentation.state, .active)
        XCTAssertEqual(presentation.statusLabel, "Verified copy")
        XCTAssertEqual(presentation.primaryAction, .openInCubase)
        XCTAssertFalse(model.vault.observation.showsArchivedProjects)
        XCTAssertTrue(model.songs.contains { $0.id == song.id })

        // Readiness needs the generation to still exist in the configured
        // namespace, not merely a lexical bound path.
        let generation = try XCTUnwrap(try fixture.transferStore().verifiedArchiveGeneration(
            projectID: try fixture.projectID())?.destinationURL)
        try FileManager.default.removeItem(at: generation)
        await model.vault.refreshProjectVaultSnapshots()
        let unready = try XCTUnwrap(model.vault.projectVaultPresentation(for: ready))
        XCTAssertFalse(unready.isVerifiedCopy)
        XCTAssertFalse(unready.isReadyToFreeSpace)
        XCTAssertEqual(unready.statusLabel, "Active")
    }

    func testBoardHidesOnlyCompletedArchiveOnly() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let removedURL = try fixture.addSong(named: "Board Removed", extension: "cpr")
        _ = try fixture.addSong(named: "Board Copy", extension: "cpr")
        let waitingURL = try fixture.addSong(named: "Board Waiting", extension: "cpr")
        let failedURL = try fixture.addSong(named: "Board Failed", extension: "cpr")
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        XCTAssertEqual(model.songs.count, 5)

        // Stable identity is the folder name: raw folderPath URLs differ by
        // /tmp vs /private/tmp canonicalization, so direct URL equality misses.
        let removed = try XCTUnwrap(model.songs.first { $0.originalFolderName == "Board Removed" })
        XCTAssertEqual(
            removed.folderPath.resolvingSymlinksInPath().path,
            removedURL.resolvingSymlinksInPath().path,
            "canonical paths agree; raw URL equality does not"
        )
        let removalAuthorization = try await runtime.captureArchiveAuthorization(
            for: removed, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(removed, authorization: removalAuthorization)
        for name in ["Friends Workflow Song", "Board Copy", "Board Waiting", "Board Failed"] {
            let song = try XCTUnwrap(model.songs.first { $0.originalFolderName == name })
            model.vault.archiveInProjectVault(song, trigger: .backupCopy)
        }
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }

        // Pending and error states stay on the normal board: only the
        // completed archive-only project is governed by the toggle.
        // Their next retry is far away: a planted row without a date is due now,
        // and the recovery timer would settle it while the test reads the board.
        let store = try fixture.transferStore()
        func transferID(for folder: URL) throws -> VaultTransferRecord {
            let records = try store.allTransferRecords()
            return try XCTUnwrap(records.first { $0.sourceURL.lastPathComponent == folder.lastPathComponent })
        }
        var waiting = try transferID(for: waitingURL)
        waiting.plantJournalState(.awaitingProviderDurability)
        waiting.nextRetryAt = .distantFuture
        try store.save(waiting)
        var failed = try transferID(for: failedURL)
        failed.plantJournalState(.failedRecoverable)
        failed.nextRetryAt = .distantFuture
        failed.error = VaultTransferError(origin: .awaitingProviderDurability, reason: .providerUnsynced, message: "test")
        try store.save(failed)
        await model.vault.refreshProjectVaultSnapshots()
        await model.scan()

        XCTAssertFalse(model.vault.observation.showsArchivedProjects)
        XCTAssertEqual(model.vault.observation.archivedCount, 1)
        let visible = Set(model.songs.map(\.originalFolderName))
        XCTAssertFalse(visible.contains("Board Removed"))
        for name in ["Friends Workflow Song", "Board Copy", "Board Waiting", "Board Failed"] {
            XCTAssertTrue(visible.contains(name), name)
        }
        let waitingSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == "Board Waiting" })
        let waitingPresentation = try XCTUnwrap(model.vault.projectVaultPresentation(for: waitingSong))
        XCTAssertEqual(waitingPresentation.state, .archiving)
        XCTAssertEqual(waitingPresentation.statusLabel, "Waiting for upload")
        let failedSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == "Board Failed" })
        XCTAssertEqual(model.vault.projectVaultPresentation(for: failedSong)?.primaryAction, .retry)

        model.vault.setShowArchivedProjects(true)
        let archived = try XCTUnwrap(model.songs.first { $0.originalFolderName == "Board Removed" })
        XCTAssertEqual(model.vault.projectVaultPresentation(for: archived)?.state, .archived)
        XCTAssertEqual(model.vault.projectVaultPresentation(for: archived)?.primaryAction, .restoreAndOpen)
        model.vault.setShowArchivedProjects(false)
        XCTAssertFalse(model.songs.contains { $0.originalFolderName == "Board Removed" })
    }

    func testResumeWorkMovesDoneToProdWhileRestoreLeavesWorkflow() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        model.vault.archiveInProjectVault(song, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }

        // A restored-equivalent Done project offers Resume; nothing else
        // changes workflow on the restore path.
        XCTAssertEqual(model.metadata.commitWorkflowStatus(.done, for: song), .saved)
        let done = try XCTUnwrap(model.songs.first { $0.id == song.id })
        XCTAssertEqual(done.workflowStatus, .done)
        XCTAssertTrue(model.vault.canResumeRestoredWork(for: done))
        model.vault.resumeRestoredWork(for: done)
        let resumed = try XCTUnwrap(model.songs.first { $0.id == song.id })
        XCTAssertEqual(resumed.workflowStatus, .prod)
        XCTAssertFalse(model.vault.canResumeRestoredWork(for: resumed))

        // Archived-only cards stay restore targets, never workflow inputs.
        model.vault.setShowArchivedProjects(true)
        for candidate in model.songs {
            if model.vault.projectVaultPresentation(for: candidate)?.state == .archived {
                XCTAssertFalse(model.vault.canResumeRestoredWork(for: candidate))
            }
        }
    }
}

/// Unified confirmation routing: manual Archive Now and Done choices share one
/// presenter contract. A manual confirm consumes the exact captured token
/// without touching workflow status; Done-only choices never fire from a
/// manual pending; cancel keeps the Active folder with an empty queue.
/// Fixture-only; no real music.
@MainActor
final class ProjectVaultArchiveConfirmationRoutingTests: XCTestCase {
    func testManualConfirmConsumesBoundTokenWithoutWorkflowChange() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        XCTAssertNil(song.workflowStatus)

        model.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: model) { model.vault.dialogs.pendingArchiveConfirmation != nil }
        let pending = try XCTUnwrap(model.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.trigger, .manual)
        XCTAssertEqual(pending.songID, song.id)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)

        // Manual confirm consumes the pending itself: no fresh capture, no
        // workflow change, and the manual operation is queued exactly once.
        model.vault.confirmPendingArchive()
        XCTAssertNil(model.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertNil(model.songs.first { $0.id == song.id }?.workflowStatus)
        let enqueued = [model.vault.operations.activeOperation].compactMap { $0 }
            + model.vault.operations.pendingOperations
        XCTAssertEqual(enqueued.map(\.trigger), [.manual])
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
    }

    func testManualCancelKeepsActiveAndQueueEmpty() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)

        model.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: model) { model.vault.dialogs.pendingArchiveConfirmation != nil }
        model.vault.cancelPendingArchive()

        XCTAssertNil(model.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertNil(model.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(model.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(model.vault.operations.activeOperation)
        XCTAssertTrue(model.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testDoneChoicesNeverFireFromManualPending() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)

        model.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: model) { model.vault.dialogs.pendingArchiveConfirmation != nil }

        // Every Done-only choice must ignore a manual pending: the dialog,
        // the workflow status, and the queue all stay untouched.
        model.vault.confirmWorkflowDoneFreeSpace()
        XCTAssertNotNil(model.vault.dialogs.pendingArchiveConfirmation)
        model.vault.confirmWorkflowDoneKeepCopy()
        XCTAssertNotNil(model.vault.dialogs.pendingArchiveConfirmation)
        model.vault.confirmWorkflowDoneKeepLocal()
        XCTAssertNotNil(model.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertNil(model.songs.first { $0.id == song.id }?.workflowStatus)
        XCTAssertTrue(model.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(model.vault.operations.activeOperation)

        model.vault.cancelPendingArchive()
        XCTAssertNil(model.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }
}
