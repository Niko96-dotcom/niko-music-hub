import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import NikoMusicCore
import ProjectVaultRuntime
import XCTest

/// Bound-authorization UI consumer. Uses the real view-model queue
/// with a deterministic fake `ProjectVaultOperating` seam; every wait ends on an
/// event (a model change, a fake's call, a gate's entry or a finished task).
@MainActor
final class BoundArchiveAuthorizationTests: XCTestCase {
    // MARK: - Deterministic fake seam

    final class DeterministicBoundVaultRuntime: ProjectVaultOperating, @unchecked Sendable {
        struct CaptureCall: Sendable {
            let songID: String
            let trigger: ProjectVaultArchiveTrigger
            let removing: Bool
            let catalog: ProjectID?
        }
        struct AuthCall: Sendable {
            let songID: String
            let trigger: ProjectVaultArchiveTrigger
            let auth: ProjectVaultArchiveAuthorization
        }
        private let lock = NSLock()
        private var _captureCalls: [CaptureCall] = []
        private var _authCalls: [AuthCall] = []
        private var _copyCalls: [(songID: String, trigger: ProjectVaultArchiveTrigger)] = []
        private var _stableSnapshots: [String: ProjectVaultRuntimeSnapshot] = [:]
        /// Signalled after each call is recorded, before its impl runs.
        let captureCalled = TestEvent()
        let authorizedArchiveCalled = TestEvent()
        let copyArchiveCalled = TestEvent()
        var captureCalls: [CaptureCall] { lock.withLock { _captureCalls } }
        var authCalls: [AuthCall] { lock.withLock { _authCalls } }
        var copyCalls: [(songID: String, trigger: ProjectVaultArchiveTrigger)] {
            lock.withLock { _copyCalls }
        }
        var captureImpl: (@Sendable (Song, ProjectVaultArchiveTrigger, Bool, ProjectID?) async throws -> ProjectVaultArchiveAuthorization)?
        var archiveAuthImpl: (@Sendable (Song, ProjectVaultArchiveTrigger, ProjectVaultArchiveAuthorization) async throws -> ProjectVaultRuntimeSnapshot)?
        var archiveCopyImpl: (@Sendable (Song, ProjectVaultArchiveTrigger) async throws -> ProjectVaultRuntimeSnapshot)?

        func captureArchiveAuthorization(
            for song: Song,
            trigger: ProjectVaultArchiveTrigger,
            removingActiveCopy: Bool,
            catalogProjectID: ProjectID?
        ) async throws -> ProjectVaultArchiveAuthorization {
            lock.withLock {
                _captureCalls.append(CaptureCall(songID: song.id, trigger: trigger, removing: removingActiveCopy, catalog: catalogProjectID))
            }
            captureCalled.signal()
            if let impl = captureImpl {
                return try await impl(song, trigger, removingActiveCopy, catalogProjectID)
            }
            return Self.makeAuthorization(for: song, trigger: trigger, removing: removingActiveCopy, catalog: catalogProjectID)
        }

        func archive(song: Song, trigger: ProjectVaultArchiveTrigger) async throws -> ProjectVaultRuntimeSnapshot {
            lock.withLock { _copyCalls.append((song.id, trigger)) }
            copyArchiveCalled.signal()
            if let impl = archiveCopyImpl {
                return try await impl(song, trigger)
            }
            let snapshot = Self.makeStableSnapshot(for: song)
            lock.withLock { _stableSnapshots[song.id] = snapshot }
            return snapshot
        }

        func archive(song: Song, trigger: ProjectVaultArchiveTrigger, authorization: ProjectVaultArchiveAuthorization) async throws -> ProjectVaultRuntimeSnapshot {
            lock.withLock { _authCalls.append(AuthCall(songID: song.id, trigger: trigger, auth: authorization)) }
            authorizedArchiveCalled.signal()
            if let impl = archiveAuthImpl {
                return try await impl(song, trigger, authorization)
            }
            let snapshot = Self.makeStableSnapshot(for: song, catalog: authorization.catalogProjectID)
            lock.withLock { _stableSnapshots[song.id] = snapshot }
            return snapshot
        }

        func snapshots() async throws -> [ProjectVaultRuntimeSnapshot] {
            lock.withLock { Array(_stableSnapshots.values) }
        }
        func recoverAtLaunch() async {}
        func restoreAndOpen(snapshot: ProjectVaultRuntimeSnapshot) async throws -> VaultRestoreRecord {
            throw NSError(domain: "UnexpectedFixtureRestore", code: 1)
        }

