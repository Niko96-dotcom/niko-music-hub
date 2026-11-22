import NikoMusicHubKit
import Combine
import Foundation
import NikoMusicCore
import XCTest

/// `AppSettings` values and the observer that mirrors the stored ones.
@MainActor
final class AppSettingsTests: XCTestCase {
    func testArchiveRootsSetterToleratesDuplicateScanOnlyRoots() {
        let path = "/Volumes/Music/Archive"
        var settings = AppSettings.default
        settings.musicRoots = [
            StoredMusicRoot(role: .scanOnly, url: URL(fileURLWithPath: path, isDirectory: true)),
            StoredMusicRoot(role: .scanOnly, url: URL(fileURLWithPath: path, isDirectory: true)),
            StoredMusicRoot(role: .active, url: URL(fileURLWithPath: "/Volumes/Music/Active", isDirectory: true)),
        ]

        // Previously trapped in Dictionary(uniqueKeysWithValues:) on the duplicate path.
        settings.archiveRoots = [StoredArchiveRoot(path: path)]

        let scanRoots = settings.musicRoots.filter { $0.role == .scanOnly }
        XCTAssertEqual(scanRoots.count, 1)
        XCTAssertEqual(settings.musicRoots.filter { $0.role == .active }.count, 1, "Vault roots are retained")
        XCTAssertEqual(settings.archiveRoots.map(\.path), [path])
    }

    func testArchiveRootsSetterKeepsExistingBookmarkForSamePath() {
        let path = "/Volumes/Music/Archive"
        let bookmark = Data("bookmark".utf8)
        var settings = AppSettings.default
        settings.musicRoots = [
            StoredMusicRoot(
                role: .scanOnly,
                url: URL(fileURLWithPath: path, isDirectory: true),
                securityScopedBookmark: bookmark
            ),
        ]

        settings.archiveRoots = [StoredArchiveRoot(path: path)]

        XCTAssertEqual(settings.musicRoots.first?.securityScopedBookmark, bookmark)
    }

    // MARK: - Observer order

    /// `UserDefaultsSettingsStore` sends a change outside its lock, so when two saves run at once the older
    /// save's notice can arrive after the newer one's. The mirror must still end on what is stored.
    func testAnOlderNoticeThatArrivesLastLeavesTheLastSaveShown() async {
        var older = AppSettings.default
        older.maxRecordingDurationMinutes = 30
        var newer = AppSettings.default
        newer.maxRecordingDurationMinutes = 45
        let store = NoticeOrderSettingsStore(stored: .default)
        let observer = AppSettingsObserver(store: store)

        store.persist(older)
        store.persist(newer)
        store.notify(newer)
        store.notify(older)
        await Self.mainQueueDelivered()

        XCTAssertEqual(observer.settings.maxRecordingDurationMinutes, 45)
    }

    func testANoticeStillShowsTheSavedSettings() async {
        var saved = AppSettings.default
        saved.maxRecordingDurationMinutes = 45
        let store = NoticeOrderSettingsStore(stored: .default)
        let observer = AppSettingsObserver(store: store)

        store.persist(saved)
        store.notify(saved)
        await Self.mainQueueDelivered()

        XCTAssertEqual(observer.settings, saved)
    }

    /// The observer receives on the main queue; a block queued after both notices runs after their delivery.
    private static func mainQueueDelivered() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

/// A store whose writes and notices the test orders by hand.
private final class NoticeOrderSettingsStore: SettingsStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: AppSettings
    private let changes = PassthroughSubject<AppSettings, Never>()

    init(stored: AppSettings) {
        self.stored = stored
    }

    var settingsChanges: AnyPublisher<AppSettings, Never> { changes.eraseToAnyPublisher() }

    func loadSettings() throws -> AppSettings { lock.withLock { stored } }

    func saveSettings(_ settings: AppSettings) throws { persist(settings) }

    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        lock.withLock { update(&stored) }
    }

    func persist(_ settings: AppSettings) { lock.withLock { stored = settings } }

    func notify(_ settings: AppSettings) { changes.send(settings) }
}
