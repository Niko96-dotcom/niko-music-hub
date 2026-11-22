import AppCore
import CoreTestSupport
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

        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.trigger, .manual)
        // V3: the dialog carries the exact captured token and agrees it.
        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.songID, song.id)
        XCTAssertEqual(bound.trigger, .manual)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        viewModel.vault.confirmPendingArchive()

        let enqueued = [viewModel.vault.operations.activeOperation].compactMap { $0 }
            + viewModel.vault.operations.pendingOperations
        XCTAssertEqual(enqueued.map(\.trigger), [.manual])
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    func testCancelLeavesActiveAndQueueEmpty() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        XCTAssertNotNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        viewModel.vault.cancelPendingArchive()

        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testConfirmResetsBoundedDoneRetryBudget() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        viewModel.vault.operations.doneRetryDelay = .milliseconds(20)
        let retried = TestEvent()
        XCTAssertTrue(viewModel.vault.operations.scheduleRetry(for: song.id) { retried.signal() })
        try await retried.wait("the first retry")
        XCTAssertNil(viewModel.vault.operations.retryTasks[song.id])
        XCTAssertTrue(viewModel.vault.operations.scheduleRetry(for: song.id) { retried.signal() })
        try await retried.wait("the second retry", times: 2)
        XCTAssertNil(viewModel.vault.operations.retryTasks[song.id])
        viewModel.vault.operations.doneRetryDelay = .seconds(60)
        XCTAssertTrue(viewModel.vault.operations.scheduleRetry(for: song.id) {})
        XCTAssertEqual(viewModel.vault.operations.retryAttemptCounts[song.id], 3)
        let staleRetry = try XCTUnwrap(viewModel.vault.operations.retryTasks[song.id])
        defer { staleRetry.cancel() }

        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()

        XCTAssertNil(viewModel.vault.operations.retryTasks[song.id])
        XCTAssertNil(viewModel.vault.operations.retryAttemptCounts[song.id])
        XCTAssertTrue(staleRetry.isCancelled)

        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    func testArchiveNowKeepLocalGatesRemovalToCopyOnlyChrome() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        // Independent backup stays on, but Keep Local gates removal for this song.
        viewModel.vault.setProjectKeepLocal(true, for: song)

        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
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

        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testArchiveNowRemovalApprovedBindsDestructiveChrome() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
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

        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }
}
