import CoreTestSupport
import HubTestSupport
@testable import NikoMusicHubKit
import Foundation
import NikoMusicCore
import XCTest

/// A file change reads the details of all songs again while the person can go on editing. An edit saved after
/// that read and before the result is applied must stay on screen: the next edit of the song writes every
/// field, so an old value on screen would overwrite the saved one.
@MainActor
final class ArchiveEditDuringRescanTests: XCTestCase {
    func testEditSavedAfterTheRescanReadTheDetailsIsNotLost() async throws {
        let (model, watcher, store, song) = try await makeModel()
        store.afterNextLoad {
            model.metadata.updateAppNote(for: model.songs[0], note: "written during the rescan")
        }
        try await rescan(model, watcher: watcher, song: song)

        XCTAssertEqual(model.songs[0].projectVersions.count, 2, "the rescan was applied")
        XCTAssertEqual(model.songs[0].appNote, "written during the rescan")

        model.metadata.updateVirtualTitle(for: model.songs[0], title: "Later title")
        let saved = try XCTUnwrap(store.loadAll()[model.songs[0].id])
        XCTAssertEqual(saved.appNote, "written during the rescan", "the next edit must not write the old note back")
        XCTAssertEqual(saved.virtualTitle, "Later title")
    }

    /// Taking a manual choice back picks the version again on screen; the stored details name no version then.
    func testManualChoiceTakenBackAfterARescanOfAnotherSongReadTheDetailsStaysTakenBack() async throws {
        try await assertManualChoiceStaysTakenBack { store, _, takeBack in store.afterNextLoad(takeBack) }
    }

    func testManualChoiceTakenBackWhileFoldersOfAnotherSongAreScannedStaysTakenBack() async throws {
        try await assertManualChoiceStaysTakenBack { _, scanStart, takeBack in scanStart.action = takeBack }
    }

    private func assertManualChoiceStaysTakenBack(
        during schedule: (EditDuringLoadStore, ScanStart, @escaping @MainActor @Sendable () -> Void) -> Void
    ) async throws {
        let scanStart = ScanStart()
        let (model, watcher, store, song) = try await makeModel(scanStart: scanStart)
        try await rescan(model, watcher: watcher, song: song)
        let other = song.deletingLastPathComponent().appendingPathComponent("Song B", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: other.appendingPathComponent("Song B.cpr"))
        watcher.simulateFilesystemChange(paths: [other])
        try await model.waitForQueuedScanDrains()

        func songA() throws -> Song { try XCTUnwrap(model.songs.first { $0.originalFolderName == "Song A" }) }
        let automatic = try XCTUnwrap(songA().effectiveLatestProject)
        let manual = try XCTUnwrap(songA().projectVersions.first { $0.id != automatic.id })
        try model.setManualMainCPR(for: songA(), versionID: manual.id)
        XCTAssertEqual(try songA().effectiveLatestProject?.id, manual.id)

        var takenBack = false
        schedule(store, scanStart) {
            guard let song = try? songA() else { return }
            model.revertCPRToAuto(for: song)
            takenBack = true
        }
        let saved = other.appendingPathComponent("Song B-02.cpr")
        try Data("fixture".utf8).write(to: saved)
        watcher.simulateFilesystemChange(paths: [saved])
        try await model.waitForQueuedScanDrains()

        XCTAssertEqual(model.songs.first { $0.originalFolderName == "Song B" }?.projectVersions.count, 2, "the rescan was applied")
        XCTAssertTrue(takenBack)
        XCTAssertEqual(try songA().cprSelectionMode, .auto)
        XCTAssertEqual(try songA().effectiveLatestProject?.id, automatic.id)
    }

    /// A root that cannot be listed keeps its loose projects as they were, so they also keep an edit made meanwhile.
    func testManualChoiceOfALooseProjectTakenBackWhileItsRootCannotBeListedStaysTakenBack() async throws {
        let scanStart = ScanStart()
        let (model, watcher, _, song) = try await makeModel(scanStart: scanStart)
        let root = song.deletingLastPathComponent()
        let versions = ["Loose v1.cpr", "Loose v2.cpr"].map { root.appendingPathComponent($0) }
        for version in versions { try Data("fixture".utf8).write(to: version) }
        watcher.simulateFilesystemChange(paths: versions)
        try await model.waitForQueuedScanDrains()

        func loose() throws -> Song { try XCTUnwrap(model.songs.first { $0.originalFolderName != "Song A" }) }
        let automatic = try XCTUnwrap(loose().effectiveLatestProject)
        let manual = try XCTUnwrap(loose().projectVersions.first { $0.id != automatic.id })
        try model.setManualMainCPR(for: loose(), versionID: manual.id)
        XCTAssertEqual(try loose().effectiveLatestProject?.id, manual.id)

        // Entries can be reached but not listed.
        try FileManager.default.setAttributes([.posixPermissions: 0o311], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }
        var takenBack = false
        scanStart.action = {
            guard let song = try? loose() else { return }
            model.revertCPRToAuto(for: song)
            takenBack = true
        }
        watcher.simulateFilesystemChange(paths: versions)
        try await model.waitForQueuedScanDrains()

        XCTAssertTrue(takenBack)
        XCTAssertEqual(try loose().cprSelectionMode, .auto)
        XCTAssertEqual(try loose().effectiveLatestProject?.id, automatic.id)
    }

