import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Combine
import Foundation
import NikoMusicCore
import os
import ProjectVaultRuntime
import XCTest

/// Vault observation ownership: prepared settings/catalog/snapshot transitions,
/// pin preservation, atomic poller publish, unavailable vs journal-failure
/// semantics, and recovery timer lifecycle. Render-path settings I/O is covered
/// by the existing `ProjectVaultPresentationCacheTests` cache test (reused, not
/// duplicated here). Deterministic fakes only; no source-string checks and no
/// writable test setters — all mutations go through owner intentional methods.
@MainActor
final class ArchiveVaultObservationTests: XCTestCase {
    // MARK: - Fakes

    enum RuntimeMode {
        case serve
        case unavailable
        case journalFailure
    }

    final class ObservationTestRuntime: ProjectVaultOperating, @unchecked Sendable {
        private let lock = NSLock()
        private var _served: [ProjectVaultRuntimeSnapshot] = []
        private var _mode: RuntimeMode = .serve
        private var _snapshotsCalls = 0
        private var _dueCalls = 0
        private var _recoverCalls = 0
        var dueDate: Date?
        /// Signalled after each `nextAutomaticRecoveryDate()` call is counted.
        let dueDateRead = TestEvent()

        var snapshotsCalls: Int { lock.withLock { _snapshotsCalls } }
        var dueCalls: Int { lock.withLock { _dueCalls } }
        var recoverCalls: Int { lock.withLock { _recoverCalls } }

        func setServed(_ snapshots: [ProjectVaultRuntimeSnapshot]) {
            lock.withLock { _served = snapshots }
        }

        func setMode(_ mode: RuntimeMode) {
            lock.withLock { _mode = mode }
        }

        func snapshots() async throws -> [ProjectVaultRuntimeSnapshot] {
            lock.withLock { _snapshotsCalls += 1 }
            let mode = lock.withLock { _mode }
            switch mode {
            case .serve:
                return lock.withLock { _served }
            case .unavailable:
                throw ProjectVaultRuntimeError.unavailable
            case .journalFailure:
                throw ProjectVaultRuntimeError.archiveFailed("injected journal read failure")
            }
        }

        func archive(song: Song, trigger: ProjectVaultArchiveTrigger) async throws -> ProjectVaultRuntimeSnapshot {
            throw ProjectVaultRuntimeError.unavailable
        }

        func restoreAndOpen(snapshot: ProjectVaultRuntimeSnapshot) async throws -> VaultRestoreRecord {
            throw ProjectVaultRuntimeError.unavailable
        }

        func recoverAtLaunch() async {
            lock.withLock { _recoverCalls += 1 }
        }

        func nextAutomaticRecoveryDate() async throws -> Date? {
            lock.withLock { _dueCalls += 1 }
            dueDateRead.signal()
            return lock.withLock { dueDate }
        }
    }

    private struct Harness {
        let root: URL
        let active: URL
        let archive: URL
        let store: UserDefaultsSettingsStore
        let suite: String
        let activeID: UUID
        let archiveID: UUID