        static func makeAuthorization(
            for song: Song,
            trigger: ProjectVaultArchiveTrigger,
            removing: Bool,
            catalog: ProjectID?
        ) -> ProjectVaultArchiveAuthorization {
            let identity: ProjectVaultSourceFileSystemIdentity
            if let live = try? ProjectVaultArchiveAuthorization.fileSystemIdentity(at: song.folderPath) {
                identity = live
            } else {
                identity = ProjectVaultSourceFileSystemIdentity(device: 1, inode: 1)
            }
            return ProjectVaultArchiveAuthorization(
                sourceCanonicalPath: ProjectVaultArchiveAuthorization.canonicalPath(for: song.folderPath),
                sourceFileSystemIdentity: identity,
                songID: song.id,
                catalogProjectID: catalog,
                activeRootID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                activeRootCanonicalPath: "/tmp/nmh-test-active",
                activeRootFileSystemIdentity: ProjectVaultSourceFileSystemIdentity(device: 11, inode: 11),
                archiveRootID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                archiveRootCanonicalPath: "/tmp/nmh-test-archive",
                archiveRootFileSystemIdentity: ProjectVaultSourceFileSystemIdentity(device: 22, inode: 22),
                trigger: trigger,
                maximumDestructiveness: removing ? .mayRemoveActiveCopy : .copyOnly,
                authorizedAt: Date()
            )
        }

        static func makeSnapshot(for song: Song, catalog: ProjectID? = nil) -> ProjectVaultRuntimeSnapshot {
            ProjectVaultRuntimeSnapshot(
                record: ProjectRecord(
                    id: catalog ?? ProjectID(),
                    canonicalTitle: song.effectiveDisplayTitle,
                    locations: []
                ),
                transfer: nil
            )
        }

        /// Stable runtime snapshot for automatic-Done tests. The transfer is a
        /// verified terminal (`archiveVerified`, Active copy retained) bound to
        /// the archived song, so a later `refreshProjectVaultSnapshots()` sees a
        /// persisted transfer and never enqueues another automatic generation
        /// merely because the song remains marked Done. Because the terminal is
        /// not owned (`VaultTransferOwnershipPolicy.ownsProject` is false), a
        /// later explicit `requestWorkflowDoneReconfirmation` still passes the
        /// production `canArchiveInProjectVault` gate and can capture a fresh
        /// confirmation; an in-progress state such as
        /// `copyingToArchiveStaging` would own the project and block that
        /// reconfirmation. The destination is a dummy archive path that never
        /// collides with a song folder, so no archived projection or file
        /// mutation is implied. This mirrors the production copy-only terminal
        /// without weakening any safety guard.
        static func makeStableSnapshot(for song: Song, catalog: ProjectID? = nil) -> ProjectVaultRuntimeSnapshot {
            let record = ProjectRecord(
                id: catalog ?? ProjectID(),
                canonicalTitle: song.effectiveDisplayTitle,
                locations: []
            )
            let transfer = VaultTransferRecord(
                projectID: record.id,
                sourceURL: song.folderPath,
                stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
                destinationURL: URL(fileURLWithPath: "/tmp/nmh-test-archive/\(record.id.description)"),
                state: .archiveVerified
            )
            return ProjectVaultRuntimeSnapshot(record: record, transfer: transfer)
        }
    }

    // MARK: - Suspended capture: cancel prevents a stale late modal

    func testSuspendedCaptureCancelPreventsLateModal() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.dialogs.captureProbe = { await gate.enterAndWait() }

