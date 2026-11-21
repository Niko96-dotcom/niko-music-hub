import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import HubTestSupport
import NikoMusicCore
import XCTest

/// Focused owner-boundary tests for `ArchiveMetadataController`.
///
/// The broader corruption suite (`SongMetadataRepairTests`,
/// `ArchiveLibraryStoreTests` corrupt cases) and the native undo wiring
/// suite (`ArchiveWorkflowUndoWiringTests`) already cover the store backstop
/// and the window stacks; these tests supplement only the owner boundary:
/// single-commit normalization, late-corruption refusal, ordinary-failure
/// visibility, Done revoke, fail-closed peer loss, and serialized delayed
/// index persistence across a root reset. Deterministic gates only; no long
/// sleeps.
@MainActor
final class ArchiveMetadataEditingOwnerTests: XCTestCase {
    // MARK: - Harness

    /// The controller holds its peers weakly; each test keeps its boxes alive here.
    private var retainedBoxes: [OwnerHostBox] = []

    /// Fake library and Vault peer of the controller. The controller holds it
    /// weakly, so each test retains its box; the vanished-peer test drops it.
    @MainActor
    private final class OwnerHostBox: ArchiveMetadataLibrary, ArchiveMetadataVaultGates {
        var songs: [Song] = []
        var scanned: [Song] = []
        var collaborators: [Collaborator] = []
        var roots: [URL] = []
        var generation: UInt64 = 0
        var scanDate: Date? = Date(timeIntervalSince1970: 1_700_000_000)
        var blockedIDs: Set<String> = []
        var mutableIDs: Set<String>?
        var archiveableIDs: Set<String> = []
        var requestedDone: [String] = []
        var revoked: [String] = []
        var replaced: [Song] = []
        var warnings: [String] = []
        var statuses: [String] = []
        var vaultStatuses: [String] = []

        var scannedSongs: [Song] { scanned }
        var rootGeneration: UInt64 { generation }
        var lastScanDate: Date? { scanDate }
        func replaceEditedSong(_ song: Song) { replaced.append(song) }
        func refreshSongDetailsWarning(_ warning: String?) {}
        func recordPersistenceWarning(_ warning: String) { warnings.append(warning) }
        func setStatusMessage(_ message: String?) { if let message { statuses.append(message) } }
        func setProjectVaultStatusMessage(_ message: String?) { if let message { vaultStatuses.append(message) } }
        func blocksGenericProjectVaultFileActions(for song: Song) -> Bool { blockedIDs.contains(song.id) }
        func canMutateWorkflowStatus(for song: Song) -> Bool { mutableIDs?.contains(song.id) ?? true }
        func canArchiveInProjectVault(_ song: Song) -> Bool { archiveableIDs.contains(song.id) }
        func requestWorkflowDoneArchive(for song: Song) { requestedDone.append(song.id) }
        func revokeBoundDoneWork(for songID: String) { revoked.append(songID) }
    }

