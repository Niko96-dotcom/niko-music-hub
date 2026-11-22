import Combine
import Foundation

/// `@unchecked`: `UserDefaults` (documented thread-safe) and the Combine subject are not `Sendable`; reads and writes of the stored JSON run under `serializationLock`, and `send` runs outside it.
/// So two saves at once can send in the reverse order of what was stored; `AppSettingsObserver` reads the store
/// again on each notice, so it ends on the last save.
public struct UserDefaultsSettingsStore: SettingsStore, @unchecked Sendable {
    public static let defaultOutputFolderDisplayPath = "~/Music/Niko Music Hub/Inbox"
    private static let serializationLock = NSLock()

    private let userDefaults: UserDefaults
    private let key: String
    /// Shared by every copy of this store value, so all consumers of the same
    /// defaults suite see the same change stream.
    private let changeSubject = PassthroughSubject<AppSettings, Never>()

    public var settingsChanges: AnyPublisher<AppSettings, Never> {
        changeSubject.eraseToAnyPublisher()
    }

    public init(
        userDefaults: UserDefaults,
        key: String = "nikoMusicHub.settings"
    ) {
        self.userDefaults = userDefaults
        self.key = key
    }

    public func loadSettings() throws -> AppSettings {
        try Self.serializationLock.withLock {
            try loadSettingsLocked()
        }
    }

    private func loadSettingsLocked() throws -> AppSettings {
        guard let data = userDefaults.data(forKey: key) else {
            return .default
        }

        let settings = try JSONDecoder().decode(AppSettings.self, from: data)
        if Self.needsTypedRootMigration(data) {
            try saveSettingsLocked(settings)
        }
        return settings
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try Self.serializationLock.withLock {
            try saveSettingsLocked(settings)
        }
        // Outside the lock: a synchronous subscriber may call back into the store.
        changeSubject.send(settings)
    }

    /// `synchronize()` reported that the suite did not write the saved value to its file.
    public struct SynchronizeFailed: Error, Equatable, Sendable {}

    /// The save for a caller that reports success only for settings that reached
    /// the suite's file (opening a recovery copy). `saveSettings` does not look
    /// at what `synchronize()` returns, and a value that was not written still
    /// reads back from the suite's cache.
    public func saveSettingsRequiringSynchronize(_ settings: AppSettings) throws {
        let synchronized = try Self.serializationLock.withLock {
            try storeAndSynchronizeLocked(settings)
        }
        guard synchronized else { throw SynchronizeFailed() }
        changeSubject.send(settings)
    }

    private func saveSettingsLocked(_ settings: AppSettings) throws {
        _ = try storeAndSynchronizeLocked(settings)
    }

    /// Returns what `synchronize()` reported.
    private func storeAndSynchronizeLocked(_ settings: AppSettings) throws -> Bool {
        let data = try JSONEncoder().encode(settings)
        userDefaults.set(data, forKey: key)
        return userDefaults.synchronize()
    }

    public func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        let saved = try Self.serializationLock.withLock {
            var settings = try loadSettingsLocked()
            update(&settings)
            try saveSettingsLocked(settings)
            return settings
        }
        changeSubject.send(saved)
    }

    /// True when stored settings exist but no longer decode.
    public func storedSettingsNeedRepair() -> Bool {
        Self.serializationLock.withLock {
            guard let data = userDefaults.data(forKey: key) else { return false }
            return (try? JSONDecoder().decode(AppSettings.self, from: data)) == nil
        }
    }

    /// Explicit repair (D1). Under the same lock as every other write: read
    /// the raw blob, write and verify the backup, then save the salvage. A
    /// healthy or missing blob is left alone and nothing is backed up: nil.
    /// Throws `SettingsRepairError.backupFailed` before changing anything when
    /// the backup cannot be written and read back.
    public func repairStoredSettings(backupDirectory: URL, now: Date = Date()) throws -> SettingsRepairOutcome? {
        let outcome: SettingsRepairOutcome? = try Self.serializationLock.withLock {
            guard let data = userDefaults.data(forKey: key),
                  (try? JSONDecoder().decode(AppSettings.self, from: data)) == nil
            else { return nil }
            let backupURL = try SettingsBackupWriter.write(data, to: backupDirectory, now: now)
            let salvage = SettingsSalvage.salvage(data)
            try saveSettingsLocked(salvage.settings)
            return SettingsRepairOutcome(
                settings: salvage.settings,
                resetFields: salvage.resetFields,
                droppedArchiveFolderCount: salvage.droppedArchiveFolderCount,
                vaultRemovalPaused: salvage.vaultRemovalPaused,
                backupURL: backupURL
            )
        }
        if let outcome {
            changeSubject.send(outcome.settings)
        }
        return outcome
    }

    private static func needsTypedRootMigration(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object["musicRoots"] == nil && object["archiveRoots"] != nil
    }
}