        viewModel.vault.requestArchiveNow(for: song)
        try await gate.waitForEntry("the capture at its gate")
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        let capture = try XCTUnwrap(viewModel.vault.dialogs.captureTask)
        viewModel.vault.cancelPendingArchive()
        gate.open()
        // The cancelled capture resumes and exits without presenting.
        await capture.value
        XCTAssertTrue(runtime.captureCalls.isEmpty || viewModel.vault.dialogs.pendingArchiveConfirmation == nil)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        viewModel.vault.dialogs.captureProbe = nil
    }

    // MARK: - Suspended capture: replacement presents only the latest

    func testReplacedCaptureOnlyLatestPresents() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.dialogs.captureProbe = { await gate.enterAndWait() }

        viewModel.vault.requestArchiveNow(for: first)
        try await gate.waitForEntry("the capture at its gate")
        // Replacement bumps the generation and cancels the first capture.
        viewModel.vault.requestArchiveNow(for: second)
        try await gate.waitForEntry("the replacement capture at its gate", times: 2)
        gate.open()
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.songID, second.id)
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.songID, second.id)
        XCTAssertEqual(bound.trigger, .manual)
        XCTAssertEqual(pending.willRemoveActiveCopy, bound.permitsRemoval)
        // The superseded first capture never presented a late modal for the
        // wrong source.
        XCTAssertNotEqual(pending.songID, first.id)
        viewModel.vault.dialogs.captureProbe = nil
        viewModel.vault.cancelPendingArchive()
    }

    // MARK: - Exact token reaches queued execution and bounded retry

    func testExactAuthorizationReachesQueueAndRetry() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        viewModel.vault.operations.doneRetryDelay = .milliseconds(20)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        runtime.archiveAuthImpl = { _, _, _ in
            // The fake records the call before invoking this impl, so the
            // first queued execution postpones and the bounded retry succeeds.
            if runtime.authCalls.count == 1 {
                throw ProjectVaultRuntimeError.activityPostponed(.openFiles)
            }
            return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
        }

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let captured = try XCTUnwrap(try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation).authorization)
        XCTAssertEqual(runtime.captureCalls.count, 1)
        XCTAssertEqual(runtime.captureCalls.first?.trigger, .workflowDone)

        viewModel.vault.confirmPendingArchive()
        try await runtime.authorizedArchiveCalled.wait("the queued archive with the captured token")
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertEqual(runtime.authCalls.first?.auth, captured)
        XCTAssertTrue(runtime.copyCalls.isEmpty, "queue must use the exact token, not a fresh capture")

        // A delayed automatic retry NEVER reuses the destructive approval: it
        // carries the same bound token downgraded to copy-only, without
        // minting a fresh authorization.
        try await runtime.authorizedArchiveCalled.wait("the bounded retry", times: 2)
        XCTAssertEqual(runtime.authCalls.count, 2)
        XCTAssertEqual(captured.maximumDestructiveness, .mayRemoveActiveCopy)
        let retried = try XCTUnwrap(runtime.authCalls.dropFirst().first?.auth)
        XCTAssertEqual(retried, captured.downgradedToCopyOnly())
        XCTAssertEqual(retried.maximumDestructiveness, .copyOnly)
        XCTAssertEqual(retried.songID, captured.songID)
        XCTAssertEqual(retried.trigger, captured.trigger)
        XCTAssertEqual(retried.sourceCanonicalPath, captured.sourceCanonicalPath)
        XCTAssertEqual(retried.sourceFileSystemIdentity, captured.sourceFileSystemIdentity)
        XCTAssertEqual(retried.catalogProjectID, captured.catalogProjectID)
        XCTAssertEqual(retried.activeRootID, captured.activeRootID)
        XCTAssertEqual(retried.activeRootCanonicalPath, captured.activeRootCanonicalPath)
        XCTAssertEqual(retried.activeRootFileSystemIdentity, captured.activeRootFileSystemIdentity)
        XCTAssertEqual(retried.archiveRootID, captured.archiveRootID)
        XCTAssertEqual(retried.archiveRootCanonicalPath, captured.archiveRootCanonicalPath)
        XCTAssertEqual(retried.archiveRootFileSystemIdentity, captured.archiveRootFileSystemIdentity)
        XCTAssertEqual(retried.authorizedAt, captured.authorizedAt)
        XCTAssertEqual(runtime.captureCalls.count, 1, "retry must not mint a fresh authorization")
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    // MARK: - Settings escalation after dialog retains copy-only

    func testSettingsEscalationAfterCaptureRetainsCopyOnly() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let runtime = DeterministicBoundVaultRuntime()
        let store = fixture.settingsStore
        // Escalate between the capture and the queued execution: the queued
        // backup must still use the exact copy-only token, never a removal.
        runtime.captureImpl = { song, trigger, removing, catalog in
            try store.updateSettings {
                $0.vault.setSpaceIntent(.freeSpace)
                $0.vault.independentBackupConfirmed = true
            }
            return DeterministicBoundVaultRuntime.makeAuthorization(
                for: song, trigger: trigger, removing: removing, catalog: catalog
            )
        }
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await runtime.authorizedArchiveCalled.wait("the queued backup")
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(runtime.captureCalls.count, 1)
        XCTAssertEqual(runtime.captureCalls.first?.removing, false)
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertEqual(runtime.authCalls.first?.auth.maximumDestructiveness, .copyOnly)
        XCTAssertTrue(runtime.copyCalls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    // MARK: - Queued Done revoked by Undo never executes while slot held

    func testQueuedDoneUndoNeverExecutesWhenSlotHeld() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        viewModel.vault.operations.doneRetryDelay = .milliseconds(200)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let execGate = TestGate()
        defer { execGate.open() } // A failed wait must not leave the operation parked.
        runtime.archiveAuthImpl = { song, _, _ in
            if song.id == first.id {
                await execGate.enterAndWait()
                return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
            }
            return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
        }

        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)

        viewModel.vault.requestArchiveNow(for: first)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }

        viewModel.vault.requestWorkflowDoneArchive(for: second)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }
        XCTAssertEqual(viewModel.vault.operations.activeOperation?.songID, first.id)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus, .done)

        undoManager.undo()
        XCTAssertNil(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertNil(viewModel.vault.operations.retryTasks[second.id])
        XCTAssertNil(viewModel.vault.operations.retryAttemptCounts[second.id])

        execGate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(runtime.authCalls.filter { $0.songID == second.id }.isEmpty)
        XCTAssertTrue(runtime.copyCalls.filter { $0.songID == second.id }.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.folderPath.path))
        let queuedMessage = viewModel.vault.operations.operationMessages[second.id]
        XCTAssertTrue(queuedMessage?.contains("No project files were changed") == true)
    }

    // MARK: - Queued Done revoked by a status change keeps Undo distinctions

    func testQueuedDoneRevokedByStatusChangeKeepsUndoDistinction() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let execGate = TestGate()
        defer { execGate.open() } // A failed wait must not leave the operation parked.
        runtime.archiveAuthImpl = { song, _, _ in
            if song.id == first.id {
                await execGate.enterAndWait()
                return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
            }
            return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
        }

        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)

        viewModel.vault.requestArchiveNow(for: first)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }

        undoManager.beginUndoGrouping()
        viewModel.vault.requestWorkflowDoneArchive(for: second)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        undoManager.endUndoGrouping()
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }
        XCTAssertEqual(undoManager.undoActionName, "Mark Done")

        // Moving away from Done revokes the queued Done operation before it
        // runs. The status change itself stays undoable under its own name.
        // Explicit separate groups match individual UI actions; without this
        // the two registrations coalesce and a single undo would revert to nil.
        let doneSecond = try XCTUnwrap(viewModel.songs.first(where: { $0.id == second.id }))
        undoManager.beginUndoGrouping()
        viewModel.metadata.updateWorkflowStatus(for: doneSecond, status: .prod)
        undoManager.endUndoGrouping()
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus, .prod)
        XCTAssertEqual(undoManager.undoActionName, "Change Workflow Status")
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertNil(viewModel.vault.operations.retryTasks[second.id])

        execGate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(runtime.authCalls.filter { $0.songID == second.id }.isEmpty)
        XCTAssertTrue(runtime.copyCalls.filter { $0.songID == second.id }.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.folderPath.path))
        let queuedMessage = viewModel.vault.operations.operationMessages[second.id]
        XCTAssertTrue(queuedMessage?.contains("No project files were changed") == true)

        // The revoked status change undoes back to Done without re-archiving:
        // Done is a workflow status, distinct from the archive operation.
        undoManager.undo()
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus, .done)
        XCTAssertTrue(runtime.authCalls.filter { $0.songID == second.id }.isEmpty)
        XCTAssertTrue(runtime.copyCalls.filter { $0.songID == second.id }.isEmpty)
    }

    // MARK: - Inflight capture revoked by Undo never presents a late modal

    func testInflightCaptureUndoPreventsLateModal() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)

        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.dialogs.captureProbe = { await gate.enterAndWait() }
        viewModel.vault.requestWorkflowDoneArchive(for: viewModel.songs.first(where: { $0.id == song.id })!)
        try await gate.waitForEntry("the capture at its gate")
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        gate.open()
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.dialogs.captureProbe = nil
        viewModel.vault.confirmPendingArchive()
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .done)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        let reconfirmGate = TestGate()
        defer { reconfirmGate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.dialogs.captureProbe = { await reconfirmGate.enterAndWait() }
        let doneSong = try XCTUnwrap(viewModel.songs.first(where: { $0.id == song.id }))
        viewModel.vault.requestWorkflowDoneReconfirmation(for: doneSong)
        try await reconfirmGate.waitForEntry("the reconfirmation capture at its gate")
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        let reconfirmation = try XCTUnwrap(viewModel.vault.dialogs.captureTask)
        undoManager.undo()
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
        reconfirmGate.open()
        // The revoked capture resumes and ends without presenting.
        await reconfirmation.value
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        viewModel.vault.dialogs.captureProbe = nil
    }

    func testCancellingOneSongPreservesOtherSongsCapture() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.dialogs.captureProbe = { await gate.enterAndWait() }

        viewModel.vault.requestWorkflowDoneArchive(for: second)
        try await gate.waitForEntry("the capture at its gate")
        viewModel.vault.dialogs.cancelCapture(for: first.id)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        gate.open()
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        XCTAssertEqual(viewModel.vault.dialogs.pendingArchiveConfirmation?.songID, second.id)
        viewModel.vault.dialogs.captureProbe = nil
        viewModel.vault.cancelPendingArchive()
    }

    // MARK: - Retry revoked by Undo never re-executes

    func testRetryUndoPreventsSecondExecute() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        viewModel.vault.operations.doneRetryDelay = .milliseconds(200)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        runtime.archiveAuthImpl = { _, _, _ in
            if runtime.authCalls.count == 1 {
                throw ProjectVaultRuntimeError.activityPostponed(.openFiles)
            }
            return DeterministicBoundVaultRuntime.makeSnapshot(for: song)
        }
        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)

        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        viewModel.vault.confirmPendingArchive()
        try await runtime.authorizedArchiveCalled.wait("the postponed archive")
        XCTAssertEqual(runtime.authCalls.count, 1)
        // The postponed operation schedules its retry before it leaves the queue.
        try await waitUntil("the postponed operation to leave the queue", on: viewModel) {
            viewModel.vault.operations.busySongIDs.isEmpty
        }
        let retry = try XCTUnwrap(viewModel.vault.operations.retryTasks[song.id])

        undoManager.undo()
        XCTAssertNil(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus)
        XCTAssertNil(viewModel.vault.operations.retryTasks[song.id])
        XCTAssertNil(viewModel.vault.operations.retryAttemptCounts[song.id])

        // The revoked retry ends without running again. A retry that ran would have queued its
        // archive, which reaches the runtime in the Vault queue: count after the queue is empty.
        try await waitFor("the revoked retry", retry)
        try await viewModel.waitForVaultQueueToDrain()
        XCTAssertEqual(runtime.authCalls.count, 1)
        XCTAssertEqual(runtime.captureCalls.count, 1)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    // MARK: - P2: automatic Done respects presented identity sheet (stable binding)

    func testAutomaticDoneSkipsPresentedIdentitySongButArchivesUnrelated() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        // Mark both Done without an explicit confirmation so the next snapshot
        // refresh exercises the automatic copy-only path.
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: first), .saved)
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: second), .saved)
        let firstDone = try XCTUnwrap(viewModel.songs.first(where: { $0.id == first.id }))
        let secondDone = try XCTUnwrap(viewModel.songs.first(where: { $0.id == second.id }))
        XCTAssertEqual(firstDone.workflowStatus, .done)
        XCTAssertEqual(secondDone.workflowStatus, .done)

        // Seed a duplicate catalog so the presented review stably binds the
        // first song by location (never by title). The second song shares no
        // location and must stay unrelated.
        let idA = ProjectID(rawValue: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!)
        let idB = ProjectID(rawValue: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!)
        try seedDuplicateCatalogEntriesForAutomaticDone(on: fixture, projectIDs: [idA, idB])
        let review = ProjectIdentityReview(existingProjectID: idA, candidateProjectID: idB, reason: "Fixture ambiguity")
        viewModel.vault.identityReviewViewModel.adopt(review)
        viewModel.vault.dialogs.presentIdentityReview(ProjectIdentityReviewPresentation(
            review: review,
            title: firstDone.effectiveDisplayTitle,
            song: firstDone,
            trigger: .workflowDone
        ))

        await viewModel.vault.refreshProjectVaultSnapshots()
        // Unrelated Done song still gets its automatic copy-only archive.
        try await waitUntil("the unrelated song's automatic copy", onEachOf: runtime.copyArchiveCalled) {
            runtime.copyCalls.contains(where: { $0.songID == second.id })
        }
        // Same-song blocked: no automatic copy, capture, or bound execution. The
        // refresh queues its automatic copies at once, so a drained queue has run them all.
        try await waitUntil("the automatic copies to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertTrue(runtime.copyCalls.filter { $0.songID == first.id }.isEmpty)
        XCTAssertTrue(runtime.authCalls.filter { $0.songID == first.id }.isEmpty)
        XCTAssertFalse(viewModel.vault.operations.busySongIDs.contains(first.id))
        XCTAssertNil(viewModel.vault.operations.retryTasks[first.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        // The sheet promise holds: nothing archived for the blocked song until chosen.
        XCTAssertNotNil(viewModel.vault.dialogs.identityReviewPresentation)

        // Explicit resolution resumes normally via a fresh Done confirmation.
        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let confirmation = try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(confirmation.songID, first.id)
        XCTAssertEqual(confirmation.trigger, .workflowDone)
        _ = try XCTUnwrap(confirmation.authorization)
        XCTAssertTrue(runtime.copyCalls.filter { $0.songID == first.id }.isEmpty)

        viewModel.vault.confirmPendingArchive()
        try await waitUntil("the first song's confirmed archive", onEachOf: runtime.authorizedArchiveCalled) {
            runtime.authCalls.contains(where: { $0.songID == first.id })
        }
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
    }

    private func seedDuplicateCatalogEntriesForAutomaticDone(on fixture: FriendsWorkflowFixture, projectIDs: [ProjectID]) throws {
        let cpr = fixture.project.appendingPathComponent("Friends Workflow Song.cpr")
        let attributes = try FileManager.default.attributesOfItem(atPath: cpr.path)
        let modifiedAt = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let byteCount = try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
        let evidence = ProjectIdentityEvidence(
            folderName: fixture.project.lastPathComponent,
            cubaseFiles: [ProjectFileIdentity(name: "Friends Workflow Song.cpr", byteCount: byteCount, modifiedAt: modifiedAt)]
        )
        let entries = projectIDs.map { projectID in
            ProjectCatalogEntry(
                record: ProjectRecord(
                    id: projectID,
                    canonicalTitle: "Friends Workflow Song",
                    locations: [ProjectLocation(
                        rootID: fixture.activeID,
                        relativePath: fixture.project.lastPathComponent,
                        kind: .active,
                        availability: .local
                    )],
                    workflowState: .prod
                ),
                evidence: evidence
            )
        }
        try fixture.catalogStore().apply(ProjectCatalogReconciliation(entries: entries, reviews: [], metadataMigrations: [:]))
    }

    // MARK: - P2: batch stop preserves truthful recovery copy and counts

    func testBatchStopAtRemovalKeepsRecoveryCopyAndCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gate.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(for: second, label: "Archive", startMessage: "Archiving second…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }

        viewModel.vault.requestStopActiveProjectVaultTransfer()
        XCTAssertTrue(viewModel.vault.dialogs.pendingStopTransferConfirmation)
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        // Per-song recovery message for the interrupted operation stays truthful.
        let stoppedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[first.id])
        XCTAssertTrue(stoppedPerSong.contains("Transfer stopped"))
        XCTAssertTrue(stoppedPerSong.contains("Restore & Open"))
        XCTAssertTrue(stoppedPerSong.contains("Recover"))
        XCTAssertTrue(stoppedPerSong.contains("Partial copies are not verified"))
        XCTAssertEqual(viewModel.vault.projectVaultQueueMessage(for: first), stoppedPerSong)
        // The other song still completes normally per-song.
        let completedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(completedPerSong.contains("Backup copy verified"))

        // Global footer must not be an unqualified queue-finished overwrite.
        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertNotEqual(footer, "Project Vault queue finished.")
        XCTAssertFalse(footer == "Project Vault queue finished. Needs attention: \(first.effectiveDisplayTitle).")
        XCTAssertTrue(footer.contains("Transfer stopped"))
        XCTAssertTrue(footer.contains("Restore & Open"))
        XCTAssertTrue(footer.contains("Recover"))
        XCTAssertTrue(footer.contains("Partial copies are not verified"))
        // Accurate completed/cancelled counts for the two-item batch.
        XCTAssertTrue(footer.contains("1 completed"))
        XCTAssertTrue(footer.contains("1 stopped"))
        XCTAssertTrue(footer.contains("of 2"))
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 2)
    }

    func testSuccessfulBatchKeepsFinishedFooter() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        viewModel.vault.enqueueProjectVaultOperation(for: second, label: "Archive", startMessage: "Archiving second…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertEqual(viewModel.statusMessage, "Project Vault queue finished.")
        XCTAssertTrue(viewModel.vault.operations.queueFailures.isEmpty)
    }

    // MARK: - P2: cancelled queued work never counts as completed

    func testBatchStopWithQueuedCancelKeepsTruthfulCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gate.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(for: second, label: "Archive", startMessage: "Archiving second…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // Cancel the queued item before the active one finishes. It never
        // executes, so the final footer must not count it as completed.
        viewModel.vault.cancelQueuedProjectVaultOperation(for: second)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertFalse(viewModel.vault.operations.busySongIDs.contains(second.id))
        XCTAssertTrue(viewModel.vault.operations.canceledIDsForBatch.contains(second.id))
        let cancelledPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(cancelledPerSong.contains("No project files were changed"))

        viewModel.vault.requestStopActiveProjectVaultTransfer()
        XCTAssertTrue(viewModel.vault.dialogs.pendingStopTransferConfirmation)
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        let stoppedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[first.id])
        XCTAssertTrue(stoppedPerSong.contains("Transfer stopped"))
        // The cancelled per-song copy is never overwritten by the stop footer.
        XCTAssertEqual(viewModel.vault.operations.operationMessages[second.id], cancelledPerSong)

        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertNotEqual(footer, "Project Vault queue finished.")
        XCTAssertTrue(footer.contains("Transfer stopped"))
        // Truthful: nothing completed, one stopped, one cancelled of two.
        XCTAssertTrue(footer.contains("0 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("1 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("cancelled"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 2"), "footer was: \(footer)")
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 2)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
    }

    func testBatchStopWithUndoRevokedQueuedDoneKeepsTruthfulCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })

        // Prepare an Undo-revocable Done for the queued song without going
        // through capture: commit Done, then register its Undo step.
        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: second), .saved)
        viewModel.metadata.registerWorkflowStatusUndo(songID: second.id, previousStatus: nil, previousPosition: nil, actionName: "Mark Done")

        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gate.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(
            for: viewModel.songs.first(where: { $0.id == second.id })!,
            label: "Archive",
            startMessage: "Archiving second…",
            trigger: .workflowDone
        ) { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // Undo revokes the queued Done before it runs. It never executes.
        undoManager.undo()
        XCTAssertNil(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertFalse(viewModel.vault.operations.busySongIDs.contains(second.id))
        XCTAssertTrue(viewModel.vault.operations.canceledIDsForBatch.contains(second.id))
        let revokedMessage = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(revokedMessage.contains("No project files were changed"))

        viewModel.vault.requestStopActiveProjectVaultTransfer()
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertTrue(footer.contains("Transfer stopped"))
        XCTAssertTrue(footer.contains("0 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("1 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("cancelled"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 2"), "footer was: \(footer)")
        XCTAssertEqual(viewModel.vault.operations.operationMessages[second.id], revokedMessage)
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 2)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
    }

    // MARK: - REQUEST-69: repeated cancel/requeue counts every request

    func testRepeatedCancelRequeueKeepsRequestCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gate.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(for: second, label: "Archive", startMessage: "Archiving second…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // First cancel: one cancelled request.
        viewModel.vault.cancelQueuedProjectVaultOperation(for: second)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertEqual(viewModel.vault.operations.canceledRequestCountForBatch, 1)
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])

        // Requeue the same song: a new request (total 3), same stable songID.
        let liveSecond = try XCTUnwrap(viewModel.songs.first(where: { $0.id == second.id }))
        viewModel.vault.enqueueProjectVaultOperation(for: liveSecond, label: "Archive", startMessage: "Archiving second…") { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // Second cancel: two cancelled requests for one songID.
        viewModel.vault.cancelQueuedProjectVaultOperation(for: liveSecond)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertEqual(viewModel.vault.operations.canceledRequestCountForBatch, 2)
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
        let cancelledPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(cancelledPerSong.contains("No project files were changed"))

        viewModel.vault.requestStopActiveProjectVaultTransfer()
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        XCTAssertEqual(viewModel.vault.operations.stoppedRequestCountForBatch, 1)
        XCTAssertEqual(viewModel.vault.operations.canceledRequestCountForBatch, 2)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
        let stoppedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[first.id])
        XCTAssertTrue(stoppedPerSong.contains("Transfer stopped"))
        XCTAssertEqual(viewModel.vault.operations.operationMessages[second.id], cancelledPerSong)
        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertTrue(footer.contains("0 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("1 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("2 cancelled"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 3"), "footer was: \(footer)")
    }

    func testUndoRequeueUndoKeepsRequestCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let undoManager = UndoManager()
        viewModel.metadata.bindInjectedUndoManager(undoManager)
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: second), .saved)
        viewModel.metadata.registerWorkflowStatusUndo(songID: second.id, previousStatus: nil, previousPosition: nil, actionName: "Mark Done")

        let gate = TestGate()
        defer { gate.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gate.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(
            for: viewModel.songs.first(where: { $0.id == second.id })!,
            label: "Archive",
            startMessage: "Archiving second…",
            trigger: .workflowDone
        ) { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // First Undo revokes the queued Done: one cancelled request.
        undoManager.undo()
        XCTAssertNil(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertEqual(viewModel.vault.operations.canceledRequestCountForBatch, 1)
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])

        // Requeue the same Done: a new request for the same stable songID.
        let relive = try XCTUnwrap(viewModel.songs.first(where: { $0.id == second.id }))
        XCTAssertEqual(viewModel.metadata.commitWorkflowStatus(.done, for: relive), .saved)
        viewModel.metadata.registerWorkflowStatusUndo(songID: second.id, previousStatus: nil, previousPosition: nil, actionName: "Mark Done")
        viewModel.vault.enqueueProjectVaultOperation(
            for: viewModel.songs.first(where: { $0.id == second.id })!,
            label: "Archive",
            startMessage: "Archiving second…",
            trigger: .workflowDone
        ) { model in
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // Second Undo revokes again: two cancelled requests, one songID.
        undoManager.undo()
        XCTAssertNil(viewModel.songs.first(where: { $0.id == second.id })?.workflowStatus)
        XCTAssertFalse(viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }))
        XCTAssertEqual(viewModel.vault.operations.canceledRequestCountForBatch, 2)
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
        let revokedMessage = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(revokedMessage.contains("No project files were changed"))

        viewModel.vault.requestStopActiveProjectVaultTransfer()
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gate.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertTrue(footer.contains("0 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("1 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("2 cancelled"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 3"), "footer was: \(footer)")
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])
        XCTAssertEqual(viewModel.vault.operations.canceledIDsForBatch, [second.id])
        XCTAssertEqual(viewModel.vault.operations.operationMessages[second.id], revokedMessage)
    }

    func testRepeatedStopSameSongKeepsRequestCounts() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        _ = try fixture.addSong(named: "Second Project", extension: "cpr")
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let first = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == "Second Project" })
        let gateA = TestGate()
        defer { gateA.open() } // A failed wait must not leave the operation parked.
        let gateB = TestGate()
        defer { gateB.open() } // A failed wait must not leave the operation parked.
        let gateA2 = TestGate()
        defer { gateA2.open() } // A failed wait must not leave the operation parked.
        viewModel.vault.enqueueProjectVaultOperation(for: first, label: "Archive", startMessage: "Archiving first…") { _ in
            await gateA.enterAndWait()
            return false
        }
        viewModel.vault.enqueueProjectVaultOperation(for: second, label: "Archive", startMessage: "Archiving second…") { model in
            await gateB.enterAndWait()
            model.setProjectVaultStatusMessage("Backup copy verified. The project remains in Active Projects.")
            return true
        }
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        try await waitUntil("the second song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == second.id }) }

        // First stop: A interrupted while B waits.
        viewModel.vault.requestStopActiveProjectVaultTransfer()
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gateA.open()
        try await waitUntil("the second song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == second.id }
        XCTAssertEqual(viewModel.vault.operations.stoppedRequestCountForBatch, 1)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])

        // Requeue A while B still holds the slot: same song, new request.
        let liveFirst = try XCTUnwrap(viewModel.songs.first(where: { $0.id == first.id }))
        viewModel.vault.enqueueProjectVaultOperation(for: liveFirst, label: "Archive", startMessage: "Archiving first again…") { _ in
            await gateA2.enterAndWait()
            return false
        }
        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        try await waitUntil("the first song's queued request", on: viewModel) { viewModel.vault.operations.pendingOperations.contains(where: { $0.songID == first.id }) }

        // B completes, requeued A becomes active, then stops again.
        gateB.open()
        try await waitUntil("the first song's transfer to start", on: viewModel) { viewModel.vault.operations.activeOperation?.songID == first.id }
        viewModel.vault.requestStopActiveProjectVaultTransfer()
        viewModel.vault.confirmStopActiveProjectVaultTransfer()
        gateA2.open()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }

        XCTAssertEqual(viewModel.vault.operations.queueBatchCount, 3)
        XCTAssertEqual(viewModel.vault.operations.stoppedRequestCountForBatch, 2)
        XCTAssertEqual(viewModel.vault.operations.stoppedIDsForBatch, [first.id])
        let stoppedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[first.id])
        XCTAssertTrue(stoppedPerSong.contains("Transfer stopped"))
        let completedPerSong = try XCTUnwrap(viewModel.vault.operations.operationMessages[second.id])
        XCTAssertTrue(completedPerSong.contains("Backup copy verified"))
        let footer = try XCTUnwrap(viewModel.statusMessage)
        XCTAssertTrue(footer.contains("1 completed"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("2 stopped"), "footer was: \(footer)")
        XCTAssertTrue(footer.contains("of 3"), "footer was: \(footer)")
    }

    // MARK: - Free-space offer mints a fresh manual capture, never a stale Done token

    func testFreeSpaceManualCaptureIsFreshNotStaleDoneToken() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = DeterministicBoundVaultRuntime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        // A stale Done token must never authorize a later free-space removal.
        // Free Up Space routes through the manual capture, which mints a fresh
        // token for the same source with its own trigger.
        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let staleDone = try XCTUnwrap(try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation).authorization)
        XCTAssertEqual(staleDone.trigger, .workflowDone)
        viewModel.vault.cancelPendingArchive()
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        // The free-space path is the existing manual capture: a fresh
        // confirmation that rechecks every live gate at execution.
        viewModel.vault.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }
        let freshManual = try XCTUnwrap(try XCTUnwrap(viewModel.vault.dialogs.pendingArchiveConfirmation).authorization)
        XCTAssertEqual(freshManual.trigger, .manual)
        XCTAssertEqual(freshManual.maximumDestructiveness, .mayRemoveActiveCopy)
        XCTAssertNotEqual(freshManual, staleDone)
        XCTAssertEqual(runtime.captureCalls.count, 2)
        XCTAssertEqual(runtime.captureCalls[0].trigger, .workflowDone)
        XCTAssertEqual(runtime.captureCalls[1].trigger, .manual)
        XCTAssertTrue(runtime.authCalls.isEmpty, "fresh offer must not execute until confirmed")
        XCTAssertTrue(runtime.copyCalls.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        viewModel.vault.cancelPendingArchive()

        // The downgraded retry preserves every binding of the fresh token.
        let downgraded = freshManual.downgradedToCopyOnly()
        XCTAssertEqual(downgraded.songID, freshManual.songID)
        XCTAssertEqual(downgraded.trigger, freshManual.trigger)
        XCTAssertEqual(downgraded.sourceCanonicalPath, freshManual.sourceCanonicalPath)
        XCTAssertEqual(downgraded.sourceFileSystemIdentity, freshManual.sourceFileSystemIdentity)
        XCTAssertEqual(downgraded.catalogProjectID, freshManual.catalogProjectID)
        XCTAssertEqual(downgraded.activeRootID, freshManual.activeRootID)
        XCTAssertEqual(downgraded.archiveRootID, freshManual.archiveRootID)
        XCTAssertEqual(downgraded.authorizedAt, freshManual.authorizedAt)
        XCTAssertEqual(downgraded.maximumDestructiveness, .copyOnly)
        XCTAssertNotEqual(downgraded, freshManual)
    }
}