    private final class OwnerFakeMetadataStore: SongUserMetadataStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String: SongUserMetadata] = [:]
        private var upsertAllCalls = 0
        var failUpsertAll: Error?

        var upsertAllCount: Int { lock.withLock { upsertAllCalls } }
        var saved: [String: SongUserMetadata] { lock.withLock { stored } }

        func loadAll() throws -> [String: SongUserMetadata] { lock.withLock { stored } }
        func upsert(_ metadata: SongUserMetadata) throws {
            try upsertAll([metadata])
        }

        func upsertAll(_ metadata: [SongUserMetadata]) throws {
            if let failUpsertAll { throw failUpsertAll }
            lock.withLock {
                upsertAllCalls += 1
                for item in metadata { stored[item.songID] = item }
            }
        }
    }

    private enum OwnerTestError: Error {
        case forced
    }

    private final class HeldFirstWriteIndexStore: ArchiveIndexStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var saveCalls = 0
        private var saved: [ArchiveIndexSnapshot] = []
        let gate = DispatchSemaphore(value: 0)
        /// Signalled when the first save starts and is held at `gate`.
        let firstWriteEntered = TestEvent()

        var saveCallCount: Int { lock.withLock { saveCalls } }
        var savedSnapshots: [ArchiveIndexSnapshot] { lock.withLock { saved } }

        func loadLatest() throws -> ArchiveIndexSnapshot? { nil }

        func save(_ snapshot: ArchiveIndexSnapshot) throws {
            let isFirst = lock.withLock { () -> Bool in
                saveCalls += 1
                return saveCalls == 1
            }
            if isFirst {
                firstWriteEntered.signal()
                gate.wait()
            }
            lock.withLock { saved.append(snapshot) }
        }

        func clear() throws {}
    }

    private final class RecordingIndexStore: ArchiveIndexStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var saved: [ArchiveIndexSnapshot] = []

        var savedSnapshots: [ArchiveIndexSnapshot] { lock.withLock { saved } }

        func loadLatest() throws -> ArchiveIndexSnapshot? { nil }

        func save(_ snapshot: ArchiveIndexSnapshot) throws {
            lock.withLock { saved.append(snapshot) }
        }

        func clear() throws {}
    }

    private func makeSong(in root: URL, named name: String, workflow: ProjectWorkflowStatus? = nil) -> Song {
        Song(
            folderPath: root.appendingPathComponent(name, isDirectory: true),
            originalFolderName: name,
            displayTitle: name,
            workflowStatus: workflow
        )
    }

    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-metadata-owner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeCoordinator(
        metadataStore: any SongUserMetadataStoring,
        indexStore: (any ArchiveIndexStoring)? = nil,
        box: OwnerHostBox
    ) -> ArchiveMetadataController {
        let catalog = ArchiveCatalogCoordinator(
            archiveIndexStore: indexStore,
            songMetadataStore: metadataStore,
            collaboratorStore: nil,
            diagnostics: CapturingDiagnostics()
        )
        retainedBoxes.append(box)
        return ArchiveMetadataController(catalog: catalog, library: box, vault: box)
    }

    // MARK: - Single-commit normalization

    func testApplySongNotesNormalizesOncePreservingUnrelatedStatus() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Notes Song", workflow: .prod)
        let store = OwnerFakeMetadataStore()
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        _ = coordinator.applySongNotes(
            for: song,
            virtualTitle: "  New Title  ",
            aliasesText: " a1 , ,a2 ",
            appNote: "  New note  "
        )

        XCTAssertEqual(store.upsertAllCount, 1, "three-field edit must persist once")
        let stored = try XCTUnwrap(store.saved[song.id])
        XCTAssertEqual(stored.virtualTitle, "New Title")
        XCTAssertEqual(stored.aliases, ["a1", "a2"])
        XCTAssertEqual(stored.appNote, "New note")
        XCTAssertEqual(stored.workflowStatus, .prod, "unrelated stored fields survive the combined merge")
        let replaced = try XCTUnwrap(box.replaced.last)
        XCTAssertEqual(replaced.virtualTitle, "New Title")
        XCTAssertEqual(replaced.aliases, ["a1", "a2"])
        XCTAssertEqual(replaced.appNote, "New note")
    }

    // MARK: - Late corruption refuses write and in-memory replacement

    func testLateCorruptionRefusesWriteAndInMemoryReplacement() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Race Song")
        let store = OwnerFakeMetadataStore()
        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        coordinator.updateVirtualTitle(for: song, title: "Visible Edit")

        XCTAssertTrue(box.replaced.isEmpty, "corruption refusal must not replace in-memory state")
        XCTAssertNil(store.saved[song.id], "corruption refusal must not write the store")
        XCTAssertTrue(
            box.warnings.joined(separator: " ").contains("Race Song"),
            "refusal warning must name the song, got: \(box.warnings)"
        )
        coordinator.syncRepairState()
        XCTAssertEqual(coordinator.repairSongIDs, [song.id])
    }

    // MARK: - Ordinary failure keeps the visible edit plus a warning

    func testOrdinaryPersistenceFailureKeepsVisibleEditAndWarning() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Flaky Song")
        let store = OwnerFakeMetadataStore()
        store.failUpsertAll = OwnerTestError.forced
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        coordinator.updateVirtualTitle(for: song, title: "Visible Edit")

        let edited = try XCTUnwrap(box.replaced.last, "ordinary failure keeps the visible edit")
        XCTAssertEqual(edited.virtualTitle, "Visible Edit")
        XCTAssertTrue(
            box.warnings.joined(separator: " ").contains("could not be saved"),
            "ordinary failure must warn, got: \(box.warnings)"
        )
    }

    // MARK: - Leaving Done revokes once

    func testLeavingDoneInvokesRevokeOnce() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Done Song", workflow: .done)
        let store = OwnerFakeMetadataStore()
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(box.revoked, [song.id], "leaving Done must revoke exactly once")
        XCTAssertEqual(box.replaced.last?.workflowStatus, .prod)
    }

    // MARK: - Refused status change registers no Undo

    private func makeStatusHarness(
        song: Song,
        root: URL,
        store: OwnerFakeMetadataStore
    ) -> (coordinator: ArchiveMetadataController, box: OwnerHostBox, undo: UndoManager) {
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, box: box)
        let undo = UndoManager()
        coordinator.bindInjectedUndoManager(undo)
        return (coordinator, box, undo)
    }

    /// A drop places the song: status and place save together, one Undo step
    /// puts both back, an unchanged status without a place changes nothing,
    /// and a status change from a menu clears the place.
    func testBoardPlacementSavesWithTheStatusAndUndoesInOneStep() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Placed Song", workflow: .prod)
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)

        coordinator.updateWorkflowStatus(for: song, status: .prod, boardPosition: 12.5)
        XCTAssertEqual(store.saved[song.id]?.workflowStatus, .prod)
        XCTAssertEqual(store.saved[song.id]?.boardPosition, 12.5)
        let placed = try XCTUnwrap(box.replaced.last)
        XCTAssertEqual(placed.boardPosition, 12.5)
        XCTAssertEqual(undo.undoActionName, "Move Song")
        box.songs = [placed]

        undo.undo()
        let restored = try XCTUnwrap(box.replaced.last)
        XCTAssertEqual(restored.workflowStatus, .prod)
        XCTAssertNil(restored.boardPosition)
        box.songs = [restored]

        let saves = box.replaced.count
        coordinator.updateWorkflowStatus(for: restored, status: .prod)
        XCTAssertEqual(box.replaced.count, saves, "same status, no place: nothing to save")

        coordinator.updateWorkflowStatus(for: restored, status: .song, boardPosition: 3)
        box.songs = [try XCTUnwrap(box.replaced.last)]
        coordinator.updateWorkflowStatus(for: try XCTUnwrap(box.replaced.last), status: .sessionProd)
        XCTAssertEqual(box.replaced.last?.workflowStatus, .sessionProd)
        XCTAssertNil(box.replaced.last?.boardPosition, "a menu move lets the song sort by recent work")
    }

    func testRefusedStatusChangeRegistersNoUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Refused Song")
        let store = OwnerFakeMetadataStore()
        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertTrue(box.replaced.isEmpty, "a refused commit must not change the visible status")
        XCTAssertNil(store.saved[song.id])
        XCTAssertFalse(undo.canUndo, "no Undo for a change that never happened")
        XCTAssertTrue(box.revoked.isEmpty, "not leaving Done, nothing to revoke")
    }

    func testVaultBlockedStatusChangeRegistersNoUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Blocked Status Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)
        box.blockedIDs = [song.id]

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(store.upsertAllCount, 0)
        XCTAssertTrue(box.replaced.isEmpty)
        XCTAssertFalse(undo.canUndo)
    }

    func testRefusedStatusChangeLeavingDoneStillRevokesDoneWorkWithoutUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Done Refused Song", workflow: .done)
        let store = OwnerFakeMetadataStore()
        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(box.revoked, [song.id], "cancelling pending Done archive work is the fail-safe direction")
        XCTAssertTrue(box.replaced.isEmpty)
        XCTAssertFalse(undo.canUndo)
    }

    func testHealthyStatusChangeStillRegistersUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Healthy Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(box.replaced.last?.workflowStatus, .prod)
        XCTAssertTrue(undo.canUndo)
        XCTAssertEqual(undo.undoActionName, "Change Workflow Status")
    }

    func testRefusedUndoOfStatusChangeRegistersNoRedo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Undo Refused Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)
        coordinator.updateWorkflowStatus(for: song, status: .prod)
        let changed = try XCTUnwrap(box.replaced.last)
        XCTAssertEqual(changed.workflowStatus, .prod)
        box.songs = [changed]
        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])

        undo.undo()

        XCTAssertEqual(box.replaced.count, 1, "a refused Undo must not change the visible status")
        XCTAssertFalse(undo.canRedo, "no Redo for an Undo that restored nothing")
        XCTAssertTrue(box.vaultStatuses.isEmpty, "nothing was restored, so nothing to report")
    }

    func testHealthyUndoOfStatusChangeRegistersRedo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Undo Healthy Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)
        coordinator.updateWorkflowStatus(for: song, status: .prod)
        box.songs = [try XCTUnwrap(box.replaced.last)]

        undo.undo()

        XCTAssertNil(box.replaced.last?.workflowStatus, "Undo restored the earlier status")
        XCTAssertTrue(undo.canRedo)
    }

    func testUndoOfPausedDoneReplacesStaleVaultStatusWithoutQueuedWork() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Paused Done", workflow: .done)
        try FileManager.default.createDirectory(at: song.folderPath, withIntermediateDirectories: true)
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: OwnerFakeMetadataStore())
        box.vaultStatuses = ["Marked Done. Archiving is paused."]
        coordinator.registerWorkflowStatusUndo(songID: song.id, previousStatus: .prod, previousPosition: nil, actionName: "Mark Done")

        undo.undo()

        XCTAssertEqual(box.replaced.last?.workflowStatus, .prod)
        XCTAssertEqual(box.revoked, [song.id])
        XCTAssertEqual(box.vaultStatuses.last, "Undo restored the workflow status.")
        XCTAssertTrue(undo.canRedo)
    }

    // MARK: - Notes Undo registers with the commit

    func testNoteCommitRegistersOneUndoThatRestoresTheOldValue() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Notes Undo Song")
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: OwnerFakeMetadataStore())

        XCTAssertEqual(coordinator.commitVirtualTitle(for: song, title: "New Title"), .saved)
        XCTAssertEqual(undo.undoActionName, "Edit Song Notes")
        let changed = try XCTUnwrap(box.replaced.last)
        XCTAssertEqual(changed.virtualTitle, "New Title")
        box.songs = [changed]

        undo.undo()
        XCTAssertEqual(box.replaced.last?.virtualTitle, song.virtualTitle, "Undo restores the title held before")
        XCTAssertFalse(undo.canUndo, "one edit, one Undo")
        box.songs = [try XCTUnwrap(box.replaced.last)]

        XCTAssertTrue(undo.canRedo)
        undo.redo()
        XCTAssertEqual(box.replaced.last?.virtualTitle, "New Title")
    }

    func testRefusedOrUnchangedNoteCommitRegistersNoUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Notes No Undo Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, _, undo) = makeStatusHarness(song: song, root: root, store: store)

        XCTAssertNotEqual(coordinator.commitAppNote(for: song, note: song.appNote ?? ""), .refused)
        XCTAssertFalse(undo.canUndo, "nothing changed, nothing to undo")

        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])
        XCTAssertEqual(coordinator.commitAppNote(for: song, note: "Refused note"), .refused)
        XCTAssertFalse(undo.canUndo, "a refused save stored nothing")
    }

    func testDraftFlushRegistersTheNotesUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Notes Flush Song")
        let (coordinator, _, undo) = makeStatusHarness(song: song, root: root, store: OwnerFakeMetadataStore())

        coordinator.flushMetadataDrafts(songID: song.id, virtualTitle: "Flushed", aliases: "one, two", appNote: "Note")

        XCTAssertEqual(undo.undoActionName, "Edit Song Notes")
    }

    func testRefusedUndoOfNotesEditRegistersNoRedo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Notes Undo Refused Song")
        let store = OwnerFakeMetadataStore()
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)
        let outcome = coordinator.applySongNotes(
            for: song,
            virtualTitle: "New Title",
            aliasesText: "",
            appNote: "New note"
        )
        XCTAssertEqual(outcome, .saved)
        let changed = try XCTUnwrap(box.replaced.last)
        box.songs = [changed]
        store.failUpsertAll = SongUserMetadataCorruptRowError(songIDs: [song.id])

        undo.undo()

        XCTAssertEqual(box.replaced.count, 1, "a refused Undo must not change the visible notes")
        XCTAssertFalse(undo.canRedo, "no Redo for an Undo that restored nothing")
    }

    func testStatusChangeSavedWithWarningStillRegistersUndo() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Warned Song")
        let store = OwnerFakeMetadataStore()
        store.failUpsertAll = OwnerTestError.forced
        let (coordinator, box, undo) = makeStatusHarness(song: song, root: root, store: store)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(box.replaced.last?.workflowStatus, .prod, "the visible change happened")
        XCTAssertEqual(undo.undoActionName, "Change Workflow Status")
    }

    // MARK: - Fail-closed gates and vanished peers

    func testVaultBlockedGateRefusesEdit() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Blocked Song")
        let store = OwnerFakeMetadataStore()
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        box.blockedIDs = [song.id]
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        coordinator.updateAppNote(for: song, note: "blocked edit")

        XCTAssertEqual(store.upsertAllCount, 0)
        XCTAssertTrue(box.replaced.isEmpty)
    }

    func testCannotMutateStatusRefusesStatusChange() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Frozen Song")
        let store = OwnerFakeMetadataStore()
        let box = OwnerHostBox()
        box.songs = [song]
        box.scanned = [song]
        box.roots = [root]
        box.generation = 1
        box.mutableIDs = []
        let coordinator = makeCoordinator(metadataStore: store, box: box)

        coordinator.updateWorkflowStatus(for: song, status: .prod)

        XCTAssertEqual(store.upsertAllCount, 0)
        XCTAssertTrue(box.replaced.isEmpty)
        XCTAssertTrue(box.revoked.isEmpty)
    }

    func testVanishedPeersCommandsNoOp() throws {
        let root = try makeTempRoot()
        let song = makeSong(in: root, named: "Gone Song")
        let store = OwnerFakeMetadataStore()
        var box: OwnerHostBox? = OwnerHostBox()
        box?.songs = [song]
        box?.scanned = [song]
        box?.roots = [root]
        box?.generation = 1
        weak let weakBox = box
        let coordinator = ArchiveMetadataController(
            catalog: ArchiveCatalogCoordinator(
                archiveIndexStore: nil,
                songMetadataStore: store,
                collaboratorStore: nil,
                diagnostics: CapturingDiagnostics()
            ),
            library: box,
            vault: box
        )
        box = nil
        XCTAssertNil(weakBox, "test precondition: peer box released")

        coordinator.updateAppNote(for: song, note: "late edit")
        coordinator.updateWorkflowStatus(for: song, status: .prod)
        coordinator.scheduleIndexPersist(afterNanoseconds: 0)

        XCTAssertEqual(store.upsertAllCount, 0)
        XCTAssertNil(coordinator.indexPersistTask, "missing generation must not schedule")
    }

    // MARK: - Serialized delayed persistence across a root reset

    func testRootResetSerializesBehindHeldOlderWrite() async throws {
        let root = try makeTempRoot()
        let oldSong = makeSong(in: root, named: "Old Song")
        let newSong = makeSong(in: root, named: "New Song")
        let store = OwnerFakeMetadataStore()
        let indexStore = HeldFirstWriteIndexStore()
        defer { indexStore.gate.signal() }
        let box = OwnerHostBox()
        box.songs = [oldSong]
        box.scanned = [oldSong]
        box.roots = [root]
        box.generation = 1
        let coordinator = makeCoordinator(metadataStore: store, indexStore: indexStore, box: box)

        // Old write enters the detached save and holds it.
        coordinator.scheduleIndexPersist(afterNanoseconds: 0)
        try await indexStore.firstWriteEntered.wait("the old write held in the store")
        let first = coordinator.indexPersistTask
        XCTAssertNotNil(first)
        XCTAssertTrue(indexStore.savedSnapshots.isEmpty)

        // Roots/generation change plus a root reset: cancel retains the held
        // predecessor, and the new schedule must wait behind it.
        box.generation = 2
        box.songs = [newSong]
        box.scanned = [newSong]
        coordinator.clearForRootChange()
        coordinator.scheduleIndexPersist(afterNanoseconds: 0)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(
            indexStore.savedSnapshots.isEmpty,
            "newer snapshot must never land before the held older write"
        )

        indexStore.gate.signal()
        _ = await first?.value
        _ = await coordinator.indexPersistTask?.value

        XCTAssertEqual(indexStore.savedSnapshots.count, 2)
        XCTAssertEqual(indexStore.savedSnapshots.first?.songs.map(\.id), [oldSong.id])
        XCTAssertEqual(
            indexStore.savedSnapshots.last?.songs.map(\.id),
            [newSong.id],
            "final stored snapshot must be the new generation"
        )
    }

    func testPendingGenerationMismatchDropsAndLatestSongsWin() async throws {
        let root = try makeTempRoot()
        let songA = makeSong(in: root, named: "Song A")
        let songB = makeSong(in: root, named: "Song B")
        let store = OwnerFakeMetadataStore()
        let indexStore = RecordingIndexStore()
        let box = OwnerHostBox()
        box.songs = [songA]
        box.scanned = [songA]
        box.roots = [root]
        box.generation = 7
        let coordinator = makeCoordinator(metadataStore: store, indexStore: indexStore, box: box)

        // Generation moves before the pending write fires: dropped.
        coordinator.scheduleIndexPersist(afterNanoseconds: 100_000_000)
        box.generation = 8
        _ = await coordinator.indexPersistTask?.value
        XCTAssertTrue(indexStore.savedSnapshots.isEmpty, "stale generation must be dropped")

        // Same generation, fresher songs before fire: latest wins.
        coordinator.scheduleIndexPersist(afterNanoseconds: 100_000_000)
        box.scanned = [songB]
        box.songs = [songB]
        _ = await coordinator.indexPersistTask?.value
        XCTAssertEqual(indexStore.savedSnapshots.last?.songs.map(\.id), [songB.id])
    }
}