        func cleanup() {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeHarness() throws -> Harness {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-observation-\(UUID().uuidString)", isDirectory: true)
        let active = root.appendingPathComponent("Active", isDirectory: true)
        let archive = root.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let suite = "ArchiveVaultObservationTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = UserDefaultsSettingsStore(userDefaults: defaults)
        let activeID = UUID()
        let archiveID = UUID()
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
        try store.saveSettings(settings)
        return Harness(root: root, active: active, archive: archive, store: store, suite: suite, activeID: activeID, archiveID: archiveID)
    }

    private func makeSong(in active: URL, named name: String, workflow: ProjectWorkflowStatus? = nil) -> Song {
        Song(folderPath: active.appendingPathComponent(name, isDirectory: true), originalFolderName: name, displayTitle: name, workflowStatus: workflow)
    }

    private func makeTransferSnapshot(song: Song, recordID: ProjectID, state: VaultTransferState) -> ProjectVaultRuntimeSnapshot {
        let record = ProjectRecord(id: recordID, canonicalTitle: song.effectiveDisplayTitle, locations: [])
        let transfer = VaultTransferRecord(
            projectID: recordID,
            sourceURL: song.folderPath,
            stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
            destinationURL: URL(fileURLWithPath: "/tmp/nmh-observation-archive/\(recordID.description)"),
            state: state
        )
        return ProjectVaultRuntimeSnapshot(record: record, transfer: transfer)
    }

    /// A transfer record whose project still has its Active folder on this Mac.
    private func makeActiveTransferSnapshot(
        song: Song,
        harness: Harness,
        state: VaultTransferState,
        pinned: Bool = false,
        configure: (inout VaultTransferRecord) -> Void = { _ in }
    ) -> ProjectVaultRuntimeSnapshot {
        let recordID = ProjectID()
        let record = ProjectRecord(
            id: recordID,
            canonicalTitle: song.effectiveDisplayTitle,
            locations: [ProjectLocation(rootID: harness.activeID, relativePath: song.originalFolderName, kind: .active, availability: .local)],
            pinned: pinned
        )
        var transfer = VaultTransferRecord(
            projectID: recordID,
            sourceURL: song.folderPath,
            stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
            destinationURL: harness.archive.appendingPathComponent(recordID.description, isDirectory: true),
            state: state
        )
        configure(&transfer)
        return ProjectVaultRuntimeSnapshot(record: record, transfer: transfer)
    }

    /// A project restored to Active whose historical archive folder is `song`.
    private func makeLinkedArchiveSnapshot(song: Song, harness: Harness) -> ProjectVaultRuntimeSnapshot {
        let archiveLocation = ProjectLocation(rootID: harness.archiveID, relativePath: song.originalFolderName, kind: .archive, availability: .local)
        let record = ProjectRecord(
            canonicalTitle: song.effectiveDisplayTitle,
            locations: [
                ProjectLocation(rootID: harness.activeID, relativePath: song.originalFolderName, kind: .active, availability: .local),
                archiveLocation,
            ]
        )
        return ProjectVaultRuntimeSnapshot(
            record: record,
            transfer: nil,
            linkedArchive: ProjectVaultLinkedArchive(location: archiveLocation, url: song.folderPath)
        )
    }

    private func makeViewModel(harness: Harness, runtime: ObservationTestRuntime, songs: [Song]) -> ArchiveBrowserViewModel {
        let viewModel = ArchiveBrowserViewModel(
            context: TestToolContext.make(settingsStore: harness.store),
            archiveRootWatcher: NoopArchiveRootWatcher(),
            projectVaultRuntime: runtime,
            scanOverride: { _ in ScanResult(songs: songs) }
        )
        viewModel.applyCatalogEdit(.load(songs))
        viewModel.refreshProjectVaultPresentationContext()
        return viewModel
    }

    // MARK: - Prepared settings/catalog/snapshot transitions + pin preservation

    func testPreparedContextSnapshotTransitionPreservesRuntimePin() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Pinned Song")
        let observation = ArchiveVaultObservation()
        let settings = try harness.store.loadSettings()

        XCTAssertTrue(observation.refreshContext(settings: settings, songs: [song]))
        XCTAssertNotNil(observation.context)
        XCTAssertEqual(observation.presentation(for: song)?.state, .active)

        // Indexed pinned snapshot (transfer source key): `.activeLocal` is not
        // an archiving phase, so the Keep Local pin decides the card state.
        let recordID = ProjectID()
        let record = ProjectRecord(
            id: recordID,
            canonicalTitle: song.effectiveDisplayTitle,
            locations: [ProjectLocation(rootID: harness.activeID, relativePath: song.originalFolderName, kind: .active, availability: .local)],
            pinned: true
        )
        let transfer = VaultTransferRecord(
            projectID: recordID,
            sourceURL: song.folderPath,
            stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
            destinationURL: URL(fileURLWithPath: "/tmp/nmh-observation-archive/\(recordID.description)"),
            state: .activeLocal
        )
        XCTAssertTrue(observation.stageSnapshots([ProjectVaultRuntimeSnapshot(record: record, transfer: transfer)]))
        XCTAssertTrue(observation.rebuildCards(for: [song], notifyWhenChanged: false))
        XCTAssertEqual(observation.presentation(for: song)?.state, .keepLocal)
        XCTAssertTrue(observation.presentation(for: song)?.isKeepLocal == true)

        // A settings refresh without the pin must never clear the runtime pin.
        XCTAssertFalse(observation.refreshContext(settings: settings, songs: [song]))
        XCTAssertEqual(observation.presentation(for: song)?.state, .keepLocal)
    }

    func testSettingsKeepLocalPinFlowsThroughPreparedContext() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Settings Pinned")
        try harness.store.updateSettings { $0.vault.keepLocalPins.pin(KeepLocalPins.Project(songIDs: [song.id])) }
        let settings = try harness.store.loadSettings()

