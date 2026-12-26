@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import NikoMusicCore
import XCTest

@MainActor
final class ProjectVaultFriendsWorkflowTests: XCTestCase {
    func testLaunchRecoveryRefreshesSongsWithoutFilesystemWatcher() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime(projectOpener: LinkedFailOnceOpener())
        let launchSong = Song(folderPath: fixture.project,
            originalFolderName: fixture.project.lastPathComponent, displayTitle: "Recovery")
        let launchAuthorization = try await runtime.captureArchiveAuthorization(
            for: launchSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        let archived = try await runtime.archive(song: launchSong, trigger: .manual, authorization: launchAuthorization)
        do {
            _ = try await runtime.restoreAndOpen(snapshot: archived)
            XCTFail("Expected first open to fail")
        } catch {}
        let model = fixture.viewModel(runtime: runtime, archiveRootWatcher: nil)
        try await waitUntil("the recovered song in the catalog", on: model) { model.songs.contains { $0.folderPath.lastPathComponent == fixture.project.lastPathComponent } }
        XCTAssertTrue(try fixture.transferStore().recoverableRestoreRecords().isEmpty)
    }

    func testRestoreDialogSelectsVersionAndKeepsOccupiedDestination() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let chosen = fixture.project.appendingPathComponent("Chosen.als")
        try Data("older-ableton-version".utf8).write(to: chosen)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: chosen.path)
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let original = try XCTUnwrap(model.songs.first)
        let restoreDialogAuthorization = try await runtime.captureArchiveAuthorization(
            for: original, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(original, authorization: restoreDialogAuthorization)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        model.vault.setShowArchivedProjects(true)
        let archived = try XCTUnwrap(model.songs.first)
        try FileManager.default.createDirectory(at: fixture.project, withIntermediateDirectories: true)
        let sentinel = fixture.project.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: sentinel)
        model.vault.performProjectVaultPrimaryAction(for: archived)
        try await waitUntil("the restore dialog", on: model) { model.vault.dialogs.projectVaultRestoreRequest != nil }
        let request = try XCTUnwrap(model.vault.dialogs.projectVaultRestoreRequest)
        XCTAssertTrue(request.options.versions.contains { $0.relativePath == "Chosen.als" })
        XCTAssertNotNil(request.options.destinationIssue(for: request.options.destinationRelativePath))
        model.vault.confirmProjectVaultRestore(selectedPath: "Chosen.als")
        XCTAssertNotNil(model.vault.dialogs.projectVaultRestoreRequest)
        XCTAssertTrue(try fixture.transferStore().recoverableRestoreRecords().isEmpty)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        model.vault.confirmProjectVaultRestore(selectedPath: "Chosen.als", destinationRelativePath: "Restored separately")
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertNil(model.vault.dialogs.projectVaultRestoreRequest)
        XCTAssertTrue(model.vault.operations.queueFailures.isEmpty)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("keep".utf8))
        let destination = fixture.active.appendingPathComponent("Restored separately")
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Chosen.als")), Data("older-ableton-version".utf8))
        let archive = try XCTUnwrap(fixture.transferStore().verifiedArchiveGeneration(projectID: fixture.projectID()))
        try VaultManifestBuilder().verify(try XCTUnwrap(archive.manifest), at: destination)
        try VaultManifestBuilder().verify(try XCTUnwrap(archive.manifest), at: archive.destinationURL)
    }

    func testRapidArchiveAndRestoreRequestsQueueAndDeduplicate() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let second = try fixture.addSong(named: "Second Ableton", extension: "als")
        let secondManifest = try VaultManifestBuilder().build(at: second)
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let firstSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let secondSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == second.lastPathComponent })
        let firstAuthorization = try await runtime.captureArchiveAuthorization(
            for: firstSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        let secondAuthorization = try await runtime.captureArchiveAuthorization(
            for: secondSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(firstSong, authorization: firstAuthorization)
        model.vault.archiveInProjectVault(secondSong, authorization: secondAuthorization)
        model.vault.archiveInProjectVault(secondSong, authorization: secondAuthorization)
        model.vault.archiveInProjectVault(firstSong, authorization: firstAuthorization)
        XCTAssertEqual(model.vault.operations.activeOperation?.songID, firstSong.id)
        XCTAssertEqual(model.vault.operations.pendingOperations.map(\.songID), [secondSong.id])
        XCTAssertEqual(model.vault.projectVaultQueueMessage(for: secondSong), "Queued: Archive — 1 ahead.")
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try fixture.transferStore().allTransferRecords().count, 2)
        XCTAssertTrue(model.vault.operations.queueFailures.isEmpty)

        model.vault.setShowArchivedProjects(true)
        let archived = model.songs
        XCTAssertEqual(archived.count, 2)
        for song in archived {
            model.vault.performProjectVaultPrimaryAction(for: song)
            model.vault.performProjectVaultPrimaryAction(for: song)
            try await waitUntil("the restore dialog", on: model) { model.vault.dialogs.projectVaultRestoreRequest != nil }
            model.vault.confirmProjectVaultRestore()
        }
        XCTAssertLessThanOrEqual(model.vault.operations.pendingOperations.count, 1)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(secondManifest, at: second)
        XCTAssertTrue(model.vault.operations.queueFailures.isEmpty)
    }

    func testFailedArchiveContinuesWithNextSongAndKeepsFailureVisible() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let second = try fixture.addSong(named: "Second Cubase", extension: "cpr")
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let firstSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let secondSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == second.lastPathComponent })
        let failedAuthorization = try await runtime.captureArchiveAuthorization(
            for: firstSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(firstSong, authorization: failedAuthorization)
        model.vault.archiveInProjectVault(secondSong, trigger: .backupCopy)
        // Only a disposable fixture disappears before the first queued task starts.
        try FileManager.default.removeItem(at: fixture.project)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(model.vault.operations.queueFailures, [firstSong.effectiveDisplayTitle])
        XCTAssertTrue(model.statusBaseMessage?.contains("Needs attention:") == true)
        XCTAssertTrue(model.vault.operations.operationMessages[firstSong.id]?.contains("did not complete") == true)
        XCTAssertTrue(model.vault.operations.operationMessages[secondSong.id]?.contains("Backup copy verified") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    func testCancelWaitingArchiveDoesNotCancelRunningBackup() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let second = try fixture.addSong(named: "Cancelled Cubase", extension: "cpr")
        let secondManifest = try VaultManifestBuilder().build(at: second)
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let firstSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let secondSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == second.lastPathComponent })
        let cancelledAuthorization = try await runtime.captureArchiveAuthorization(
            for: secondSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(firstSong, trigger: .backupCopy)
        model.vault.archiveInProjectVault(secondSong, authorization: cancelledAuthorization)
        model.vault.cancelQueuedProjectVaultOperation(for: secondSong)
        XCTAssertTrue(model.vault.operations.pendingOperations.isEmpty)
        XCTAssertEqual(model.vault.operations.activeOperation?.songID, firstSong.id)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        try VaultManifestBuilder().verify(secondManifest, at: second)
        XCTAssertEqual(try fixture.transferStore().allTransferRecords().count, 1)
    }

    func testCancelActiveTransferDoesNotRemoveActive() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let provider = FriendsHoldingWriteProvider(root: fixture.archive)
        let model = fixture.viewModel(runtime: try fixture.runtime(provider: provider))
        await model.scan()
        let song = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let archiveRootBefore = fixture.archive

        model.vault.archiveInProjectVault(song, trigger: .backupCopy)
        try await provider.writeStarted.wait("the archive write to start")
        XCTAssertEqual(model.vault.operations.activeOperation?.songID, song.id)

        model.vault.requestStopActiveProjectVaultTransfer()
        XCTAssertTrue(model.vault.dialogs.pendingStopTransferConfirmation)
        model.vault.keepActiveProjectVaultTransfer()
        XCTAssertFalse(model.vault.dialogs.pendingStopTransferConfirmation)
        XCTAssertEqual(model.vault.operations.activeOperation?.songID, song.id)

        model.vault.requestStopActiveProjectVaultTransfer()
        model.vault.confirmStopActiveProjectVaultTransfer()
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }

        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveRootBefore.path))
        XCTAssertFalse(
            try fixture.transferStore().allTransferRecords().contains {
                VaultTransferOwnershipPolicy.isVerifiedTerminal($0.state)
            }
        )
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
    }

    func testQueuedArchiveRechecksEmergencyStopAtDispatch() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let second = try fixture.addSong(named: "Waiting Cubase", extension: "cpr")
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let firstSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let secondSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == second.lastPathComponent })
        let emergencyAuthorization = try await runtime.captureArchiveAuthorization(
            for: secondSong, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.enqueueProjectVaultOperation(for: firstSong, label: "Test", startMessage: "Test") { _ in
            do {
                try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = true }
                return true
            } catch {
                XCTFail("Could not update Emergency Stop: \(error)")
                return false
            }
        }
        model.vault.archiveInProjectVault(secondSong, authorization: emergencyAuthorization)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        XCTAssertTrue(model.vault.operations.operationMessages[secondSong.id]?.contains("Emergency Stop") == true)
        XCTAssertFalse(try fixture.transferStore().allTransferRecords().contains { $0.state == .archivedOnlineOnly })
    }

    func testQueuedArchiveCancelsWhenConfiguredFoldersChange() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let model = fixture.viewModel(runtime: runtime)
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        let foldersAuthorization = try await runtime.captureArchiveAuthorization(
            for: song, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        model.vault.archiveInProjectVault(song, authorization: foldersAuthorization)
        // This pins the queue's own folder check; stop following stored
        // settings so the archive's root reload does not run first.
        model.storedSettingsCancellable = nil
        try fixture.settingsStore.updateSettings { $0.vault.archiveRootID = UUID() }
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        XCTAssertTrue(model.vault.operations.operationMessages[song.id]?.contains("folders changed") == true)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
    }

    func testLockAccessFailureEndsRequestAndAllowsNextQueuedBackup() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let second = try fixture.addSong(named: "After Lock Failure", extension: "cpr")
        let model = fixture.viewModel(runtime: try fixture.runtime())
        await model.scan()
        let firstSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let secondSong = try XCTUnwrap(model.songs.first { $0.originalFolderName == second.lastPathComponent })
        var attempts = 0
        model.vault.enqueueProjectVaultOperation(for: firstSong, label: "Test", startMessage: "Test") { model in
            do {
                try await model.waitForProjectVaultSlot {
                    attempts += 1
                    throw ProjectVaultRuntimeError.mutationLockUnavailable(EACCES)
                }
                return true
            } catch {
                model.setProjectVaultStatusMessage(error.localizedDescription)
                return false
            }
        }
        model.vault.archiveInProjectVault(secondSong, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(model.vault.operations.queueFailures, [firstSong.effectiveDisplayTitle])
        XCTAssertTrue(model.vault.operations.operationMessages[firstSong.id]?.contains("operation lock") == true)
        XCTAssertTrue(model.vault.operations.operationMessages[secondSong.id]?.contains("Backup copy verified") == true)
        XCTAssertEqual(try fixture.transferStore().allTransferRecords().count, 1)
    }

    func testQueueWaitsForBusyRuntimeAdmissionWithoutDroppingRequest() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let model = fixture.viewModel(runtime: try fixture.runtime())
        await model.scan()
        let song = try XCTUnwrap(model.songs.first)
        var attempts = 0
        model.vault.enqueueProjectVaultOperation(for: song, label: "Test", startMessage: "Test") { model in
            do {
                try await model.waitForProjectVaultSlot {
                    attempts += 1
                    if attempts == 1 { throw ProjectVaultRuntimeError.mutationInProgress }
                }
                return true
            } catch { return false }
        }
        try await waitUntil("the Vault queue to finish", on: model) { model.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(attempts, 2)
        XCTAssertTrue(model.vault.operations.queueFailures.isEmpty)
    }

    func testManualArchiveLeavesNormalBoardAndReturnsAfterRestore() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings {
            $0.vault.rolloutStage = .privateBeta
        }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let original = try XCTUnwrap(viewModel.songs.first)
        viewModel.vault.archiveInProjectVault(original, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(viewModel.songs.contains { $0.id == original.id })
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        let manualAuthorization = try await runtime.captureArchiveAuthorization(
            for: original, trigger: .manual, removingActiveCopy: true, catalogProjectID: nil)
        viewModel.vault.archiveInProjectVault(original, authorization: manualAuthorization)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.path))
        XCTAssertFalse(viewModel.songs.contains { $0.id == original.id })
        viewModel.vault.setShowArchivedProjects(true)
        let archived = try XCTUnwrap(viewModel.songs.first)
        XCTAssertEqual(viewModel.vault.projectVaultPresentation(for: archived)?.primaryAction, .restoreAndOpen)
        viewModel.vault.performProjectVaultPrimaryAction(for: archived)
        try await waitUntil("the restore dialog", on: viewModel) { viewModel.vault.dialogs.projectVaultRestoreRequest != nil }
        viewModel.vault.confirmProjectVaultRestore()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        viewModel.vault.setShowArchivedProjects(false)
        XCTAssertTrue(viewModel.songs.contains { $0.id == original.id })
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        let restored = try XCTUnwrap(viewModel.songs.first { $0.id == original.id })
        XCTAssertNil(viewModel.vault.projectVaultQueueMessage(for: restored))
    }

    func testMountedBrowserResumesPendingUploadWithoutClaimingSuccess() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.rolloutStage = .privateBeta }
        let provider = FriendsDelayedUploadProvider(pending: true)
        let runtime = try fixture.runtime(
            provider: provider,
            recoveryPolicy: .init(maximumAutomaticAttempts: 3, initialBackoff: 1, maximumBackoff: 2)
        )
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first)
        viewModel.metadata.updateWorkflowStatus(for: song, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        let store = try fixture.transferStore()
        try await waitUntil("the transfer waiting for its upload", on: viewModel) {
            (try? store.allTransferRecords().first?.state) == .awaitingProviderDurability
                && viewModel.vault.operations.busySongIDs.isEmpty
        }
        var failed = try XCTUnwrap(try store.allTransferRecords().first)
        XCTAssertTrue(failed.isWaitingForProviderUpload)
        XCTAssertTrue(viewModel.statusMessage?.contains("Waiting for cloud upload") == true)
        XCTAssertEqual(try XCTUnwrap(failed.nextRetryAt).timeIntervalSince(failed.updatedAt), 60, accuracy: 0.001)
        // Bring the persisted deadline forward to exercise the real mounted timer.
        failed.nextRetryAt = Date().addingTimeInterval(0.2)
        try store.save(failed)
        let due = try XCTUnwrap(failed.nextRetryAt)
        XCTAssertEqual(failed.retryCount, 0)
        XCTAssertGreaterThan(due, Date())
        // Snapshot refreshes must not postpone or multiply the pending timer.
        for _ in 0..<3 { await viewModel.vault.refreshProjectVaultSnapshots() }
        // The recovery task clears its deadline before it refreshes snapshots,
        // so also wait until the view model has observed the verified transfer.
        try await waitUntil("the recovered transfer in the archive", on: viewModel) {
            (try? store.record(id: failed.id)?.state) == .archiveVerified
                && viewModel.vault.observation.recoveryDeadline == nil
                && viewModel.vault.projectVaultSnapshot(for: song)?.transfer?.state == .archiveVerified
        }
        let completed = try XCTUnwrap(try store.record(id: failed.id))
        XCTAssertGreaterThanOrEqual(Date(), due)
        XCTAssertEqual(try store.allTransferRecords().count, 1)
        XCTAssertEqual(completed.durability, .syncedToProvider)
        XCTAssertNil(viewModel.vault.projectVaultQueueMessage(for: song))
        XCTAssertFalse(viewModel.statusMessage?.contains("Waiting for cloud upload") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.stagingURL.path))
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: completed.destinationURL)
        let barriers = await provider.barrierCount()
        XCTAssertEqual(barriers, 3, "One timeout, then staging and final-generation confirmation")
    }

    func testMountedBrowserResumesTimedOutCopyAtPersistedDeadlineWithoutAnotherTransfer() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.rolloutStage = .privateBeta }
        let provider = FriendsDelayedUploadProvider()
        let runtime = try fixture.runtime(
            provider: provider,
            recoveryPolicy: .init(maximumAutomaticAttempts: 3, initialBackoff: 1, maximumBackoff: 2)
        )
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first)
        viewModel.metadata.updateWorkflowStatus(for: song, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        let store = try fixture.transferStore()
        try await waitUntil("the timed-out copy to fail recoverably", on: viewModel) {
            (try? store.allTransferRecords().first?.state) == .failedRecoverable
                && viewModel.vault.operations.busySongIDs.isEmpty
        }
        let failed = try XCTUnwrap(try store.allTransferRecords().first)
        let due = try XCTUnwrap(failed.nextRetryAt)
        XCTAssertEqual(failed.retryCount, 1)
        XCTAssertGreaterThan(due, Date())
        // Snapshot refreshes must not postpone or multiply the pending timer.
        for _ in 0..<3 { await viewModel.vault.refreshProjectVaultSnapshots() }
        try await waitUntil("the resumed copy to verify", on: viewModel) {
            (try? store.record(id: failed.id)?.state) == .archiveVerified
                && viewModel.vault.observation.recoveryDeadline == nil
        }
        let completed = try XCTUnwrap(try store.record(id: failed.id))
        XCTAssertGreaterThanOrEqual(Date(), due)
        XCTAssertEqual(try store.allTransferRecords().count, 1)
        XCTAssertEqual(completed.durability, .syncedToProvider)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failed.stagingURL.path))
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: completed.destinationURL)
        let barriers = await provider.barrierCount()
        XCTAssertEqual(barriers, 3, "One timeout, then staging and final-generation confirmation")
    }

    func testEmergencyStopCancelsPendingMountedBrowserRecovery() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let provider = FriendsDelayedUploadProvider()
        let runtime = try fixture.runtime(
            provider: provider,
            recoveryPolicy: .init(maximumAutomaticAttempts: 3, initialBackoff: 1, maximumBackoff: 2)
        )
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        viewModel.metadata.updateWorkflowStatus(for: try XCTUnwrap(viewModel.songs.first), status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        // The queue schedules the recovery timer once it drains; the deadline publishes nothing.
        let drainedQueueScheduledRecovery = TestEvent()
        let scheduleRecovery = viewModel.vault.operations.onQueueDrained
        viewModel.vault.operations.onQueueDrained = {
            await scheduleRecovery?()
            drainedQueueScheduledRecovery.signal()
        }
        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the recovery timer", onEachOf: drainedQueueScheduledRecovery) {
            viewModel.vault.observation.recoveryDeadline != nil
        }
        let recoveryTimer = try XCTUnwrap(viewModel.vault.observation.recoveryTask)
        try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = true }
        await viewModel.vault.refreshProjectVaultSnapshots()
        XCTAssertNil(viewModel.vault.observation.recoveryDeadline)
        // The cancelled timer ends without recovering.
        await recoveryTimer.value
        XCTAssertTrue(recoveryTimer.isCancelled, "Emergency Stop must cancel the pending recovery")
        let records = try fixture.transferStore().allTransferRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.state, .failedRecoverable)
        let barriers = await provider.barrierCount()
        XCTAssertEqual(barriers, 1)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
    }

    func testCopyOnlyThenDonePreservesMetadataAndCorruptRestoreCanBeRetried() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let metadataStore = try SQLiteSongUserMetadataStore(database: fixture.database)
        let viewModel = fixture.viewModel(runtime: runtime, songMetadataStore: metadataStore)
        await viewModel.scan()
        let original = try XCTUnwrap(viewModel.songs.first)
        viewModel.metadata.updateAliases(for: original, aliasesText: "safety alias")
        viewModel.metadata.updateAppNote(for: original, note: "Retain this note across the Vault lifecycle")
        let active = try XCTUnwrap(viewModel.songs.first)

        // Create Backup Copy creates the generation before the later Done transition. The recovery that the scan
        // starts can still own the runtime; the app waits for its turn too (`waitForProjectVaultSlot`).
        let deadline = ContinuousClock.now + .seconds(eventWaitTimeout)
        while true {
            do {
                _ = try await runtime.archive(song: active, trigger: .backupCopy)
                break
            } catch ProjectVaultRuntimeError.mutationInProgress where ContinuousClock.now < deadline {
                await Task.yield()
            }
        }
        await viewModel.vault.refreshProjectVaultSnapshots()
        viewModel.metadata.updateWorkflowStatus(for: active, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        viewModel.vault.setShowArchivedProjects(true)
        try await waitUntil("the Done archive to remove the Active copy", on: viewModel) {
            !FileManager.default.fileExists(atPath: fixture.project.path)
                && viewModel.vault.operations.busySongIDs.isEmpty
        }
        let archived = try XCTUnwrap(viewModel.songs.first)
        XCTAssertEqual(archived.aliases, ["safety alias"])
        XCTAssertEqual(archived.appNote, active.appNote)
        XCTAssertEqual(archived.workflowStatus, .done)
        viewModel.metadata.updateAppNote(for: archived, note: "Do not create orphaned archive metadata")
        XCTAssertEqual(try metadataStore.loadAll()[original.id]?.appNote, active.appNote)
        XCTAssertNil(try metadataStore.loadAll()[archived.id])

        let transfer = try XCTUnwrap(try fixture.transferStore().verifiedArchiveGeneration(projectID: fixture.projectID()))
        let archiveAudio = transfer.destinationURL.appendingPathComponent("Audio/take.wav")
        let goodBytes = try Data(contentsOf: archiveAudio)
        var corrupted = goodBytes
        corrupted[0] ^= 0xff
        try corrupted.write(to: archiveAudio)
        viewModel.vault.performProjectVaultPrimaryAction(for: archived)
        try await waitUntil("the restore dialog", on: viewModel) { viewModel.vault.dialogs.projectVaultRestoreRequest != nil }
        viewModel.vault.confirmProjectVaultRestore()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        let failed = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: archived))
        XCTAssertEqual(failed.state, .needsAttention)
        let restoreID = try XCTUnwrap(failed.retryRestoreID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.path))

        viewModel.vault.retryReviewedProjectVaultRestore(for: archived)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertNil(try fixture.transferStore().restoreRecord(id: restoreID)?.completedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.project.path))

        try goodBytes.write(to: archiveAudio)
        viewModel.vault.retryReviewedProjectVaultRestore(for: archived)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertNotNil(try fixture.transferStore().restoreRecord(id: restoreID)?.completedAt)
        let restored = try XCTUnwrap(viewModel.songs.first { $0.id == original.id })
        XCTAssertEqual(restored.aliases, ["safety alias"])
        XCTAssertEqual(restored.appNote, active.appNote)
        XCTAssertEqual(restored.workflowStatus, .done)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: transfer.destinationURL)
    }

    func testArchiveOnlyProjectionRejectsWorkflowMutationAndFSEventDoesNotPromoteIt() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let sibling = fixture.active.appendingPathComponent("Still Active", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try Data("still-active-cpr".utf8)
            .write(to: sibling.appendingPathComponent("Still Active.cpr"))

        let watcher = TestArchiveRootWatcher()
        let indexStore = ProjectVaultRecordingArchiveIndexStore()
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(
            runtime: runtime,
            archiveIndexStore: indexStore,
            archiveRootWatcher: watcher
        )

        await viewModel.scan()
        let activeSong = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.metadata.updateWorkflowStatus(for: activeSong, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        viewModel.vault.setShowArchivedProjects(true)

        try await waitUntil("the archived card", on: viewModel) {
            !FileManager.default.fileExists(atPath: fixture.project.path)
                && viewModel.vault.operations.busySongIDs.isEmpty
                && viewModel.songs.contains {
                    $0.originalFolderName == "Friends Workflow Song"
                        && viewModel.vault.projectVaultPresentation(for: $0)?.state == .archived
                }
        }

        let archivedSong = try XCTUnwrap(viewModel.songs.first {
            $0.originalFolderName == "Friends Workflow Song"
                && viewModel.vault.projectVaultPresentation(for: $0)?.state == .archived
        })
        let archivePath = archivedSong.folderPath.standardizedFileURL.path
        XCTAssertFalse(viewModel.vault.canMutateWorkflowStatus(for: archivedSong))
        XCTAssertEqual(viewModel.vault.projectVaultPresentation(for: archivedSong)?.allowsWorkflowMutation, false)

        viewModel.selectSongOnBoard(archivedSong)
        viewModel.applyCatalogScanUpdate(
            ArchiveCatalogCoordinator.CatalogScanApplyResult(
                songs: viewModel.scannedSongs,
                diagnostics: try XCTUnwrap(viewModel.scanDiagnostics),
                statusMessage: "Fixture scan update",
                scannedAt: Date()
            ),
            roots: viewModel.roots
        )
        XCTAssertEqual(viewModel.page.selectedSong?.id, archivedSong.id)
        XCTAssertTrue(
            viewModel.songs.contains { $0.folderPath.standardizedFileURL.path == archivePath },
            "A scan apply must synchronously retain the opt-in archive projection."
        )

        viewModel.metadata.updateWorkflowStatus(for: archivedSong, status: .prod)
        XCTAssertEqual(
            viewModel.songs.first(where: { $0.folderPath.standardizedFileURL.path == archivePath })?.workflowStatus,
            .done,
            "Archive-only cards are restore targets and must not accept workflow edits."
        )

        _ = await viewModel.metadata.indexPersistTask?.value
        let persistedSnapshotCount = indexStore.savedSnapshots.count
        let mixdownFolder = sibling.appendingPathComponent("mixdown", isDirectory: true)
        try FileManager.default.createDirectory(at: mixdownFolder, withIntermediateDirectories: true)
        let mixdown = mixdownFolder.appendingPathComponent("Still Active mix.wav")
        try Data("incremental-mixdown".utf8).write(to: mixdown)
        watcher.simulateFilesystemChange(paths: [mixdown])

        try await waitUntil("the rescanned mixdown", on: viewModel) {
            viewModel.songs.first(where: { $0.originalFolderName == "Still Active" })?
                .previewCandidates.isEmpty == false
        }
        _ = await viewModel.metadata.indexPersistTask?.value

        XCTAssertGreaterThan(indexStore.savedSnapshots.count, persistedSnapshotCount)
        XCTAssertTrue(
            viewModel.songs.contains { $0.folderPath.standardizedFileURL.path == archivePath },
            "The visible archive projection should survive an unrelated active-root FSEvent."
        )
        XCTAssertFalse(
            viewModel.scannedSongs.contains { $0.folderPath.standardizedFileURL.path == archivePath },
            "An archive projection must not become scanner baseline state."
        )
        let persisted = try XCTUnwrap(indexStore.savedSnapshots.last)
        XCTAssertFalse(
            persisted.songs.contains { $0.folderPath.standardizedFileURL.path == archivePath },
            "An archive projection must not be written into the scanner index after an FSEvent."
        )
    }

    func testFriendsArchiveRemainsVisibleRestoresVerifiesAndKeepsLocalAcrossRelaunch() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)

        await viewModel.scan()
        let activeSong = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.metadata.updateWorkflowStatus(for: activeSong, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        XCTAssertFalse(viewModel.vault.observation.showsArchivedProjects)
        viewModel.vault.setShowArchivedProjects(true)

        try await waitUntil("the archived card", on: viewModel) {
            !FileManager.default.fileExists(atPath: fixture.project.path)
                && viewModel.vault.operations.busySongIDs.isEmpty
                && viewModel.songs.contains {
                    $0.originalFolderName == "Friends Workflow Song"
                        && viewModel.vault.projectVaultPresentation(for: $0) != nil
                }
        }

        let workflowSongs = viewModel.songs.filter { $0.originalFolderName == "Friends Workflow Song" }
        XCTAssertEqual(workflowSongs.count, 1, "Unexpected project paths: \(workflowSongs.map(\.folderPath.path))")
        let archivedSong = try XCTUnwrap(workflowSongs.first)
        XCTAssertNotEqual(archivedSong.folderPath.standardizedFileURL, fixture.project.standardizedFileURL)
        let archivedPresentation = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: archivedSong))
        XCTAssertEqual(archivedPresentation.state, .archived)
        XCTAssertEqual(archivedPresentation.primaryAction, .restoreAndOpen)

        viewModel.vault.setShowArchivedProjects(false)
        XCTAssertFalse(viewModel.songs.contains { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.vault.setShowArchivedProjects(true)
        let reShownArchivedSong = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })

        viewModel.vault.setProjectKeepLocal(true, for: reShownArchivedSong)
        let pinnedArchivedPresentation = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: reShownArchivedSong))
        XCTAssertTrue(pinnedArchivedPresentation.isKeepLocal)
        XCTAssertEqual(pinnedArchivedPresentation.state, .archived)
        XCTAssertEqual(pinnedArchivedPresentation.primaryAction, .restoreAndOpen)

        viewModel.vault.performProjectVaultPrimaryAction(for: reShownArchivedSong)
        try await waitUntil("the restore dialog", on: viewModel) { viewModel.vault.dialogs.projectVaultRestoreRequest != nil }
        viewModel.vault.confirmProjectVaultRestore()
        try await waitUntil("the verified restore", on: viewModel) {
            FileManager.default.fileExists(atPath: fixture.project.path)
                && viewModel.vault.operations.busySongIDs.isEmpty
                // The fixture runs with dry-run opening: nothing goes to a DAW.
                && viewModel.statusMessage == "Restored and verified in Active Projects. Dry run: not sent to a DAW."
        }

        let restoredSong = try XCTUnwrap(viewModel.songs.first { $0.folderPath.standardizedFileURL == fixture.project.standardizedFileURL })
        let restoredPresentation = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: restoredSong))
        XCTAssertTrue(restoredPresentation.isKeepLocal)
        XCTAssertEqual(restoredPresentation.state, .keepLocal)
        XCTAssertEqual(restoredPresentation.primaryAction, .openInCubase)

        let transfer = try XCTUnwrap(try fixture.transferStore().verifiedArchiveGeneration(projectID: fixture.projectID()))
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(try XCTUnwrap(transfer.manifest), at: transfer.destinationURL)

        do {
            _ = try await runtime.archive(song: restoredSong, trigger: .workflowDone)
            XCTFail("Keep Local must block later automatic archiving")
        } catch {
            XCTAssertEqual(error as? ProjectVaultRuntimeError, .keepLocal)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))

        let relaunchedRuntime = try fixture.runtime()
        await relaunchedRuntime.recoverAtLaunch()
        let relaunchedViewModel = fixture.viewModel(runtime: relaunchedRuntime)
        await relaunchedViewModel.scan()
        relaunchedViewModel.vault.setShowArchivedProjects(true)
        await relaunchedViewModel.vault.refreshProjectVaultSnapshots()

        XCTAssertEqual(
            relaunchedViewModel.songs.filter { $0.originalFolderName == "Friends Workflow Song" }.count,
            1
        )
        let relaunchedSong = try XCTUnwrap(relaunchedViewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        XCTAssertEqual(relaunchedViewModel.vault.projectVaultPresentation(for: relaunchedSong)?.state, .keepLocal)
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(try XCTUnwrap(transfer.manifest), at: transfer.destinationURL)
    }

    func testRestoreMessageClaimsTheDAWHandoffOnlyOutsideDryRun() {
        XCTAssertEqual(
            ArchiveVaultController.restoreCompletedMessage(dryRunOpen: false),
            "Restored and verified in Active Projects. Sent to its DAW to open; check any project or plug-in prompts there."
        )
        let dryRun = ArchiveVaultController.restoreCompletedMessage(dryRunOpen: true)
        XCTAssertEqual(dryRun, "Restored and verified in Active Projects. Dry run: not sent to a DAW.")
    }

    func testPersistedVerifiedActiveReconstructsReadyToFreeSpaceAfterFreshViewModel() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let original = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.vault.archiveInProjectVault(original, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        await viewModel.vault.refreshProjectVaultSnapshots()
        let readySong = try XCTUnwrap(viewModel.songs.first { $0.id == original.id })
        let readyPresentation = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: readySong))
        XCTAssertEqual(readyPresentation.state, .active)
        XCTAssertEqual(readyPresentation.primaryAction, .freeUpSpace)
        XCTAssertTrue(readyPresentation.isReadyToFreeSpace)
        XCTAssertEqual(readyPresentation.statusLabel, "Ready to free space")

        let freshRuntime = try fixture.runtime()
        await freshRuntime.recoverAtLaunch()
        let freshViewModel = fixture.viewModel(runtime: freshRuntime)
        await freshViewModel.scan()
        await freshViewModel.vault.refreshProjectVaultSnapshots()
        try await waitUntil("the song in the fresh catalog", on: freshViewModel) { freshViewModel.songs.contains { $0.id == original.id } }
        await freshViewModel.vault.refreshProjectVaultSnapshots()
        let freshSong = try XCTUnwrap(freshViewModel.songs.first { $0.id == original.id })
        let freshPresentation = try XCTUnwrap(freshViewModel.vault.projectVaultPresentation(for: freshSong))
        XCTAssertEqual(freshPresentation.state, .active)
        XCTAssertEqual(freshPresentation.primaryAction, .freeUpSpace)
        XCTAssertTrue(freshPresentation.isReadyToFreeSpace)
        XCTAssertEqual(freshPresentation.statusLabel, "Ready to free space")
        XCTAssertTrue(freshPresentation.explanation.contains("Nothing is removed until you confirm"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        let transfer = try XCTUnwrap(try fixture.transferStore().verifiedArchiveGeneration(projectID: fixture.projectID()))
        XCTAssertTrue(VaultTransferOwnershipPolicy.isVerifiedTerminal(transfer.state))
        XCTAssertEqual(transfer.manifestID, transfer.manifest?.id)
        let persistedManifest = try XCTUnwrap(transfer.manifest)
        XCTAssertNoThrow(try persistedManifest.validatePersistedContentEnvelope())
        try VaultManifestBuilder().verify(fixture.sourceManifest, at: fixture.project)
        try VaultManifestBuilder().verify(try XCTUnwrap(transfer.manifest), at: transfer.destinationURL)
        let snapshots = try await freshRuntime.snapshots()
        let snapshot = try XCTUnwrap(snapshots.first { $0.record.id == transfer.projectID })
        XCTAssertTrue(snapshot.record.locations.contains { $0.kind == .active })
        XCTAssertNotNil(snapshot.transfer)
        XCTAssertTrue(VaultTransferOwnershipPolicy.isVerifiedTerminal(snapshot.transfer?.state ?? .activeLocal))
    }

    func testWaitingProviderTransferNeverPresentsAsArchived() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let provider = FriendsDelayedUploadProvider(pending: true)
        let runtime = try fixture.runtime(
            provider: provider,
            recoveryPolicy: .init(maximumAutomaticAttempts: 3, initialBackoff: 1, maximumBackoff: 2)
        )
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.metadata.updateWorkflowStatus(for: song, status: .done)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        let store = try fixture.transferStore()
        try await waitUntil("the transfer waiting for its upload", on: viewModel) {
            (try? store.allTransferRecords().first?.state) == .awaitingProviderDurability
                && viewModel.vault.operations.busySongIDs.isEmpty
        }
        let waiting = try XCTUnwrap(try store.allTransferRecords().first)
        XCTAssertTrue(waiting.isWaitingForProviderUpload)
        await viewModel.vault.refreshProjectVaultSnapshots()
        let waitingSong = try XCTUnwrap(viewModel.songs.first { $0.id == song.id })
        let presentation = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: waitingSong))
        XCTAssertEqual(presentation.transferState, .awaitingProviderDurability)
        XCTAssertEqual(presentation.state, .archiving)
        XCTAssertEqual(presentation.statusLabel, "Waiting for upload")
        XCTAssertNotEqual(presentation.primaryAction, .restoreAndOpen)
        XCTAssertEqual(ProjectVaultCardPresentation.transferStatusLabel(.awaitingProviderDurability), "Waiting for upload")
        XCTAssertEqual(ProjectVaultCardPresentation.transferStatusLabel(.promotingArchiveGeneration), "Finalizing Vault copy")
    }

    func testKeepLocalAndPauseSuppressReadyToFreeSpaceOffer() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let original = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.vault.archiveInProjectVault(original, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        await viewModel.vault.refreshProjectVaultSnapshots()
        let readySong = try XCTUnwrap(viewModel.songs.first { $0.id == original.id })
        XCTAssertEqual(viewModel.vault.projectVaultPresentation(for: readySong)?.primaryAction, .freeUpSpace)

        viewModel.vault.setProjectKeepLocal(true, for: readySong)
        let pinned = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: readySong))
        XCTAssertTrue(pinned.isKeepLocal)
        XCTAssertEqual(pinned.state, .keepLocal)
        XCTAssertEqual(pinned.primaryAction, .openInCubase)
        XCTAssertFalse(pinned.isReadyToFreeSpace)

        viewModel.vault.setProjectKeepLocal(false, for: readySong)
        await viewModel.vault.refreshProjectVaultSnapshots()
        XCTAssertEqual(viewModel.vault.projectVaultPresentation(for: readySong)?.primaryAction, .freeUpSpace)

        try fixture.settingsStore.updateSettings { $0.vault.automationEmergencyStop = true }
        viewModel.vault.refreshProjectVaultPresentationContext()
        let paused = try XCTUnwrap(viewModel.vault.projectVaultPresentation(for: readySong))
        XCTAssertFalse(paused.isReadyToFreeSpace)
        XCTAssertEqual(paused.state, .active)
        XCTAssertEqual(paused.primaryAction, .openInCubase)
        XCTAssertFalse(paused.statusLabel.contains("Ready to free space"))
    }

    func testPersistedFreeSpaceActionInvokesFreshCaptureNotStaleApproval() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let original = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Friends Workflow Song" })
        viewModel.vault.archiveInProjectVault(original, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        await viewModel.vault.refreshProjectVaultSnapshots()
        let readySong = try XCTUnwrap(viewModel.songs.first { $0.id == original.id })
        XCTAssertEqual(viewModel.vault.projectVaultPresentation(for: readySong)?.primaryAction, .freeUpSpace)

        let stale = try await runtime.captureArchiveAuthorization(
            for: readySong, trigger: .workflowDone, removingActiveCopy: false, catalogProjectID: nil)
        XCTAssertEqual(stale.maximumDestructiveness, .copyOnly)
        XCTAssertEqual(stale.trigger, .workflowDone)

        viewModel.vault.performProjectVaultPrimaryAction(for: readySong)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.trigger, .manual)
        XCTAssertEqual(pending.songID, readySong.id)
        let fresh = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(fresh.trigger, .manual)
        XCTAssertEqual(fresh.maximumDestructiveness, .mayRemoveActiveCopy)
        XCTAssertNotEqual(fresh, stale)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        XCTAssertEqual(try fixture.transferStore().allTransferRecords().count, 1)
        viewModel.vault.cancelPendingArchive()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
    }
}

