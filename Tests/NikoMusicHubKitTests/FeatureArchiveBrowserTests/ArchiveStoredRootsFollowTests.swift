@testable import NikoMusicHubKit
import Combine
import CoreTestSupport
import Foundation
import NikoMusicCore
import XCTest

/// Settings, Set Up and the Project Vault pane save to the store and call
/// nothing; the archive follows every save through `appSettings`.
@MainActor
final class ArchiveStoredRootsFollowTests: XCTestCase {
    func testAFolderAddedByAnotherWriterIsLoadedAndScannedWithTheCatalogKept() async throws {
        let first = try makeFolder("first")
        let second = try makeFolder("second")
        defer { remove(first, second) }
        let store = try makeStore(scanning: [first])
        let gate = ScanGate(holdsScans: true)
        let viewModel = makeViewModel(store: store, gate: gate)
        let song = Song(
            folderPath: first.appendingPathComponent("Kept Song", isDirectory: true),
            originalFolderName: "Kept Song",
            displayTitle: "Kept Song"
        )
        viewModel.applyCatalogEdit(.load([song]))

        try store.updateSettings { $0 = ArchiveScanList().adding(second, bookmark: nil, to: $0) }

        try await gate.scanned.wait("the scan of the changed list")
        XCTAssertEqual(gate.scannedRoots.count, 1)
        XCTAssertEqual(Set(try XCTUnwrap(gate.scannedRoots.first).map(canonical)), Set([first, second].map(canonical)))
        XCTAssertEqual(viewModel.songs.map(\.id), [song.id], "an added folder keeps the catalog while it scans")
        XCTAssertEqual(viewModel.statusMessage, "Scanning archive...")
        gate.release()
    }

    func testVaultSwitchedOnByAnotherWriterLoadsTheActiveFolderAndRunsRecovery() async throws {
        let scanFolder = try makeFolder("scan")
        let activeFolder = try makeFolder("active")
        let archiveFolder = try makeFolder("archive")
        defer { remove(scanFolder, activeFolder, archiveFolder) }
        let store = try makeStore(scanning: [scanFolder])
        let runtime = RecoveryCountingVaultRuntime()
        let viewModel = makeViewModel(store: store, gate: ScanGate(holdsScans: false), vaultRuntime: runtime)
        try await runtime.recovered.wait("the launch recovery")

        let active = StoredMusicRoot(role: .active, url: activeFolder)
        let archive = StoredMusicRoot(role: .archive, url: archiveFolder)
        try store.updateSettings { settings in
            settings.musicRoots += [active, archive]
            settings.vault.isEnabled = true
            settings.vault.activeRootID = active.id
            settings.vault.archiveRootID = archive.id
        }

        try await runtime.recovered.wait("the recovery after the Vault was switched on", times: 2)
        let recoveries = await runtime.recoveryCount()
        XCTAssertEqual(recoveries, 2)
        XCTAssertEqual(
            Set(viewModel.roots.map(canonical)),
            Set([scanFolder, activeFolder].map(canonical)),
            "the Active folder joins the scan; the Archive folder never does"
        )
    }

    // MARK: - Helpers

    private func makeViewModel(
        store: UserDefaultsSettingsStore,
        gate: ScanGate,
        vaultRuntime: (any ProjectVaultOperating)? = nil
    ) -> ArchiveLibraryStore {
        // No watcher: init starts no scan, so every scan the gate sees comes from a root change.
        ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: store),
            projectVaultRuntime: vaultRuntime,
            runtime: MusicHubRuntimeEnvironment(environment: [
                MusicHubRuntimeEnvironment.settingsSuiteKey: "ArchiveStoredRootsFollowTests",
            ]),
            scanOverride: { roots in try await gate.scan(roots) }
        )
    }

    private func makeStore(scanning folders: [URL]) throws -> UserDefaultsSettingsStore {
        let store = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "ArchiveStoredRootsFollowTests.\(UUID())")),
            key: "settings"
        )
        try store.updateSettings { settings in
            settings.musicRoots = folders.map { StoredMusicRoot(role: .scanOnly, url: $0) }
            settings.archiveOnboardingCompleted = true
        }
        return store
    }

    private func makeFolder(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-follow-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func remove(_ folders: URL...) {
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }

    private func canonical(_ url: URL) -> String {
        ArchiveScanList.canonicalPath(for: url)
    }
}

/// Records each scan's roots and signals `scanned`; a holding gate keeps the scan open
/// until `release()`.
@MainActor
private final class ScanGate {
    private(set) var scannedRoots: [[URL]] = []
    let scanned = TestEvent()
    private let holdsScans: Bool
    private var held: CheckedContinuation<ScanResult, any Error>?

    init(holdsScans: Bool) {
        self.holdsScans = holdsScans
    }

    func scan(_ roots: [URL]) async throws -> ScanResult {
        scannedRoots.append(roots)
        scanned.signal()
        guard holdsScans else { return ScanResult() }
        return try await withCheckedThrowingContinuation { held = $0 }
    }

    func release() {
        held?.resume(returning: ScanResult())
        held = nil
    }
}

private actor RecoveryCountingVaultRuntime: ProjectVaultOperating {
    private var recoveries = 0
    /// Signalled after each recovery is counted.
    nonisolated let recovered = TestEvent()

    func recoveryCount() -> Int { recoveries }

    func snapshots() async throws -> [ProjectVaultRuntimeSnapshot] { [] }

    func archive(song: Song, trigger: ProjectVaultArchiveTrigger) async throws -> ProjectVaultRuntimeSnapshot {
        throw ProjectVaultRuntimeError.unavailable
    }

    func restoreAndOpen(snapshot: ProjectVaultRuntimeSnapshot) async throws -> VaultRestoreRecord {
        throw ProjectVaultRuntimeError.unavailable
    }

    func recoverAtLaunch() async {
        recoveries += 1
        recovered.signal()
    }
}