        let observation = ArchiveVaultObservation()
        XCTAssertTrue(observation.refreshContext(settings: settings, songs: [song]))
        XCTAssertEqual(observation.presentation(for: song)?.state, .keepLocal)
    }

    // MARK: - Live update notification through the view model

    func testApplyPolledSnapshotsPublishesOnceThroughViewModel() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.active, named: "Live Phase Song")
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        // Settle init background recovery before subscribing.
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }

        var publications = 0
        let cancellable = viewModel.objectWillChange.sink { _ in publications += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        let recordID = ProjectID()
        let copying = makeTransferSnapshot(song: song, recordID: recordID, state: .copyingToArchiveStaging)
        XCTAssertTrue(viewModel.vaultObservation.applyPolledSnapshots([copying], songs: [song]))
        XCTAssertEqual(publications, 1, "a changed phase must publish once through the view-model bridge")
        XCTAssertEqual(viewModel.projectVaultSnapshot(for: song)?.transfer?.state, .copyingToArchiveStaging)
        XCTAssertEqual(viewModel.projectVaultPresentation(for: song)?.transferState, .copyingToArchiveStaging)

        // Unchanged poll is a no-op: no rebuild, no publish.
        XCTAssertFalse(viewModel.vaultObservation.applyPolledSnapshots([copying], songs: [song]))
        XCTAssertEqual(publications, 1, "an unchanged poll must not publish")

        let verifying = makeTransferSnapshot(song: song, recordID: recordID, state: .verifyingArchiveStaging)
        XCTAssertTrue(viewModel.vaultObservation.applyPolledSnapshots([verifying], songs: [song]))
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(viewModel.projectVaultSnapshot(for: song)?.transfer?.state, .verifyingArchiveStaging)
    }

    func testSilentRefreshPublishesOnlyOnHealthChange() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Silent Health Song")
        let observation = ArchiveVaultObservation()
        let settings = try harness.store.loadSettings()
        XCTAssertTrue(observation.refreshContext(settings: settings, songs: [song]))

        var publications = 0
        let cancellable = observation.objectWillChange.sink { _ in publications += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        // Health-only change (verification date rides health, not context).
        var healthOnly = settings
        healthOnly.vault.lastSuccessfulVerificationAt = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertTrue(observation.refreshContext(settings: healthOnly, songs: [song], notifyWhenChanged: false))
        XCTAssertEqual(publications, 1, "a silent health change must publish once")
        XCTAssertEqual(observation.health.lastSuccessfulVerificationAt, healthOnly.vault.lastSuccessfulVerificationAt)

        // Context/cards change without a health change stays silent.
        var contextOnly = healthOnly
        contextOnly.vault.keepLocalPins.pin(KeepLocalPins.Project(songIDs: [song.id]))
        XCTAssertTrue(observation.refreshContext(settings: contextOnly, songs: [song], notifyWhenChanged: false))
        XCTAssertEqual(publications, 1, "a silent context/cards change must not publish")

        // Cards-only change (same settings, different catalog) stays silent.
        let other = makeSong(in: harness.active, named: "Silent Cards Song")
        XCTAssertTrue(observation.refreshContext(settings: contextOnly, songs: [song, other], notifyWhenChanged: false))
        XCTAssertEqual(publications, 1, "a silent cards-only change must not publish")
    }

    func testNotifiedRefreshWithHealthAndCardsChangePublishesOnce() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Notified Health Song")
        let observation = ArchiveVaultObservation()
        let settings = try harness.store.loadSettings()
        XCTAssertTrue(observation.refreshContext(settings: settings, songs: [song]))

        var publications = 0
        let cancellable = observation.objectWillChange.sink { _ in publications += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        var both = settings
        both.vault.lastSuccessfulVerificationAt = Date(timeIntervalSince1970: 1_700_000_000)
        both.vault.keepLocalPins.pin(KeepLocalPins.Project(songIDs: [song.id]))
        XCTAssertTrue(observation.refreshContext(settings: both, songs: [song], notifyWhenChanged: true))
        XCTAssertEqual(publications, 1, "health plus cards must coalesce to one publish")
    }

    func testApplyPolledSnapshotsLeavesArchivedCountToFullRefresh() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Poll Count Song")
        let observation = ArchiveVaultObservation()
        let settings = try harness.store.loadSettings()
        observation.refreshContext(settings: settings, songs: [song])
        let resolver = try XCTUnwrap(observation.context?.generationReviewResolver)

        // Archived-only fixture: verified terminal transfer on the bound
        // generation path with no materialized Active source.
        let recordID = ProjectID()
        let transferID = UUID()
        let destination = resolver.archiveRootURL
            .appendingPathComponent("generations", isDirectory: true)
            .appendingPathComponent(recordID.description, isDirectory: true)
            .appendingPathComponent("generation-\(transferID.uuidString.lowercased())", isDirectory: true)
        let archivedRecord = ProjectRecord(id: recordID, canonicalTitle: song.effectiveDisplayTitle, locations: [])
        let archivedTransfer = VaultTransferRecord(
            id: transferID,
            projectID: recordID,
            sourceURL: song.folderPath,
            stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
            destinationURL: destination,
            state: .archiveVerified
        )
        let archived = ProjectVaultRuntimeSnapshot(record: archivedRecord, transfer: archivedTransfer)
        XCTAssertEqual(observation.archivedOnlySnapshots(from: [archived]).count, 1, "fixture must be archived-only")

        let polling = makeTransferSnapshot(song: song, recordID: ProjectID(), state: .copyingToArchiveStaging)
        XCTAssertEqual(observation.archivedOnlySnapshots(from: [polling]).count, 0)

        XCTAssertTrue(observation.stageSnapshots([archived]))
        XCTAssertEqual(observation.archivedCount, 1)

        var publications = 0
        let cancellable = observation.objectWillChange.sink { _ in publications += 1 }
        defer { withExtendedLifetime(cancellable) {} }

        XCTAssertTrue(observation.applyPolledSnapshots([polling], songs: [song]))
        XCTAssertEqual(observation.archivedCount, 1, "poll must leave the count to the full refresh")
        XCTAssertEqual(publications, 1, "poll must still publish once")
        XCTAssertEqual(observation.snapshots, [polling])
        XCTAssertEqual(observation.snapshot(for: song)?.transfer?.state, .copyingToArchiveStaging)

        XCTAssertTrue(observation.stageSnapshots([polling]))
        XCTAssertEqual(observation.archivedCount, 0, "full refresh with the same list updates the count")
    }

    // MARK: - Status gate

    /// During an archive transfer the song's folder is the transfer source, which
    /// the file-action block does not cover. Only `canMutateWorkflowStatus`
    /// refuses a status change then, so every status menu must use it.
    func testArchiveTransferInProgressRefusesStatusChangesThatTheFileBlockAllows() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.active, named: "Transfer Gate Song")
        runtime.setServed([makeTransferSnapshot(song: song, recordID: ProjectID(), state: .copyingToArchiveStaging)])
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        _ = await viewModel.refreshProjectVaultSnapshots()

        XCTAssertEqual(viewModel.projectVaultPresentation(for: song)?.state, .archiving)
        XCTAssertFalse(viewModel.blocksGenericProjectVaultFileActions(for: song), "the shorter rule would allow it")
        XCTAssertFalse(viewModel.canMutateWorkflowStatus(for: song))
    }

    /// A restored project keeps its linked archive (the live runtime links it
    /// whenever the project has no transfer), so the archive folder's card reads
    /// Active while the Vault still holds that folder. The card's menu, drag and
    /// VoiceOver actions must not offer the change the gate refuses.
    func testLinkedArchiveFolderCardReadsActiveButOffersNoStatusChange() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.archive, named: "Linked Archive Song")
        runtime.setServed([makeLinkedArchiveSnapshot(song: song, harness: harness)])
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        _ = await viewModel.refreshProjectVaultSnapshots()

        let card = try XCTUnwrap(viewModel.projectVaultPresentation(for: song))
        XCTAssertEqual(card.state, .active)
        XCTAssertTrue(card.blocksFileActions)
        XCTAssertFalse(card.allowsWorkflowMutation)
        XCTAssertFalse(viewModel.canMutateWorkflowStatus(for: song))
    }

    /// Each card offers a status change exactly when the gate accepts one.
    func testEveryCardOffersAStatusChangeExactlyWhenTheGateAcceptsIt() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let noRecord = makeSong(in: harness.active, named: "No Vault Record")
        let activeLocal = makeSong(in: harness.active, named: "Active Local")
        let keepLocal = makeSong(in: harness.active, named: "Keep Local")
        let copying = makeSong(in: harness.active, named: "Copying")
        let linkedArchive = makeSong(in: harness.archive, named: "Linked Archive")
        // The live runtime drops superseded transfers from its snapshots; the
        // observation still locks them if one arrives.
        let superseded = makeSong(in: harness.active, named: "Superseded")
        let supersededBy = makeSong(in: harness.active, named: "Superseded By")
        let paused = makeSong(in: harness.active, named: "Paused")
        let removalReview = makeSong(in: harness.active, named: "Removal Review")
        runtime.setServed([
            makeActiveTransferSnapshot(song: activeLocal, harness: harness, state: .activeLocal),
            makeActiveTransferSnapshot(song: keepLocal, harness: harness, state: .activeLocal, pinned: true),
            makeActiveTransferSnapshot(song: copying, harness: harness, state: .copyingToArchiveStaging),
            makeLinkedArchiveSnapshot(song: linkedArchive, harness: harness),
            makeActiveTransferSnapshot(song: superseded, harness: harness, state: .superseded),
            makeActiveTransferSnapshot(song: supersededBy, harness: harness, state: .activeLocal) {
                $0.supersededBy = UUID()
            },
            makeActiveTransferSnapshot(song: paused, harness: harness, state: .failedRecoverable) {
                $0.error = VaultTransferError(origin: .copyingToArchiveStaging, reason: .unknown, message: "paused")
            },
            makeActiveTransferSnapshot(song: removalReview, harness: harness, state: .recoveryRequired) {
                $0.error = VaultTransferError(origin: .removingActiveCopy, reason: .unknown, message: "interrupted")
            },
        ])
        let songs = [noRecord, activeLocal, keepLocal, copying, linkedArchive, superseded, supersededBy, paused, removalReview]
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: songs)
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        _ = await viewModel.refreshProjectVaultSnapshots()

        for song in songs {
            let card = try XCTUnwrap(viewModel.projectVaultPresentation(for: song), song.originalFolderName)
            XCTAssertEqual(card.allowsWorkflowMutation, viewModel.canMutateWorkflowStatus(for: song), song.originalFolderName)
        }
        XCTAssertEqual(
            songs.filter { viewModel.canMutateWorkflowStatus(for: $0) }.map(\.originalFolderName),
            ["No Vault Record", "Active Local", "Keep Local"]
        )
    }

    // MARK: - Catalog edits are projected

    /// A cached index that arrives after the Vault snapshots goes through the
    /// projection like every catalog write, so an archived project's old Active
    /// path does not come back from the cache (catalog plan, B1).
    func testCacheLoadAfterVaultSnapshotsIsProjected() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let archivedSong = makeSong(in: harness.active, named: "Archived From Cache")
        let keptSong = makeSong(in: harness.active, named: "Kept From Cache")
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [])
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        runtime.setServed([try archivedOnlySnapshot(of: archivedSong, in: viewModel)])
        _ = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertEqual(viewModel.archivedProjectCount, 1, "fixture must be archived-only")

        viewModel.applyCatalogEdit(.load([archivedSong, keptSong]))

        XCTAssertEqual(viewModel.scannedSongs.map(\.id), [keptSong.id], "the archived path leaves the baseline")
        XCTAssertEqual(viewModel.songs.map(\.id), [keptSong.id], "archived projects stay hidden by default")
    }

    /// The index persist writes the baseline, so a reprojection that changes the
    /// baseline persists it at once; one that changes nothing does not (B2).
    func testReprojectionThatChangesTheBaselinePersistsTheIndex() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let archivedSong = makeSong(in: harness.active, named: "Archived Later")
        let keptSong = makeSong(in: harness.active, named: "Kept Later")
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [])
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        viewModel.library.roots = [harness.active]
        viewModel.applyCatalogEdit(.load([archivedSong, keptSong]))
        let beforeArchive = viewModel.indexPersistTask

        runtime.setServed([try archivedOnlySnapshot(of: archivedSong, in: viewModel)])
        _ = await viewModel.refreshProjectVaultSnapshots()

        XCTAssertEqual(viewModel.scannedSongs.map(\.id), [keptSong.id])
        let afterArchive = try XCTUnwrap(viewModel.indexPersistTask, "a changed baseline schedules an index persist")
        XCTAssertNotEqual(afterArchive, beforeArchive)

        _ = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertEqual(viewModel.indexPersistTask, afterArchive, "an unchanged baseline persists nothing")
    }

    /// An archived-only snapshot for `song`: a verified transfer to a bound
    /// generation path, with no Active copy left.
    private func archivedOnlySnapshot(of song: Song, in viewModel: ArchiveBrowserViewModel) throws -> ProjectVaultRuntimeSnapshot {
        let resolver = try XCTUnwrap(viewModel.vaultObservation.context?.generationReviewResolver)
        let recordID = ProjectID()
        let transferID = UUID()
        return ProjectVaultRuntimeSnapshot(
            record: ProjectRecord(id: recordID, canonicalTitle: song.effectiveDisplayTitle, locations: []),
            transfer: VaultTransferRecord(
                id: transferID,
                projectID: recordID,
                sourceURL: song.folderPath,
                stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
                destinationURL: resolver.archiveRootURL
                    .appendingPathComponent("generations", isDirectory: true)
                    .appendingPathComponent(recordID.description, isDirectory: true)
                    .appendingPathComponent("generation-\(transferID.uuidString.lowercased())", isDirectory: true),
                state: .archiveVerified
            )
        )
    }

    // MARK: - Unavailable clear vs journal-failure preservation

    func testUnavailableClearsWhileJournalFailurePreserves() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.active, named: "Clear Vs Preserve")
        let recordID = ProjectID()
        runtime.setServed([makeTransferSnapshot(song: song, recordID: recordID, state: .copyingToArchiveStaging)])
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        // Settle init background recovery (empty serve) before seeding.
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }

        let initialRefresh = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertTrue(initialRefresh)
        XCTAssertEqual(viewModel.projectVaultSnapshots.count, 1)

        runtime.setMode(.unavailable)
        let unavailableRefresh = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertFalse(unavailableRefresh)
        XCTAssertTrue(viewModel.projectVaultSnapshots.isEmpty)
        XCTAssertEqual(viewModel.archivedProjectCount, 0)
        XCTAssertNil(viewModel.persistenceWarningMessage, "unavailable runtime clears fail-closed with no warning")

        runtime.setMode(.serve)
        runtime.setServed([makeTransferSnapshot(song: song, recordID: recordID, state: .copyingToArchiveStaging)])
        let restoredRefresh = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertTrue(restoredRefresh)
        XCTAssertEqual(viewModel.projectVaultSnapshots.count, 1)

        runtime.setMode(.journalFailure)
        let failedRefresh = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertFalse(failedRefresh)
        XCTAssertEqual(viewModel.projectVaultSnapshots.count, 1, "an unreadable journal must preserve the current presentation")
        XCTAssertEqual(viewModel.footer.warning, .projectVaultUnreadable(recordsOnly: false))
    }

    /// The upload-wait footer message clears once no transfer waits for upload,
    /// and only while it is still the message on show.
    func testRefreshWithdrawsTheUploadWaitMessageOnlyWhenNoUploadIsPending() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.active, named: "Upload Wait")
        let recordID = ProjectID()
        var transfer = VaultTransferRecord(
            projectID: recordID,
            sourceURL: song.folderPath,
            stagingURL: song.folderPath.appendingPathComponent(".nmh-test-staging"),
            destinationURL: URL(fileURLWithPath: "/tmp/nmh-observation-archive/\(recordID.description)"),
            state: .awaitingProviderDurability
        )
        transfer.nextRetryAt = Date().addingTimeInterval(60)
        let waiting = ProjectVaultRuntimeSnapshot(
            record: ProjectRecord(id: recordID, canonicalTitle: song.effectiveDisplayTitle, locations: []),
            transfer: transfer
        )
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        let uploadWait = ProjectVaultActivityExplanation.transfer(.awaitingProviderDurability)

        runtime.setServed([waiting])
        viewModel.setProjectVaultStatusMessage(uploadWait)
        _ = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertEqual(viewModel.statusBaseMessage, uploadWait, "an upload still pending keeps the message")

        runtime.setServed([])
        viewModel.setProjectVaultStatusMessage("Archived “Upload Wait”.")
        _ = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertEqual(viewModel.statusBaseMessage, "Archived “Upload Wait”.", "another Vault message stays")

        viewModel.setProjectVaultStatusMessage(uploadWait)
        _ = await viewModel.refreshProjectVaultSnapshots()
        XCTAssertNil(viewModel.statusBaseMessage)
        viewModel.setBackgroundStatusMessage("Scanned the archive.")
        XCTAssertNil(viewModel.statusBaseMessage, "the Project Vault keeps the footer after the withdraw")
    }

    func testRootChangeClearsListIndexAndCount() throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let song = makeSong(in: harness.active, named: "Root Clear")
        let observation = ArchiveVaultObservation()
        let settings = try harness.store.loadSettings()
        observation.refreshContext(settings: settings, songs: [song])
        XCTAssertTrue(observation.stageSnapshots([makeTransferSnapshot(song: song, recordID: ProjectID(), state: .copyingToArchiveStaging)]))
        XCTAssertFalse(observation.snapshotsByPath.isEmpty)

        observation.clearForRootChange(notifyWhenChanged: false)
        XCTAssertTrue(observation.snapshots.isEmpty)
        XCTAssertTrue(observation.snapshotsByPath.isEmpty)
        XCTAssertEqual(observation.archivedCount, 0)
    }

    // MARK: - Recovery timer: dedupe, busy, cancel, backoff, deinit

    func testRecoveryDedupesUnchangedDeadline() async throws {
        let observation = ArchiveVaultObservation()
        var recoveries = 0
        var didRecover = 0
        let recovered = TestEvent()
        let due = Date().addingTimeInterval(0.2)
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: due,
            recover: { recoveries += 1 },
            didRecover: {
                didRecover += 1
                recovered.signal()
            }
        )
        XCTAssertNotNil(observation.recoveryDeadline)
        // Same deadline: deduped, existing timer kept.
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: due,
            recover: { recoveries += 1 },
            didRecover: { didRecover += 1 }
        )
        try await recovered.wait("the recovery at the deadline")
        XCTAssertEqual(didRecover, 1)
        XCTAssertNil(observation.recoveryDeadline)
        XCTAssertEqual(recoveries, 1)
    }

    func testRecoveryBusyAtScheduleKeepsNoTimerAndBusyAtFireSkipsRecover() async throws {
        let observation = ArchiveVaultObservation()
        var recoveries = 0
        observation.scheduleRecovery(
            isBusy: { true },
            dueDate: Date().addingTimeInterval(0.1),
            recover: { recoveries += 1 },
            didRecover: {}
        )
        XCTAssertNil(observation.recoveryDeadline, "busy at schedule keeps no new timer")

        final class BusyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _busy = false
            var isBusy: Bool { lock.withLock { _busy } }
            func setBusy(_ value: Bool) { lock.withLock { _busy = value } }
        }
        let box = BusyBox()
        // Asked once at schedule time and once when the timer fires.
        let busyChecks = TestEvent()
        observation.scheduleRecovery(
            isBusy: {
                busyChecks.signal()
                return box.isBusy
            },
            dueDate: Date().addingTimeInterval(0.1),
            recover: { recoveries += 1 },
            didRecover: {}
        )
        XCTAssertNotNil(observation.recoveryDeadline)
        box.setBusy(true)
        // The fired timer clears its deadline in the same main-actor turn as the check.
        try await busyChecks.wait("the busy check when the timer fires", times: 2)
        XCTAssertNil(observation.recoveryDeadline)
        XCTAssertEqual(recoveries, 0, "busy at fire clears without recovering")
    }

    func testRecoveryCancellationPreventsFire() async throws {
        let observation = ArchiveVaultObservation()
        var recoveries = 0
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: Date().addingTimeInterval(0.2),
            recover: { recoveries += 1 },
            didRecover: {}
        )
        XCTAssertNotNil(observation.recoveryDeadline)
        let timer = try XCTUnwrap(observation.recoveryTask)
        observation.cancelRecovery()
        XCTAssertNil(observation.recoveryDeadline)
        // The cancelled timer ends without firing, so zero recoveries proves the cancel landed.
        await timer.value
        XCTAssertEqual(recoveries, 0)
    }

    func testRecoveryBackoffWithoutLongSleepAndPastDueFiresPromptly() async throws {
        // The timer's sleep returns at once for a due deadline and holds any later one, so the
        // test reads how long the backed-off timer would wait, with no real time.
        let timerWaits = RecordingTimerSleep()
        let observation = ArchiveVaultObservation(sleep: timerWaits.sleep)
        var recoveries = 0
        let recovered = TestEvent()
        // Past-due with no prior attempt fires promptly.
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: Date().addingTimeInterval(-5),
            recover: {
                recoveries += 1
                recovered.signal()
            },
            didRecover: {}
        )
        try await recovered.wait("the past-due recovery")
        XCTAssertEqual(recoveries, 1)
        XCTAssertNotNil(observation.lastRecoveryAttemptAt)

        // Same overdue record now backs off ~30s instead of spinning.
        var secondRecoveries = 0
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: Date().addingTimeInterval(-5),
            recover: { secondRecoveries += 1 },
            didRecover: {}
        )
        let deadline = try XCTUnwrap(observation.recoveryDeadline)
        XCTAssertGreaterThan(deadline.timeIntervalSinceNow, 20, "overdue record must back off locally")
        // The backed-off timer sleeps until that deadline before it may recover.
        try await timerWaits.held.wait("the backed-off timer's sleep")
        let backoff = try XCTUnwrap(timerWaits.heldDurations.last)
        XCTAssertGreaterThan(backoff, .seconds(20), "the timer must not fire before the backed-off deadline")
        XCTAssertEqual(secondRecoveries, 0)
        let timer = try XCTUnwrap(observation.recoveryTask)
        observation.cancelRecovery()
        try await waitFor("the cancelled backed-off timer", timer)
        XCTAssertEqual(secondRecoveries, 0)
    }

    func testFutureDeadlineFiresOnceOnFreshOwner() async throws {
        // Independent future-timer assertion on a fresh owner: the backoff
        // anchor above is deliberately ~30s, so reusing that owner here would
        // push this deadline out and time out.
        let observation = ArchiveVaultObservation()
        var futureRecoveries = 0
        let recovered = TestEvent()
        observation.scheduleRecovery(
            isBusy: { false },
            dueDate: Date().addingTimeInterval(0.15),
            recover: {
                futureRecoveries += 1
                recovered.signal()
            },
            didRecover: {}
        )
        try await recovered.wait("the recovery at the future deadline")
        XCTAssertEqual(futureRecoveries, 1)
    }

    func testObservationDeinitCancelsPendingRecovery() async throws {
        var recoveries = 0
        var observation: ArchiveVaultObservation? = ArchiveVaultObservation()
        observation?.scheduleRecovery(
            isBusy: { false },
            dueDate: Date().addingTimeInterval(0.25),
            recover: { recoveries += 1 },
            didRecover: {}
        )
        XCTAssertNotNil(observation?.recoveryDeadline)
        let timer = try XCTUnwrap(observation?.recoveryTask)
        observation = nil
        // The timer cancelled in `deinit` ends without firing.
        await timer.value
        XCTAssertTrue(timer.isCancelled, "deinit must cancel the pending timer")
        XCTAssertEqual(recoveries, 0, "deinit must cancel the pending timer")
    }

    func testBusyViewModelSkipsDueDateFetch() async throws {
        let harness = try makeHarness()
        defer { harness.cleanup() }
        let runtime = ObservationTestRuntime()
        let song = makeSong(in: harness.active, named: "Busy Song")
        let viewModel = makeViewModel(harness: harness, runtime: runtime, songs: [song])
        // Settle init background recovery (nil due date) before the busy check.
        try await waitUntil("the launch recovery", onEachOf: runtime.dueDateRead) {
            runtime.snapshotsCalls >= 1 && runtime.dueCalls >= 1
        }
        viewModel.vaultObservation.cancelRecovery()
        runtime.dueDate = Date().addingTimeInterval(60)

        viewModel.vaultOperations.enqueue(
            songID: song.id,
            projectKey: song.id,
            songName: song.effectiveDisplayTitle,
            label: "Archive",
            startMessage: "Busy",
            rootIDs: viewModel.vaultQueueRootIDs,
            trigger: .manual
        ) { return true }
        XCTAssertFalse(viewModel.projectVaultBusySongIDs.isEmpty)

        let callsBefore = runtime.dueCalls
        await viewModel.scheduleProjectVaultRecovery()
        XCTAssertEqual(runtime.dueCalls, callsBefore, "busy view model must not fetch a due date")
        XCTAssertNil(viewModel.projectVaultRecoveryDeadline)
    }
}

/// The recovery timer's sleep for a test: a wait of zero returns at once, a longer one is
/// recorded and held until its task is cancelled, so no real time passes.
private final class RecordingTimerSleep: Sendable {
    let held = TestEvent()
    private let durations = OSAllocatedUnfairLock(initialState: [Duration]())

    var heldDurations: [Duration] { durations.withLock { $0 } }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [held, durations] duration in
            guard duration > .zero else { return }
            durations.withLock { $0.append(duration) }
            held.signal()
            try await runUntilCancelled()
        }
    }
}
