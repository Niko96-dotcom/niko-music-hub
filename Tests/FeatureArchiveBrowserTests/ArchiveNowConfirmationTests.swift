import AppCore
@testable import FeatureArchiveBrowser
import Foundation
import ProjectVaultRuntime
import XCTest

@MainActor
final class ArchiveNowConfirmationTests: XCTestCase {
    func testRequestArchiveNowDoesNotEnqueueUntilConfirm() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }

        XCTAssertEqual(viewModel.vaultDialogs.pendingArchiveConfirmation?.trigger, .manual)
        // V3: the dialog carries the exact captured token and agrees it.
        let pending = try XCTUnwrap(viewModel.vaultDialogs.pendingArchiveConfirmation)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.songID, song.id)
        XCTAssertEqual(bound.trigger, .manual)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        XCTAssertTrue(viewModel.projectVaultPendingOperations.isEmpty)
        XCTAssertNil(viewModel.projectVaultActiveOperation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        viewModel.confirmPendingArchive()

        let enqueued = [viewModel.projectVaultActiveOperation].compactMap { $0 }
            + viewModel.projectVaultPendingOperations
        XCTAssertEqual(enqueued.map(\.trigger), [.manual])
        XCTAssertNil(viewModel.vaultDialogs.pendingArchiveConfirmation)

        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.projectVaultBusySongIDs.isEmpty }
    }

    func testCancelLeavesActiveAndQueueEmpty() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }
        XCTAssertNotNil(viewModel.vaultDialogs.pendingArchiveConfirmation)
        viewModel.cancelPendingArchive()

        XCTAssertNil(viewModel.vaultDialogs.pendingArchiveConfirmation)
        XCTAssertTrue(viewModel.projectVaultPendingOperations.isEmpty)
        XCTAssertNil(viewModel.projectVaultActiveOperation)
        XCTAssertTrue(viewModel.projectVaultBusySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testConfirmResetsBoundedDoneRetryBudget() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        viewModel.vaultOperations.doneRetryDelay = .milliseconds(20)
        let retried = TestEvent()
        XCTAssertTrue(viewModel.vaultOperations.scheduleRetry(for: song.id) { retried.signal() })
        try await retried.wait("the first retry")
        XCTAssertNil(viewModel.projectVaultRetryTasks[song.id])
        XCTAssertTrue(viewModel.vaultOperations.scheduleRetry(for: song.id) { retried.signal() })
        try await retried.wait("the second retry", times: 2)
        XCTAssertNil(viewModel.projectVaultRetryTasks[song.id])
        viewModel.vaultOperations.doneRetryDelay = .seconds(60)
        XCTAssertTrue(viewModel.vaultOperations.scheduleRetry(for: song.id) {})
        XCTAssertEqual(viewModel.projectVaultRetryAttemptCounts[song.id], 3)
        let staleRetry = try XCTUnwrap(viewModel.projectVaultRetryTasks[song.id])
        defer { staleRetry.cancel() }

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }
        viewModel.confirmPendingArchive()

        XCTAssertNil(viewModel.projectVaultRetryTasks[song.id])
        XCTAssertNil(viewModel.projectVaultRetryAttemptCounts[song.id])
        XCTAssertTrue(staleRetry.isCancelled)

        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.projectVaultBusySongIDs.isEmpty }
    }

    /// Archive Now pressed in "Manage storage": the board presents the
    /// confirmation, and SwiftUI shows it only once that sheet is closed, so
    /// the detail closes it as soon as the dialog waits.
    func testArchiveNowFromManageStorageClosesTheSheetForItsConfirmation() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        XCTAssertFalse(viewModel.vaultDialogs.hasPendingDialog)

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }
        XCTAssertTrue(viewModel.vaultDialogs.hasPendingDialog)

        viewModel.cancelPendingArchive()
        XCTAssertFalse(viewModel.vaultDialogs.hasPendingDialog)

        // Cancel transfer in the same sheet asks through the board's alert.
        viewModel.vaultDialogs.askToStopTransfer()
        XCTAssertTrue(viewModel.vaultDialogs.hasPendingDialog)
        viewModel.vaultDialogs.closeStopTransferQuestion()

        let source = try String(contentsOfFile: "Sources/FeatureArchiveBrowser/SongDetailView.swift", encoding: .utf8)
        XCTAssertTrue(source.contains(".sheet(isPresented: $storageExpanded)"))
        XCTAssertTrue(source.contains(".onChange(of: viewModel.vaultDialogs.hasPendingDialog)"))
        XCTAssertTrue(source.contains("if pending { storageExpanded = false }"))
    }

    func testArchiveNowKeepLocalGatesRemovalToCopyOnlyChrome() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        // Independent backup stays on, but Keep Local gates removal for this song.
        viewModel.setProjectKeepLocal(true, for: song)

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vaultDialogs.pendingArchiveConfirmation)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(pending.trigger, .manual)
        XCTAssertEqual(pending.willRemoveActiveCopy, false)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        XCTAssertEqual(bound.maximumDestructiveness, .copyOnly)
        XCTAssertTrue(pending.independentBackupConfirmed, "backup stays on while removal is gated")

        // The bound dialog must agree the copy-only token: no delete promise.
        let message = ProjectVaultConfirmationCopy.archiveNowMessage(
            songTitle: pending.songTitle,
            willRemoveActiveCopy: pending.willRemoveActiveCopy,
            independentBackupConfirmed: pending.independentBackupConfirmed
        )
        XCTAssertFalse(message.contains("permanently delete"))
        XCTAssertFalse(message.contains("do not go to the Trash"))
        XCTAssertTrue(message.contains("stays in place"))
        XCTAssertEqual(
            ProjectVaultConfirmationCopy.archiveNowTitle(willRemoveActiveCopy: pending.willRemoveActiveCopy),
            "Archive this project?"
        )
        XCTAssertEqual(
            ProjectVaultConfirmationCopy.archiveNowConfirmTitle(willRemoveActiveCopy: pending.willRemoveActiveCopy),
            "Archive Copy"
        )

        viewModel.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.projectVaultBusySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testArchiveNowRemovalApprovedBindsDestructiveChrome() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vaultDialogs.pendingArchiveConfirmation)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(pending.willRemoveActiveCopy, true)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        XCTAssertEqual(bound.maximumDestructiveness, .mayRemoveActiveCopy)

        let message = ProjectVaultConfirmationCopy.archiveNowMessage(
            songTitle: pending.songTitle,
            willRemoveActiveCopy: pending.willRemoveActiveCopy,
            independentBackupConfirmed: pending.independentBackupConfirmed
        )
        XCTAssertTrue(message.contains("permanently delete"))
        XCTAssertTrue(message.contains("Settings currently records that you protect the Archive with an independent backup"))
        XCTAssertEqual(
            ProjectVaultConfirmationCopy.archiveNowTitle(willRemoveActiveCopy: pending.willRemoveActiveCopy),
            "Archive and remove the Active copy?"
        )
        XCTAssertEqual(
            ProjectVaultConfirmationCopy.archiveNowConfirmTitle(willRemoveActiveCopy: pending.willRemoveActiveCopy),
            "Archive"
        )

        viewModel.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.projectVaultBusySongIDs.isEmpty }
    }
}