private struct FriendsClearActivityProbe: VaultAutomationActivityProbing {
    func cubaseStatus() async -> VaultActivityStatus { .clear }
    func openFileStatus(in projectURL: URL) async -> VaultActivityStatus { .clear }
    func writeActivityStatus(in projectURL: URL, since: Date) async -> VaultActivityStatus { .clear }
}

final class FriendsWorkflowFixture {
    let root: URL
    let active: URL
    let archive: URL
    let project: URL
    let sourceManifest: VaultManifest
    let database: SQLiteArchiveDatabase
    let settingsStore: UserDefaultsSettingsStore
    let activeID = UUID()
    let archiveID = UUID()
    let suite: String

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("friends-workflow-\(UUID().uuidString)", isDirectory: true)
        active = root.appendingPathComponent("Active", isDirectory: true)
        archive = root.appendingPathComponent("Archive", isDirectory: true)
        project = active.appendingPathComponent("Friends Workflow Song", isDirectory: true)
        try FileManager.default.createDirectory(
            at: project.appendingPathComponent("Audio", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data("friends-workflow-cpr".utf8)
            .write(to: project.appendingPathComponent("Friends Workflow Song.cpr"))
        try Data(repeating: 0x5a, count: 16_384)
            .write(to: project.appendingPathComponent("Audio/take.wav"))
        sourceManifest = try VaultManifestBuilder().build(at: project)
        database = try SQLiteArchiveDatabase(databaseURL: root.appendingPathComponent("vault.sqlite"))
        suite = "ProjectVaultFriendsWorkflowTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        settingsStore = UserDefaultsSettingsStore(userDefaults: defaults)
        var settings = AppSettings.default
        settings.musicRoots = [
            StoredMusicRoot(id: activeID, role: .active, url: active),
            StoredMusicRoot(id: archiveID, role: .archive, url: archive),
        ]
        settings.vault = VaultSettings(
            isEnabled: true,
            activeRootID: activeID,
            archiveRootID: archiveID,
            independentBackupConfirmed: true
        )
        settings.vault.setSpaceIntent(.freeSpace)
        try settingsStore.saveSettings(settings)
    }

    func addSong(named name: String, extension fileExtension: String) throws -> URL {
        let folder = active.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("fixture-project".utf8).write(to: folder.appendingPathComponent("\(name).\(fileExtension)"))
        return folder
    }

    func runtime(
        provider: (any ArchiveStorageProvider)? = nil,
        projectOpener: any VaultProjectOpening = SafeVaultProjectOpener(),
        recoveryPolicy: VaultTransferRecoveryPolicy = .production
    ) throws -> LiveProjectVaultRuntime {
        try LiveProjectVaultRuntime(
            settingsStore: settingsStore,
            transferStore: transferStore(),
            catalogStore: catalogStore(),
            projectOpener: projectOpener,
            activityProbe: FriendsClearActivityProbe(),
            capacityProbe: FriendsSafeCapacityProbe(),
            archiveProviderFactory: { root in provider ?? LocalFolderArchiveStorage(root: root) },
            recoveryPolicy: recoveryPolicy
        )
    }

    @MainActor
    func viewModel(
        runtime: any ProjectVaultOperating,
        archiveIndexStore: (any ArchiveIndexStoring)? = nil,
        songMetadataStore: (any SongUserMetadataStoring)? = nil,
        archiveRootWatcher: (any ArchiveRootWatching)? = NoopArchiveRootWatcher()
    ) -> ArchiveLibraryStore {
        ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: settingsStore),
            archiveIndexStore: archiveIndexStore,
            songMetadataStore: songMetadataStore,
            archiveRootWatcher: archiveRootWatcher,
            projectVaultRuntime: runtime,
            projectCatalogStore: try? catalogStore(),
            runtime: MusicHubRuntimeEnvironment(environment: [
                MusicHubRuntimeEnvironment.settingsSuiteKey: suite,
                MusicHubRuntimeEnvironment.dryRunOpenKey: "1",
            ])
        )
    }

    func transferStore() throws -> SQLiteVaultTransferStore {
        try SQLiteVaultTransferStore(database: database)
    }

    func catalogStore() throws -> SQLiteProjectCatalogStore {
        try SQLiteProjectCatalogStore(database: database)
    }

    func projectID() throws -> ProjectID {
        try XCTUnwrap(try catalogStore().loadEntries().first?.record.id)
    }

    /// Two catalog entries for the one project folder, as a duplicate of the same project.
    func seedDuplicateCatalogEntries(projectIDs: [ProjectID]) throws {
        let cpr = project.appendingPathComponent("Friends Workflow Song.cpr")
        let attributes = try FileManager.default.attributesOfItem(atPath: cpr.path)
        let modifiedAt = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let byteCount = try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
        let evidence = ProjectIdentityEvidence(
            folderName: project.lastPathComponent,
            cubaseFiles: [ProjectFileIdentity(
                name: "Friends Workflow Song.cpr",
                byteCount: byteCount,
                modifiedAt: modifiedAt
            )]
        )
        let entries = projectIDs.map { projectID in
            ProjectCatalogEntry(
                record: ProjectRecord(
                    id: projectID,
                    canonicalTitle: "Friends Workflow Song",
                    locations: [ProjectLocation(
                        rootID: activeID,
                        relativePath: project.lastPathComponent,
                        kind: .active,
                        availability: .local
                    )],
                    workflowState: .prod
                ),
                evidence: evidence
            )
        }
        try catalogStore().apply(
            ProjectCatalogReconciliation(entries: entries, reviews: [], metadataMigrations: [:])
        )
    }

    func cleanup() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

