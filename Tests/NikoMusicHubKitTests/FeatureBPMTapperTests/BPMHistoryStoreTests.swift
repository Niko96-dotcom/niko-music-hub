import NikoMusicHubKit
import XCTest

final class BPMHistoryStoreTests: XCTestCase {
    func testStartsEmpty() throws {
        let store = makeStore(reset: true)

        XCTAssertEqual(try store.listEntries(), [])
    }

    func testAddEntryQuarantinesCorruptBytesThenSavesFresh() throws {
        let (store, preferences, _) = makeCorruptStore()
        let entry = BPMHistoryEntry(
            bpm: 128.0,
            rawTappedBPM: 128.0,
            adjustment: .original,
            timestamp: Date(timeIntervalSince1970: 10)
        )

        // Must not trap: the save succeeds on a fresh history.
        try store.addEntry(entry)

        XCTAssertEqual(try store.listEntries(), [entry])
        XCTAssertEqual(
            preferences.data(forKey: store.corruptBackupKey),
            Data("{not-json".utf8),
            "bad bytes must be preserved under the quarantine key"
        )
    }

    func testClearEntriesRemovesCorruptDataWithoutDecoding() throws {
        let (store, preferences, key) = makeCorruptStore()

        XCTAssertNoThrow(try store.clearEntries())

        XCTAssertNil(preferences.data(forKey: key))
        XCTAssertEqual(try store.listEntries(), [])
    }

    func testClearEntriesPreservesExactBadBytesUnderBackupKey() throws {
        let (store, preferences, key) = makeCorruptStore()
        let badBytes = Data("{not-json".utf8)

        try store.clearEntries()

        XCTAssertNil(preferences.data(forKey: key), "live malformed key must be removed after backup")
        XCTAssertEqual(
            preferences.data(forKey: store.corruptBackupKey),
            badBytes,
            "exact malformed bytes must survive under the quarantine key"
        )
        XCTAssertEqual(try store.listEntries(), [])
    }

    func testAddEntryKeepsCorruptLiveBytesWhenBackupCannotBeVerified() {
        let badBytes = Data("{not-json".utf8)
        let key = "outsideCubaseHub.bpmHistory"
        let preferences = BackupDroppingPreferences(liveKey: key, liveData: badBytes)
        let store = UserDefaultsBPMHistoryStore(preferences: preferences)

        XCTAssertThrowsError(try store.addEntry(BPMHistoryEntry(bpm: 120, rawTappedBPM: 120, adjustment: .original))) { error in
            XCTAssertEqual(error as? BPMHistoryStoreError, .corruptBackupFailed)
        }
        XCTAssertEqual(preferences.data(forKey: key), badBytes)
    }

    private func makeStore(
        suiteName: String = UUID().uuidString,
        reset: Bool = false
    ) -> UserDefaultsBPMHistoryStore {
        let userDefaults = UserDefaults(suiteName: suiteName)!
        if reset {
            userDefaults.removePersistentDomain(forName: suiteName)
        }
        return UserDefaultsBPMHistoryStore(userDefaults: userDefaults)
    }

    private func uniqueSuiteName() -> String {
        "OutsideCubaseHubBPMHistoryTests.\(UUID().uuidString)"
    }

    /// An isolated preference store pre-seeded with invalid history bytes.
    private func makeCorruptStore() -> (
        store: UserDefaultsBPMHistoryStore,
        preferences: UserDefaultsPreferenceStore,
        key: String
    ) {
        let suiteName = uniqueSuiteName()
        let userDefaults = UserDefaults(suiteName: suiteName)!
        userDefaults.removePersistentDomain(forName: suiteName)
        let preferences = UserDefaultsPreferenceStore(userDefaults: userDefaults)
        let key = "outsideCubaseHub.bpmHistory"
        preferences.set(Data("{not-json".utf8), forKey: key)
        return (UserDefaultsBPMHistoryStore(preferences: preferences), preferences, key)
    }
}

/// In-memory preferences that drop writes to the quarantine backup key, so a
/// failed preservation can be exercised without touching UserDefaults.
private final class BackupDroppingPreferences: PreferenceStore, @unchecked Sendable {
    private var datas: [String: Data] = [:]
    private let backupSuffix = ".corruptBackup"

    init(liveKey: String, liveData: Data) {
        datas[liveKey] = liveData
    }

    func bool(forKey key: String) -> Bool? { nil }
    func set(_ value: Bool, forKey key: String) {}
    func data(forKey key: String) -> Data? { datas[key] }
    func set(_ data: Data, forKey key: String) {
        // Simulate a preservation failure: live writes work, backup writes drop.
        if key.hasSuffix(backupSuffix) { return }
        datas[key] = data
    }
    func string(forKey key: String) -> String? { nil }
    func set(_ value: String, forKey key: String) {}
    func removeObject(forKey key: String) { datas.removeValue(forKey: key) }
}
