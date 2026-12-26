import CoreTestSupport
import HubTestSupport
@testable import NikoMusicCore
@testable import NikoMusicHubKit
import XCTest

/// Only the rescan at launch may keep cached songs. Rescan and every other background scan read all files.
@MainActor
final class ArchiveLaunchRescanTests: XCTestCase {
    private struct Library {
        let root: URL
        let context: ToolContext
        let diagnostics: CapturingDiagnostics
        let indexStore: SQLiteArchiveIndexStore
        let fingerprintStore: SQLiteFolderFingerprintStore

        @MainActor func open(watcher: (any ArchiveRootWatching)?) -> ArchiveLibraryStore {
            ArchiveLibraryStore(
                context: context, archiveIndexStore: indexStore, folderFingerprintStore: fingerprintStore,
                archiveRootWatcher: watcher, runtime: MusicHubRuntimeEnvironment(environment: [:]), scanOverride: nil
            )
        }

        /// One line per rescan that used the cached songs.
        var reuseLines: [String] { diagnostics.lines.filter { $0.hasPrefix("Rescan after launch") } }
    }

    func testOnlyTheLaunchRescanKeepsCachedSongs() async throws {
        let library = try makeLibrary()
        let expected = try MusicArchiveScanner().scan(roots: [library.root]).songs
        let model = library.open(watcher: NoopArchiveRootWatcher())
        XCTAssertEqual(model.statusMessage, "Scanning archive...")
        try await waitUntil("the launch rescan", on: model) { model.scanDiagnostics != nil && !model.isScanning }

        XCTAssertEqual(library.reuseLines, ["Rescan after launch: 3 song folders unchanged, 3 songs in all"])
        XCTAssertEqual(model.scannedSongs, expected)
        XCTAssertEqual(model.scanDiagnostics?.songCount, 3)

        await model.scan()
        await model.scanInBackground()
        model.scanSync()
        XCTAssertEqual(library.reuseLines.count, 1, "no other scan uses the fingerprints")
        XCTAssertEqual(model.scannedSongs, expected)
    }

    func testCancelWhileTheLaunchRescanWaitsForTheCachedSongs() async throws {
        let library = try makeLibrary()
        let model = library.open(watcher: nil)
        // The model's own load of the saved songs has to be over: its message would replace the one checked below.
        try await waitUntil("the saved songs", on: model) { model.statusMessage?.hasPrefix("Loaded") == true }
        let loaded = TestEvent()
        let scan = Task {
            await model.scanOrchestrator.scanAfterLaunch(cachedIndex: Task { await loaded.parkUntilSignaled(times: 1) })
        }
        try await waitUntil("the rescan started", on: model) { model.isScanning }
        XCTAssertEqual(model.statusMessage, "Scanning archive...")
        model.cancelScan()
        loaded.signal()
        await scan.value

        XCTAssertFalse(model.isScanning)
        XCTAssertEqual(model.statusMessage, CancelCopy.scanCanceled)
        XCTAssertNil(model.scanDiagnostics)
        XCTAssertEqual(library.reuseLines, [])
    }

    /// An archive of three songs whose snapshot and fingerprints were saved by an earlier launch.
    private func makeLibrary() throws -> Library {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NMH-LaunchRescan-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("Archive", isDirectory: true)
        for name in ["Amber", "Neon", "Velvet"] {
            let song = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: song, withIntermediateDirectories: true)
            let project = song.appendingPathComponent("\(name).cpr")
            try Data("project".utf8).write(to: project)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.123_4)], ofItemAtPath: project.path)
        }
        let database = try SQLiteArchiveDatabase(databaseURL: folder.appendingPathComponent("index.sqlite"))
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        let fingerprintStore = SQLiteFolderFingerprintStore(database: database, appBuild: "1")
        // The files are new, so the first scan is made to start later (`RescanBaseline`).
        let first = try MusicArchiveScanner().scan(
            roots: [root], reusing: RescanBaseline(songs: [], fingerprints: [:], appBuild: "1", startedAt: .now + 60)
        )
        XCTAssertEqual(first.fingerprints.count, 3)
        try fingerprintStore.save(first.fingerprints, replacing: try fingerprintStore.baseline(for: []))
        try indexStore.save(ArchiveIndexSnapshot(
            roots: [root.path], songs: first.result.songs, scannedAt: Date(),
            previewSemanticsVersion: PreviewAutoSelectionNormalizer.currentVersion
        ))

        let settingsStore = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "FeatureArchiveBrowserTests.\(UUID())")), key: "settings"
        )
        try settingsStore.updateSettings { settings in
            settings.archiveRoots = [StoredArchiveRoot(path: root.path)]
            settings.archiveOnboardingCompleted = true
        }
        let diagnostics = CapturingDiagnostics()
        return Library(
            root: root, context: TestToolContext.make(settingsStore: settingsStore, diagnostics: diagnostics),
            diagnostics: diagnostics, indexStore: indexStore, fingerprintStore: fingerprintStore
        )
    }
}
