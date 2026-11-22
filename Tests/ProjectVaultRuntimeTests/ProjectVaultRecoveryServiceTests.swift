@testable import AppCore
import CryptoKit
import Darwin
import Foundation
import HubTestSupport
import NikoMusicCore
@testable import ProjectVaultRuntime
import XCTest

/// Recovery-service integration tests using disposable fixtures only.
///
/// The service is constructed with an injected support base and defaults-suite
/// factory, so tests never touch real application support, real defaults, or
/// real music. App launching is never exercised here.
final class ProjectVaultRecoveryServiceTests: XCTestCase {
    private let tracker = SuiteTracker()

    override func tearDown() {
        for suite in tracker.suites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        super.tearDown()
    }

    // MARK: - Export

    func testExportClaimsTheRuntimeMutationLease() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let service = fixture.service()
        // Holding the same cross-process lease the runtime holds blocks export.
        let leaseURL = fixture.database.fileURL.appendingPathExtension("project-vault.lock")
        let held = try ProjectVaultMutationFileLease(url: leaseURL)
        defer { held.release() }
        XCTAssertThrowsError(try service.exportRecoveryBundle(to: fixture.root.appendingPathComponent("bundle"))) { error in
            XCTAssertEqual(error as? ProjectVaultRecoveryError, .vaultBusy)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("bundle").path))
    }

    func testExportWithUnreadableSettingsThrowsServiceErrorAndCreatesNothing() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let service = ProjectVaultRecoveryService(
            database: fixture.database,
            settingsStore: UnreadableSettingsStore()
        )
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        XCTAssertThrowsError(try service.exportRecoveryBundle(to: bundleURL)) { error in
            guard case .settingsUnreadable? = error as? ProjectVaultRecoveryError else {
                return XCTFail("expected settingsUnreadable, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: bundleURL.path))
    }

    func testExportWritesBundleAndLeavesSourceUntouched() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        let snapshot = try fixture.seedDatabase()
        let service = fixture.service()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try service.exportRecoveryBundle(to: bundleURL)
        for name in ["archive-database.sqlite", "app-settings.json", "recovery-manifest.json"] {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: bundleURL.appendingPathComponent(name).path),
                "bundle is missing \(name)"
            )
        }
        // Source database and settings are unchanged by the export.
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: fixture.database).loadLatest(), snapshot)
        XCTAssertTrue(try fixture.settingsStore.loadSettings().vault.isEnabled)
        // A second export to the same path refuses instead of overwriting.
        let before = try bundleHashes(at: bundleURL)
        XCTAssertThrowsError(try service.exportRecoveryBundle(to: bundleURL)) { error in
            XCTAssertEqual(error as? ProjectVaultRecoveryError, .bundleOccupied(bundleURL.path))
        }
        XCTAssertEqual(try bundleHashes(at: bundleURL), before)
    }

    func testExportRefusesDestinationInsideAMusicRoot() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let service = fixture.service()
        for root in [fixture.activeRoot, fixture.archiveRoot] {
            try FileManager.default.createDirectory(at: root.fallbackURL, withIntermediateDirectories: true)
            let bundleURL = root.fallbackURL.appendingPathComponent("bundle", isDirectory: true)
            XCTAssertThrowsError(try service.exportRecoveryBundle(to: bundleURL)) { error in
                XCTAssertEqual(error as? ProjectVaultRecoveryError, .destinationInsideMusicRoot)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: bundleURL.path))
        }
    }

    // MARK: - Import

    func testStaticImportStagesIsolatedLibraryWithoutTouchingCurrentState() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        let snapshot = try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let settingsBefore = try fixture.settingsStore.loadSettings()

        // Standalone import: no healthy current database required.
        let recovered = try ProjectVaultRecoveryService.importRecoveredLibrary(
            from: bundleURL,
            supportBase: fixture.supportBase,
            defaultsProvider: fixture.defaultsProvider()
        )
        XCTAssertTrue(
            recovered.settingsSuiteName.hasPrefix(ProjectVaultRecoveryService.recoveredSuitePrefix),
            "recovered suite must be unique and namespaced"
        )
        XCTAssertEqual(
            recovered.supportDirectoryURL,
            fixture.supportBase
                .appendingPathComponent("Isolated", isDirectory: true)
                .appendingPathComponent(recovered.settingsSuiteName, isDirectory: true)
        )
        XCTAssertEqual(recovered.databaseURL.lastPathComponent, "archive-index.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recovered.databaseURL.path))

        // Recovered database carries the full snapshot and workflow metadata.
        let recoveredDatabase = try SQLiteArchiveDatabase(databaseURL: recovered.databaseURL)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: recoveredDatabase).loadLatest(), snapshot)
        XCTAssertEqual(
            try SQLiteSongUserMetadataStore(database: recoveredDatabase).loadAll()[fixture.songID]?.workflowStatus,
            .prod
        )

        // Recovered settings reached ONLY the fresh suite: automation disabled
        // and paused, while root UUID/path identities are preserved.
        let freshStore = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: recovered.settingsSuiteName))
        )
        let fresh = try freshStore.loadSettings()
        XCTAssertEqual(fresh, recovered.settings)
        XCTAssertFalse(fresh.vault.isEnabled)
        XCTAssertTrue(fresh.vault.automationEmergencyStop)
        XCTAssertEqual(fresh.vault.activeRootID, settingsBefore.vault.activeRootID)
        XCTAssertEqual(fresh.vault.archiveRootID, settingsBefore.vault.archiveRootID)
        XCTAssertEqual(fresh.musicRoots.map(\.id), settingsBefore.musicRoots.map(\.id))
        XCTAssertEqual(fresh.vault.keepLocalPins.storedForm, ["keep-1"])

        // Current settings and database are byte-for-byte untouched.
        XCTAssertEqual(try fixture.settingsStore.loadSettings(), settingsBefore)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: fixture.database).loadLatest(), snapshot)
    }

    func testImportNeverOverwritesAnOccupiedRecoveryDirectory() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)

        let fixedSuite = "\(ProjectVaultRecoveryService.recoveredSuitePrefix)pinned-suite"
        let occupiedDir = fixture.supportBase
            .appendingPathComponent("Isolated", isDirectory: true)
            .appendingPathComponent(fixedSuite, isDirectory: true)
        try FileManager.default.createDirectory(at: occupiedDir, withIntermediateDirectories: true)
        let sentinel = occupiedDir.appendingPathComponent("sentinel.txt")
        try Data("do-not-touch".utf8).write(to: sentinel)

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: fixture.defaultsProvider(),
                suiteName: fixedSuite
            )
        ) { error in
            XCTAssertEqual(error as? ProjectVaultRecoveryError, .recoveryDestinationOccupied(occupiedDir.path))
        }
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("do-not-touch".utf8))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: occupiedDir.appendingPathComponent("archive-index.sqlite").path
        ))
    }

    func testImportRejectsATamperedBundleAndPreservesOriginals() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let databaseBefore = try Data(contentsOf: bundleURL.appendingPathComponent("archive-database.sqlite"))

        // Tamper the bundled settings so the manifest checksum no longer matches.
        let settingsURL = bundleURL.appendingPathComponent("app-settings.json")
        var settingsData = try Data(contentsOf: settingsURL)
        settingsData.append(Data(" ".utf8))
        try settingsData.write(to: settingsURL, options: [.atomic])

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: fixture.defaultsProvider()
            )
        ) { error in
            guard case .checksumMismatch? = error as? ProjectVaultRecoveryError else {
                return XCTFail("expected checksumMismatch, got \(error)")
            }
        }
        // Damaged originals are never deleted by a failed import.
        XCTAssertEqual(
            try Data(contentsOf: bundleURL.appendingPathComponent("archive-database.sqlite")),
            databaseBefore
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: settingsURL.path))
    }

    /// The recovered library gets a fresh suite only. A suite that already
    /// holds anything is refused before a file is written, and stays as it was.
    func testImportRefusesASuiteThatAlreadyHoldsSettings() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let suiteName = "\(ProjectVaultRecoveryService.recoveredSuitePrefix)occupied-\(UUID().uuidString)"
        tracker.append(suiteName)
        let occupied = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        occupied.set("someone else's", forKey: "existing")

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: fixture.defaultsProvider(),
                suiteName: suiteName
            )
        ) { error in
            XCTAssertEqual(
                error as? ProjectVaultRecoveryError, .recoveryDestinationOccupied("settings suite occupied: \(suiteName)")
            )
        }

        XCTAssertEqual(occupied.persistentDomain(forName: suiteName)?.keys.sorted(), ["existing"])
        XCTAssertEqual(occupied.string(forKey: "existing"), "someone else's")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.supportBase.path), "nothing was staged")
    }

    /// Review finding (T1-7). `UserDefaults` reports no failed write, so a suite
    /// that does not keep the recovered settings used to end in a reported
    /// success, and the recovered library would have started with default
    /// settings. The settings are read back before success: the import fails,
    /// leaves no half-built library, never touches the bundle, and the same
    /// bundle opens once the suite keeps what is saved.
    func testImportFailsWhenTheSuiteDoesNotKeepTheRecoveredSettings() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        let snapshot = try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let bundleBefore = try bundleHashes(at: bundleURL)
        let suiteName = "\(ProjectVaultRecoveryService.recoveredSuitePrefix)dropping-\(UUID().uuidString)"
        let directory = fixture.supportBase
            .appendingPathComponent("Isolated", isDirectory: true)
            .appendingPathComponent(suiteName, isDirectory: true)

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: { WriteDroppingDefaults(suiteName: $0) },
                suiteName: suiteName
            )
        ) { error in
            guard case .recoveredSettingsNotSaved? = error as? ProjectVaultRecoveryError else {
                return XCTFail("expected recoveredSettingsNotSaved, got \(error)")
            }
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "no library without its settings is left")
        XCTAssertEqual(try bundleHashes(at: bundleURL), bundleBefore, "the bundle is untouched")
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: bundleURL.path).sorted(),
            ["app-settings.json", "archive-database.sqlite", "recovery-manifest.json"]
        )

        // Retry from the same bundle, into a suite that keeps what is saved.
        let recovered = try ProjectVaultRecoveryService.importRecoveredLibrary(
            from: bundleURL,
            supportBase: fixture.supportBase,
            defaultsProvider: fixture.defaultsProvider(),
            suiteName: suiteName
        )
        XCTAssertEqual(recovered.supportDirectoryURL, directory)
        let saved = try UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: suiteName))
        ).loadSettings()
        XCTAssertEqual(saved, recovered.settings)
        XCTAssertFalse(saved.vault.isEnabled)
        XCTAssertTrue(saved.vault.automationEmergencyStop)
        XCTAssertEqual(
            try SQLiteArchiveIndexStore(database: SQLiteArchiveDatabase(databaseURL: recovered.databaseURL)).loadLatest(),
            snapshot
        )
    }

    /// Fix round 1 of T3-6b, finding 3. `synchronize()` can report that the
    /// suite did not write its file while the value still reads back from the
    /// suite's cache. That report ends the import before success, with the same
    /// cleanup as a failed read-back, and the bundle opens on another try.
    func testImportFailsWhenTheSuiteReportsAFailedSynchronize() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let bundleBefore = try bundleHashes(at: bundleURL)
        let suiteName = "\(ProjectVaultRecoveryService.recoveredSuitePrefix)unsynchronized-\(UUID().uuidString)"
        tracker.append(suiteName)
        let directory = fixture.supportBase
            .appendingPathComponent("Isolated", isDirectory: true)
            .appendingPathComponent(suiteName, isDirectory: true)

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: { UnsynchronizedDefaults(suiteName: $0) },
                suiteName: suiteName
            )
        ) { error in
            XCTAssertEqual(
                error as? ProjectVaultRecoveryError,
                .recoveredSettingsNotSaved(String(describing: UserDefaultsSettingsStore.SynchronizeFailed()))
            )
        }

        // The double keeps the value, so a read-back alone would have passed.
        XCTAssertNotNil(UnsynchronizedDefaults(suiteName: suiteName)?.data(forKey: "nikoMusicHub.settings"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path), "no library without its saved settings is left")
        XCTAssertEqual(try bundleHashes(at: bundleURL), bundleBefore, "the bundle is untouched")
        XCTAssertNoThrow(try ProjectVaultRecoveryService.importRecoveredLibrary(
            from: bundleURL, supportBase: fixture.supportBase, defaultsProvider: fixture.defaultsProvider()
        ))
    }

    /// Fix round 1 of T3-6b, finding 1. When the settings are not saved, the
    /// recovered database is taken back only while its name still holds the
    /// file this call published. Here a folder has taken the name: it and what
    /// it holds stay, and the failure names the path.
    func testAFailedSettingsSaveNeverRemovesWhatReplacedTheRecoveredDatabase() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        let suiteName = "\(ProjectVaultRecoveryService.recoveredSuitePrefix)replaced-\(UUID().uuidString)"
        let databaseURL = fixture.supportBase
            .appendingPathComponent("Isolated", isDirectory: true)
            .appendingPathComponent(suiteName, isDirectory: true)
            .appendingPathComponent("archive-index.sqlite", isDirectory: false)
        let sentinelURL = databaseURL.appendingPathComponent("someone-elses.txt", isDirectory: false)

        XCTAssertThrowsError(
            try ProjectVaultRecoveryService.importRecoveredLibrary(
                from: bundleURL,
                supportBase: fixture.supportBase,
                defaultsProvider: {
                    let defaults = WriteDroppingDefaults(suiteName: $0)
                    // The save is where another process replaces the published database.
                    defaults?.onSet = {
                        XCTAssertEqual(Darwin.unlink(databaseURL.path), 0, "the recovered database was published")
                        try? FileManager.default.createDirectory(at: databaseURL, withIntermediateDirectories: false)
                        FileManager.default.createFile(atPath: sentinelURL.path, contents: Data("keep".utf8))
                    }
                    return defaults
                },
                suiteName: suiteName
            )
        ) { error in
            guard case .recoveredSettingsNotSaved(let detail)? = error as? ProjectVaultRecoveryError else {
                return XCTFail("expected recoveredSettingsNotSaved, got \(error)")
            }
            XCTAssertTrue(detail.contains(databaseURL.path), "the failure names what was left: \(detail)")
        }

        XCTAssertEqual(try Data(contentsOf: sentinelURL), Data("keep".utf8), "what replaced the database is as it was")
    }

    /// A bundle as 1.9.1 writes it (`Fixtures/RecoveryBundle-1.9.1`, written by
    /// the export code 1.9.1 shipped) still verifies and opens as a separate library: its
    /// settings come back with Vault off, its catalog is complete, and the
    /// bundle files are only read.
    func testABundleWrittenBy191OpensAsASeparateLibrary() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        let golden = GoldenRecoveryBundle.url
        let goldenBefore = try bundleHashes(at: golden)
        let goldenListing = try FileManager.default.contentsOfDirectory(atPath: golden.path).sorted()
        XCTAssertEqual(goldenBefore["archive-database.sqlite"], "1decd51a90762fcf739a2fd63001d5c16a4f7bf38c7423ff3b694eb5ec91b18d")
        XCTAssertEqual(goldenBefore["app-settings.json"], "333bee850a84291296dc6b985472d02f71b16ae69d02d80473a61edd3d10e542")

        let recovered = try ProjectVaultRecoveryService.importRecoveredLibrary(
            from: golden,
            supportBase: fixture.supportBase,
            defaultsProvider: fixture.defaultsProvider()
        )

        let active = try XCTUnwrap(UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        let archive = try XCTUnwrap(UUID(uuidString: "22222222-2222-4222-8222-222222222222"))
        let saved = try UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: recovered.settingsSuiteName))
        ).loadSettings()
        XCTAssertEqual(saved, recovered.settings)
        XCTAssertFalse(saved.vault.isEnabled, "the bundle says enabled; a recovered library starts with Vault off")
        XCTAssertTrue(saved.vault.automationEmergencyStop)
        XCTAssertEqual(saved.vault.activeRootID, active)
        XCTAssertEqual(saved.vault.archiveRootID, archive)
        XCTAssertEqual(saved.musicRoots.map(\.id), [active, archive])
        XCTAssertEqual(saved.musicRoots.map(\.pathFallback), ["/Users/fixture/Music/Active", "/Users/fixture/Music/Vault"])
        XCTAssertEqual(saved.vault.keepLocalPins.storedForm, ["keep-1"])
        XCTAssertEqual(saved.vault.keepPreviousGenerationDays, 14)
        XCTAssertEqual(saved.vault.lastSuccessfulVerificationAt, Date(timeIntervalSince1970: 1_700_000_000.125))
        XCTAssertEqual(Self.sha256Hex(try Data(contentsOf: recovered.databaseURL)), goldenBefore["archive-database.sqlite"])
        let database = try SQLiteArchiveDatabase(databaseURL: recovered.databaseURL)
        let songs = try XCTUnwrap(SQLiteArchiveIndexStore(database: database).loadLatest()).songs
        XCTAssertEqual(songs.map(\.displayTitle), ["Golden Song"])
        let metadata = try SQLiteSongUserMetadataStore(database: database).loadAll()[try XCTUnwrap(songs.first).id]
        XCTAssertEqual(metadata?.workflowStatus, .prod)
        XCTAssertEqual(metadata?.appNote, "golden note")
        XCTAssertEqual(try bundleHashes(at: golden), goldenBefore, "the bundle is only read")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: golden.path).sorted(), goldenListing)
    }

    /// The other direction: 1.9.1 opens what this version exports. The file
    /// names, the manifest's keys, version and note, and the settings date
    /// form are those of the 1.9.1 bundle.
    func testAnExportedBundleHasTheFormat191Reads() throws {
        let fixture = try Fixture(tracker: tracker)
        defer { fixture.remove() }
        try fixture.seedDatabase()
        let bundleURL = fixture.root.appendingPathComponent("bundle", isDirectory: true)
        try fixture.service().exportRecoveryBundle(to: bundleURL)
        func manifest(_ bundle: URL) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(
                with: Data(contentsOf: bundle.appendingPathComponent("recovery-manifest.json"))
            ) as? [String: Any])
        }
        let golden = try manifest(GoldenRecoveryBundle.url)
        let exported = try manifest(bundleURL)

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: bundleURL.path).sorted(),
            ["app-settings.json", "archive-database.sqlite", "recovery-manifest.json"]
        )
        XCTAssertEqual(exported.keys.sorted(), golden.keys.sorted())
        XCTAssertEqual(exported["version"] as? Int, golden["version"] as? Int)
        XCTAssertEqual(exported["note"] as? String, golden["note"] as? String)
        XCTAssertNotNil(exported["createdAt"] as? Double, "seconds since 1970, as 1.9.1 decodes it")
        let files = try XCTUnwrap(exported["files"] as? [String: String])
        XCTAssertEqual(files.keys.sorted(), try XCTUnwrap(golden["files"] as? [String: String]).keys.sorted())
        let hashes = try bundleHashes(at: bundleURL)
        XCTAssertEqual(files["archive-database.sqlite"], hashes["archive-database.sqlite"], "the manifest names the promoted file")
        XCTAssertEqual(files["app-settings.json"], hashes["app-settings.json"])
    }

    // MARK: - Helpers

    /// `Fixtures/RecoveryBundle-1.9.1` at the package root.
    private enum GoldenRecoveryBundle {
        static var url: URL {
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Fixtures/RecoveryBundle-1.9.1", isDirectory: true)
        }
    }

    /// A suite that accepts every write and keeps none, as a store that fails to persist does.
    /// `@unchecked`: `onSet` is set once, before the suite is handed to the import, which runs on this thread.
    private final class WriteDroppingDefaults: UserDefaults, @unchecked Sendable {
        var onSet: () -> Void = {}

        override func set(_ value: Any?, forKey defaultName: String) { onSet() }
    }

    /// A suite that keeps every write in its cache and reports that it did not reach the file.
    private final class UnsynchronizedDefaults: UserDefaults, @unchecked Sendable {
        override func synchronize() -> Bool { false }
    }

    private static func sha256Hex(_ data: Data) -> String {
        CryptoKit.SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func bundleHashes(at bundleURL: URL) throws -> [String: String] {
        var hashes: [String: String] = [:]
        for name in ["archive-database.sqlite", "app-settings.json", "recovery-manifest.json"] {
            hashes[name] = Self.sha256Hex(try Data(contentsOf: bundleURL.appendingPathComponent(name)))
        }
        return hashes
    }

    private final class FixtureSettingsStore: SettingsStore, @unchecked Sendable {
        private let lock = NSLock()
        private var stored: AppSettings

        init(_ settings: AppSettings) {
            stored = settings
        }

        func loadSettings() throws -> AppSettings {
            lock.withLock { stored }
        }

        func saveSettings(_ settings: AppSettings) throws {
            lock.withLock { stored = settings }
        }

        func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
            lock.withLock {
                update(&stored)
            }
        }
    }

    private struct UnreadableSettingsStore: SettingsStore {
        struct Unreadable: Error {}

        func loadSettings() throws -> AppSettings {
            throw Unreadable()
        }

        func saveSettings(_ settings: AppSettings) throws {
            throw Unreadable()
        }

        func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
            throw Unreadable()
        }
    }

    /// Tracks fixture suites for cleanup without capturing the test case in
    /// the injected Sendable factories.
    private final class SuiteTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []

        var suites: [String] { lock.withLock { stored } }

        func append(_ suite: String) {
            lock.withLock { stored.append(suite) }
        }
    }

    private struct Fixture: Sendable {
        let tracker: SuiteTracker
        let root: URL
        let database: SQLiteArchiveDatabase
        let settingsStore: FixtureSettingsStore
        let activeRoot: StoredMusicRoot
        let archiveRoot: StoredMusicRoot
        let songID: String

        var supportBase: URL {
            root.appendingPathComponent("support", isDirectory: true)
        }

        init(tracker: SuiteTracker) throws {
            self.tracker = tracker
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("vault-recovery-service-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            database = try SQLiteArchiveDatabase(
                databaseURL: root.appendingPathComponent("source.sqlite")
            )
            activeRoot = StoredMusicRoot(role: .active, url: root.appendingPathComponent("active"))
            archiveRoot = StoredMusicRoot(role: .archive, url: root.appendingPathComponent("archive"))
            settingsStore = FixtureSettingsStore(AppSettings(
                outputFolder: StoredFolderLocation(url: root.appendingPathComponent("output")),
                musicRoots: [activeRoot, archiveRoot],
                vault: VaultSettings(
                    isEnabled: true,
                    activeRootID: activeRoot.id,
                    archiveRootID: archiveRoot.id,
                    automationEmergencyStop: false,
                    keepLocalPins: KeepLocalPins(storedForm: ["keep-1"])
                )
            ))
            songID = "/tmp/Recovery Song"
        }

        func service() -> ProjectVaultRecoveryService {
            ProjectVaultRecoveryService(database: database, settingsStore: settingsStore)
        }

        func defaultsProvider() -> ProjectVaultRecoveryService.DefaultsProvider {
            { [tracker] suite in
                tracker.append(suite)
                return UserDefaults(suiteName: suite)
            }
        }

        @discardableResult
        func seedDatabase() throws -> ArchiveIndexSnapshot {
            let indexStore = try SQLiteArchiveIndexStore(database: database)
            let snapshot = ArchiveIndexSnapshot(
                roots: ["/archive/active"],
                songs: [Song(
                    folderPath: URL(fileURLWithPath: songID, isDirectory: true),
                    originalFolderName: "Recovery Song",
                    displayTitle: "Recovery Song"
                )],
                scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
            try indexStore.save(snapshot)
            try SQLiteSongUserMetadataStore(database: database).upsert(
                SongUserMetadata(songID: songID, workflowStatus: .prod)
            )
            return snapshot
        }

        func remove() {
            guard root.lastPathComponent.hasPrefix("vault-recovery-service-") else { return }
            let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
            guard root.standardizedFileURL.path.hasPrefix(tmp) else { return }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
