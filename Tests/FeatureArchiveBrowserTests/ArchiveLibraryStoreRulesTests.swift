import AppCore
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import NikoMusicCore
import XCTest

/// The library store's root and settings rules: the root-change rule, the scan error rule, what a
/// stored-settings change means, and the write guard.
@MainActor
final class ArchiveLibraryStoreRulesTests: XCTestCase {

    private struct UnreadableSettingsStore: SettingsStore {
        struct Failure: Error {}
        func loadSettings() throws -> AppSettings { throw Failure() }
        func saveSettings(_ settings: AppSettings) throws { throw Failure() }
        func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws { throw Failure() }
    }

    private func makeStore() throws -> UserDefaultsSettingsStore {
        UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "ArchiveLibraryStoreRulesTests.\(UUID())")),
            key: "settings"
        )
    }

    private func makeLibrary(_ store: SettingsStore, context: ToolContext? = nil) -> ArchiveLibraryStore {
        ArchiveLibraryStore(
            context: context ?? TestToolContext.make(settingsStore: store),
            runtime: MusicHubRuntimeEnvironment(environment: [
                MusicHubRuntimeEnvironment.settingsSuiteKey: "ArchiveLibraryStoreRulesTests",
            ])
        )
    }

    func testARootChangeBumpsTheGenerationAndEndsTheScan() throws {
        let library = makeLibrary(try makeStore())
        library.isScanning = true
        let generation = library.rootGeneration

        library.roots = [URL(fileURLWithPath: "/tmp/library/A", isDirectory: true)]

        XCTAssertEqual(library.rootGeneration, generation &+ 1)
        XCTAssertFalse(library.isScanning)

        library.roots = [URL(fileURLWithPath: "/tmp/library/A/", isDirectory: true)]
        XCTAssertEqual(library.rootGeneration, generation &+ 1, "the same folder spelled again is no change")
    }

    func testTheSameRootSpelledAgainKeepsARunningScan() async throws {
        let root = URL(fileURLWithPath: "/tmp/library/A", isDirectory: true)
        let song = Song(
            folderPath: root.appendingPathComponent("Held Song", isDirectory: true),
            originalFolderName: "Held Song",
            displayTitle: "Held Song"
        )
        let gate = TestGate()
        defer { gate.open() }
        let store = try makeStore()
        let library = ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: store),
            runtime: MusicHubRuntimeEnvironment(environment: [
                MusicHubRuntimeEnvironment.settingsSuiteKey: "ArchiveLibraryStoreRulesTests",
            ]),
            scanOverride: { _ in
                await gate.enterAndWait()
                return ScanResult(songs: [song])
            }
        )
        library.roots = [root]
        let generation = library.rootGeneration
        let scan = Task { await library.scan() }
        try await gate.waitForEntry("the scan to park in its override")
        XCTAssertTrue(library.isScanning)

        let sameRootSpelledAgain = URL(fileURLWithPath: "/tmp/library/B/../A", isDirectory: true)
        XCTAssertNotEqual(sameRootSpelledAgain, root, "a different spelling of the same folder")
        library.roots = [sameRootSpelledAgain]
        XCTAssertEqual(library.rootGeneration, generation, "the same folder spelled again is no change")
        XCTAssertTrue(library.isScanning, "the held scan still runs")

        gate.open()
        await scan.value

        XCTAssertFalse(library.isScanning)
        XCTAssertEqual(library.scannedSongs.map(\.id), [song.id], "the held scan publishes its result")
    }

    func testANewScanDismissesTheScanError() throws {
        let store = try makeStore()
        let context = TestToolContext.make(settingsStore: store)
        let library = makeLibrary(store, context: context)
        library.applyScanFailure(CocoaError(.fileReadUnknown))
        XCTAssertNotNil(library.scanError)
        XCTAssertNil(library.scanDiagnostics)

        library.isScanning = true

        XCTAssertNil(library.scanError)
        XCTAssertTrue(context.jobStatusCenter.hasExtraJob(.archiveScan), "the jobs strip follows")
    }

    func testAStoredSettingsChangeSaysWhatItMeans() throws {
        let store = try makeStore()
        let folder = URL(fileURLWithPath: "/tmp/library/Scan", isDirectory: true)
        try store.updateSettings { $0.musicRoots = [StoredMusicRoot(role: .scanOnly, url: folder)] }
        let library = makeLibrary(store)
        library.loadRootsFromSettings()

        XCTAssertEqual(library.noteStoredSettings(), .none, "what it already follows")

        try store.updateSettings { $0.vault.keepLocalReviewRequired.toggle() }
        XCTAssertEqual(library.noteStoredSettings(), .vaultChoices)

        try store.updateSettings { $0.musicRoots = [] }
        XCTAssertEqual(library.noteStoredSettings(), .roots(vaultBindingChanged: false))

        try store.updateSettings { $0.vault.isEnabled.toggle() }
        XCTAssertEqual(library.noteStoredSettings(), .roots(vaultBindingChanged: true))
    }

    func testUnreadableSettingsRefuseAWriteAndChangeNothingFollowed() {
        let library = makeLibrary(UnreadableSettingsStore())

        XCTAssertThrowsError(try library.loadSettingsForWrite()) { error in
            XCTAssertEqual(error as? ArchiveWriteGuardError, .settingsUnreadable)
        }
        XCTAssertThrowsError(try library.writeProtectedRoots())
        XCTAssertEqual(library.noteStoredSettings(), .none)
    }

    func testTheVaultArchiveRootStaysWriteProtectedWhileVaultIsOff() throws {
        let store = try makeStore()
        let archive = StoredMusicRoot(role: .archive, url: URL(fileURLWithPath: "/tmp/library/Vault", isDirectory: true))
        try store.updateSettings { settings in
            settings.musicRoots = [archive]
            settings.vault.isEnabled = false
            settings.vault.archiveRootID = archive.id
        }
        let library = makeLibrary(store)
        library.roots = [URL(fileURLWithPath: "/tmp/library/Scan", isDirectory: true)]

        let protected = try library.writeProtectedRoots().map(\.path)

        XCTAssertEqual(protected, ["/tmp/library/Scan", archive.fallbackURL.path])
    }
}