/// Starts every archive write and holds it until the transfer is cancelled.
private final class FriendsHoldingWriteProvider: ArchiveStorageProvider, Sendable {
    private let local: LocalFolderArchiveStorage
    let writeStarted = TestEvent()

    init(root: URL) {
        local = LocalFolderArchiveStorage(root: root)
    }

    func capabilities() async throws -> StorageCapabilities {
        try await local.capabilities()
    }
    func currentLocality(at location: URL, manifest: VaultManifest) async throws -> ArchiveStorageLocality {
        try await local.currentLocality(at: location, manifest: manifest)
    }
    func prepareForRead(_ location: URL) async throws {
        try await local.prepareForRead(location)
    }
    func prepareForWrite(at root: URL) async throws {
        writeStarted.signal()
        try await runUntilCancelled()
    }
    func waitUntilDurable(_ location: URL) async throws -> VaultDurability {
        try await local.waitUntilDurable(location)
    }
    func materialize(_ location: URL) async throws {
        try await local.materialize(location)
    }
    func evictIfSupported(_ location: URL) async throws -> EvictionResult {
        try await local.evictIfSupported(location)
    }
}

private actor FriendsDelayedUploadProvider: ArchiveStorageProvider {
    let pending: Bool
    init(pending: Bool = false) { self.pending = pending }
    private var barriers = 0
    func capabilities() async throws -> StorageCapabilities {
        .init(waitsForDurability: true, supportsMaterialization: false, supportsEviction: false)
    }
    func prepareForRead(_ location: URL) async throws {}
    func prepareForWrite(at root: URL) async throws {}
    func waitUntilDurable(_ location: URL) async throws -> VaultDurability {
        barriers += 1
        if barriers == 1 { throw pending ? FileProviderArchiveStorageError.uploadPending : FileProviderArchiveStorageError.durabilityUnavailable }
        return .syncedToProvider
    }
    func materialize(_ location: URL) async throws {}
    func evictIfSupported(_ location: URL) async throws -> EvictionResult { .unsupported }
    func barrierCount() -> Int { barriers }
}

