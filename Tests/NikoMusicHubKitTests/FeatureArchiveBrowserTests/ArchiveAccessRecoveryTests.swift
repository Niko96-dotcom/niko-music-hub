@testable import NikoMusicHubKit
import NikoMusicCore
import XCTest

@MainActor
final class ArchiveAccessRecoveryTests: XCTestCase {
    func testStaleBookmarkShowsAccessRecoveryNotEmptyLibrary() throws {
        let fixture = try IsolatedArchiveSettingsFixture()
        defer { fixture.tearDown() }

        let rootID = UUID()
        let stored = StoredMusicRoot(
            id: rootID,
            role: .scanOnly,
            displayName: "Fixture Archive",
            pathFallback: fixture.nonMusicVaultPath,
            securityScopedBookmark: Data([0x00, 0x01, 0x02])
        )
        try fixture.store.updateSettings { settings in
            settings.musicRoots = [stored]
            settings.archiveOnboardingCompleted = true
        }

        let viewModel = fixture.makeViewModel()

        XCTAssertTrue(viewModel.roots.isEmpty)
        XCTAssertTrue(viewModel.songs.isEmpty)
        XCTAssertFalse(viewModel.needsFirstRunOnboarding)
        XCTAssertNotNil(viewModel.archiveAccessFailure)
        XCTAssertEqual(viewModel.archiveAccessFailure?.displayName, "Fixture Archive")
        XCTAssertEqual(viewModel.archiveAccessFailure?.storedRootID, rootID)
        XCTAssertFalse(viewModel.archiveAccessFailure?.reason.isEmpty ?? true)
        XCTAssertTrue(viewModel.showsArchiveAccessRecovery)
        let recoveryMessage = try XCTUnwrap(viewModel.archiveAccessFailure?.recoveryMessage)
        XCTAssertTrue(recoveryMessage.hasPrefix("Niko Music Hub could not open “Fixture Archive”."))
        XCTAssertTrue(recoveryMessage.contains("Grant access again to scan this folder."))
        XCTAssertTrue(recoveryMessage.contains("Songs already in the catalog stay on disk; they are hidden until access is restored."))
        XCTAssertEqual(
            viewModel.persistenceWarningMessage,
            "Archive root access could not be restored: Fixture Archive."
        )
        XCTAssertFalse(viewModel.retryStoredArchiveAccess())
        XCTAssertTrue(viewModel.showsArchiveAccessRecovery)
        XCTAssertEqual(viewModel.storedArchiveAccessDirectory()?.path, fixture.nonMusicVaultPath)
    }

    func testBookmarkKeyMatchesCanonicalRootForSymlinkedTemporaryPath() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("nmh-004-symlink", isDirectory: true)
        XCTAssertEqual(
            ArchiveScanList.canonicalPath(for: url),
            ArchiveRootDisplayPolicy.storedRoots(from: [url]).first?.path
        )
    }

    func testFirstRunRemainsWhenNoStoredRoot() throws {
        let fixture = try IsolatedArchiveSettingsFixture()
        defer { fixture.tearDown() }

        let viewModel = fixture.makeViewModel()
        XCTAssertTrue(viewModel.roots.isEmpty)
        XCTAssertNil(viewModel.archiveAccessFailure)
        XCTAssertFalse(viewModel.showsArchiveAccessRecovery)
        XCTAssertTrue(viewModel.needsFirstRunOnboarding)
    }

    func testUserFacingReasonForStaleAndMissingBookmarks() {
        XCTAssertEqual(
            ArchiveLibraryStore.userFacingArchiveAccessReason(from: SecurityScopedBookmarkError.staleBookmark),
            "Saved folder access is out of date."
        )
        XCTAssertEqual(
            ArchiveLibraryStore.userFacingArchiveAccessReason(from: SecurityScopedBookmarkError.missingBookmark),
            "Saved folder access is missing."
        )
    }
}

private struct IsolatedArchiveSettingsFixture {
    let suiteName: String
    let store: UserDefaultsSettingsStore
    let runtime: MusicHubRuntimeEnvironment
    let nonMusicVaultPath: String
    private let userDefaults: UserDefaults

    init() throws {
        unsetenv("NIKO_MUSIC_HUB_FIXTURE_ROOT")
        unsetenv("NIKO_MUSIC_HUB_DEV_ARCHIVE_ROOT")
        suiteName = "FeatureArchiveBrowserTests.NMH004.\(UUID())"
        userDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        userDefaults.removePersistentDomain(forName: suiteName)
        store = UserDefaultsSettingsStore(userDefaults: userDefaults, key: "settings")
        runtime = MusicHubRuntimeEnvironment(environment: [
            MusicHubRuntimeEnvironment.settingsSuiteKey: suiteName,
        ])
        nonMusicVaultPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-004-not-a-music-vault-\(UUID().uuidString)", isDirectory: true)
            .path
    }

    @MainActor
    func makeViewModel(
        bookmarkProvider: any SecurityScopedBookmarkProviding = FoundationSecurityScopedBookmarks()
    ) -> ArchiveLibraryStore {
        ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: store),
            archiveRootWatcher: NoopArchiveRootWatcher(),
            runtime: runtime,
            bookmarkProvider: bookmarkProvider,
            scanOverride: { _ in ScanResult() }
        )
    }

    func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
    }
}