    /// The gate of a row that turned out unreadable during the rescan must not be cleared by the older read.
    func testRowFoundUnreadableAfterTheRescanReadTheDetailsStaysPaused() async throws {
        let (model, watcher, store, song) = try await makeModel()
        let songID = model.songs[0].id
        store.afterNextLoad {
            store.corruptSongIDs = [songID]
            model.metadata.updateAppNote(for: model.songs[0], note: "refused")
        }
        try await rescan(model, watcher: watcher, song: song)

        XCTAssertEqual(model.songs[0].projectVersions.count, 2, "the rescan was applied")
        XCTAssertNotNil(model.catalog.metadataEditBlockWarning(for: songID))
        XCTAssertNil(try store.loadAll()[songID]?.appNote)
    }

    // MARK: - Helpers

    private func makeModel(
        scanStart: ScanStart = ScanStart()
    ) async throws -> (ArchiveLibraryStore, TestArchiveRootWatcher, EditDuringLoadStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-edit-during-rescan-\(UUID().uuidString)", isDirectory: true)
        let song = root.appendingPathComponent("Song A", isDirectory: true)
        try FileManager.default.createDirectory(at: song, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try Data("fixture".utf8).write(to: song.appendingPathComponent("Song A.cpr"))

        let context = TestToolContext.make()
        try context.settingsStore.updateSettings { settings in
            settings.archiveRoots = [StoredArchiveRoot(path: root.path)]
            settings.archiveOnboardingCompleted = true
        }
        let watcher = TestArchiveRootWatcher()
        let store = EditDuringLoadStore()
        let model = ArchiveLibraryStore(
            context: context, songMetadataStore: store, archiveRootWatcher: watcher, scanOverride: nil,
            incrementalOperationHold: { scanStart.run() }
        )
        try await waitUntil("the launch scan applied", on: model) { model.songs.count == 1 && !model.isScanning }
        return (model, watcher, store, song)
    }

    private func rescan(_ model: ArchiveLibraryStore, watcher: TestArchiveRootWatcher, song: URL) async throws {
        let saved = song.appendingPathComponent("Song A-02.cpr")
        try Data("fixture".utf8).write(to: saved)
        watcher.simulateFilesystemChange(paths: [saved])
        try await model.waitForQueuedScanDrains()
    }
}

/// Runs an action once when the folder scan of a file change begins: after the batch took the songs on screen.
@MainActor
private final class ScanStart {
    var action: (@MainActor @Sendable () -> Void)?

    func run() {
        let next = action
        action = nil
        next?()
    }
}

/// Runs an action on the main actor right after a load has read its rows: ahead of everything the reader of
/// those rows can do with them there.
private final class EditDuringLoadStore: SongUserMetadataStoring, @unchecked Sendable {
    private let rows = TestMetadataStore(keepsWrites: true)
    private let lock = NSLock()
    /// Read and written only under `lock`.
    private var action: (@MainActor @Sendable () -> Void)?

    func afterNextLoad(_ action: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { self.action = action }
    }

    var corruptSongIDs: [String] {
        get { rows.corruptSongIDs }
        set { rows.corruptSongIDs = newValue }
    }

    func loadAll() throws -> [String: SongUserMetadata] { try rows.loadAll() }

    func loadAllWithReport() throws -> SongUserMetadataLoadReport {
        let report = try rows.loadAllWithReport()
        let next = lock.withLock {
            defer { action = nil }
            return action
        }
        if let next {
            DispatchQueue.main.async { MainActor.assumeIsolated { next() } }
        }
        return report
    }

    func upsertAll(_ metadata: [SongUserMetadata]) throws {
        if let blocked = metadata.first(where: { rows.corruptSongIDs.contains($0.songID) }) {
            throw SongUserMetadataCorruptRowError(songID: blocked.songID)
        }
        try rows.upsertAll(metadata)
    }
}