private struct FriendsSafeCapacityProbe: ProjectVaultCapacityProbing {
    func snapshot(sourceURL: URL, archiveRootURL: URL) throws -> ProjectVaultCapacitySnapshot {
        ProjectVaultCapacitySnapshot(
            activeAvailableCapacityBytes: 500 * 1_073_741_824,
            archiveAvailableCapacityBytes: 500 * 1_073_741_824,
            projectedArchiveBytes: 1_073_741_824
        )
    }
}

private final class ProjectVaultRecordingArchiveIndexStore: ArchiveIndexStoring, @unchecked Sendable {
    private(set) var savedSnapshots: [ArchiveIndexSnapshot] = []

    func loadLatest() throws -> ArchiveIndexSnapshot? { nil }

    func save(_ snapshot: ArchiveIndexSnapshot) throws {
        savedSnapshots.append(snapshot)
    }
}

private final class LinkedFailOnceOpener: VaultProjectOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var didFail = false
    func openProject(at projectURL: URL, allowedRoot: URL) throws -> MusicItemOpener.OpenResult? {
        let fail = lock.withLock {
            let first = !didFail
            didFail = true
            return first
        }
        if fail { throw LocalVaultRestoreError.noSupportedProject }
        return try SafeVaultProjectOpener().openProject(at: projectURL, allowedRoot: allowedRoot)
    }
}
