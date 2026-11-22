import AppCore
import CryptoKit
import Darwin
import Foundation
import NikoMusicCore

/// Project Vault recovery copies (Settings ▸ Project Vault ▸ Recovery copy).
///
/// A recovery copy is a METADATA backup, never Vault content and never music
/// files: a bundle folder with `archive-database.sqlite` (a consistent online
/// backup as a standalone file), `app-settings.json` and `recovery-manifest.json`
/// (the bundle version and the SHA-256 of both files).
///
/// Export holds the cross-process Vault mutation lease the runtime holds, so no
/// Vault mutation interleaves. The settings and the database are each consistent
/// but not one transaction. The destination is never inside a music root.
///
/// Opening a copy never touches the current library and needs no healthy current
/// database. It validates the bundle and builds a NEW isolated library: a fresh
/// `NikoMusicHub.Recovered.<UUID>` settings suite and its
/// `Isolated/<suite>/archive-index.sqlite` (the layout `AppComposition` uses for
/// an isolated suite). The recovered settings keep Vault off until the person
/// turns it on. Nothing that exists is overwritten, the bundle is only read, and
/// launching the recovered library is the app target's step.
public struct ProjectVaultRecoveredLibrary: Sendable, Equatable {
    /// The fresh isolated defaults suite that holds the recovered settings.
    public let settingsSuiteName: String
    /// `Isolated/<suite>`, which holds the recovered `archive-index.sqlite`.
    public let supportDirectoryURL: URL
    public let databaseURL: URL
    /// The recovered settings: Vault off and paused, identities preserved.
    public let settings: AppSettings
}

public enum ProjectVaultRecoveryError: Error, Equatable, Sendable {
    /// Another Project Vault operation holds the mutation lease; retry later.
    case vaultBusy
    /// The current settings could not be read, so no export was made.
    case settingsUnreadable(String)
    /// The chosen export location is inside a configured music root.
    case destinationInsideMusicRoot
    case bundleOccupied(String)
    case databaseBackupFailed(String)
    case bundleNotFound(String)
    case manifestInvalid(String)
    case unsupportedVersion(Int)
    case checksumMismatch(file: String, expected: String, actual: String)
    case settingsSchemaInvalid(String)
    case databaseIntegrityFailed(String)
    case recoveredSuiteUnavailable
    case recoveryDestinationOccupied(String)
    /// The fresh suite reported that it did not write the recovered settings, or
    /// did not give them back after the save, so a recovered library would start
    /// with other settings. The bundle is untouched.
    case recoveredSettingsNotSaved(String)
    case ioFailed(String)
}

public struct ProjectVaultRecoveryService: Sendable {
    /// Returns (creating if needed) the defaults of an isolated suite. Tests inject it so only fixture suites are touched.
    public typealias DefaultsProvider = @Sendable (String) -> UserDefaults?

    public static let recoveredSuitePrefix = "NikoMusicHub.Recovered."
    /// The database file name the app expects inside an isolated support directory.
    public static let recoveredDatabaseFileName = "archive-index.sqlite"
    static let bundleVersion = 1
    static let databaseFileName = "archive-database.sqlite"
    static let settingsFileName = "app-settings.json"
    static let manifestFileName = "recovery-manifest.json"
    private static let scopeNote = "METADATA backup only. Vault file content must be backed up separately; not a replacement-Mac proof. Re-point paths and re-grant sandbox bookmarks on restore. Contains no deletion authorization. Recovered settings disable automation (isEnabled=false, automationEmergencyStop=true)."

    /// `recovery-manifest.json`. Its keys, like the file names above, are the bundle format: 1.9.1 wrote and reads them.
    private struct Manifest: Codable {
        var version: Int
        var createdAt: Date
        var files: [String: String]
        var note: String
    }

    private let database: SQLiteArchiveDatabase
    private let settingsStore: any SettingsStore

    public init(database: SQLiteArchiveDatabase, settingsStore: any SettingsStore) {
        self.database = database
        self.settingsStore = settingsStore
    }

    // MARK: - Export

    /// Exports a recovery bundle to `bundleURL`, which must not exist, under the
    /// runtime's Vault mutation lease (the `flock` file of
    /// `SQLiteVaultTransferStore.mutationLeaseURL`).
    public func exportRecoveryBundle(to bundleURL: URL) throws {
        let lease: ProjectVaultMutationFileLease
        do {
            lease = try ProjectVaultMutationFileLease(url: database.fileURL.appendingPathExtension("project-vault.lock"))
        } catch ProjectVaultRuntimeError.mutationInProgress {
            throw ProjectVaultRecoveryError.vaultBusy
        } catch {
            throw ProjectVaultRecoveryError.ioFailed("cannot claim Vault mutation lease: \(error)")
        }
        defer { lease.release() }
        let settings: AppSettings
        do {
            settings = try settingsStore.loadSettings()
        } catch {
            throw ProjectVaultRecoveryError.settingsUnreadable(String(describing: error))
        }
        // Music roots are read-only: a bundle inside one would show up as
        // project content on the next scan or Vault sweep.
        let outputGuard = ToolOutputGuard(settings: settings)
        do {
            try outputGuard.validate(bundleURL)
            try outputGuard.validate(bundleURL.deletingLastPathComponent())
        } catch {
            throw ProjectVaultRecoveryError.destinationInsideMusicRoot
        }
        try Self.writeBundle(database: database, settings: settings, to: bundleURL)
    }

    /// Writes the bundle folder. A failure withdraws only the files this call
    /// wrote, each only while its name still holds that file (device and inode),
    /// and the folder only while it is empty.
    static func writeBundle(database: SQLiteArchiveDatabase, settings: AppSettings, to bundleURL: URL) throws {
        do {
            try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: false)
        } catch {
            throw entryType(bundleURL) != nil
                ? ProjectVaultRecoveryError.bundleOccupied(bundleURL.path)
                : ProjectVaultRecoveryError.ioFailed("cannot create bundle directory \(bundleURL.path): \(error)")
        }
        var written: [SQLiteArchiveDatabase.PublishedFile] = []
        var completed = false
        defer {
            if !completed {
                written.forEach { $0.withdraw() }
                Darwin.rmdir(bundleURL.path)
            }
        }
        let databaseFile: SQLiteArchiveDatabase.PublishedFile
        do {
            // Its hash is of the exact file the backup verified and moved into place.
            databaseFile = try database.backup(to: bundleURL.appendingPathComponent(databaseFileName, isDirectory: false))
        } catch {
            throw ProjectVaultRecoveryError.databaseBackupFailed(String(describing: error))
        }
        written.append(databaseFile)
        do {
            // secondsSince1970 keeps the fractional seconds that ISO 8601 would cut.
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            encoder.dateEncodingStrategy = .secondsSince1970
            let settingsData = try encoder.encode(settings)
            let settingsURL = bundleURL.appendingPathComponent(settingsFileName, isDirectory: false)
            try settingsData.write(to: settingsURL, options: [.atomic])
            // Read back through one descriptor. Only a file that holds the bytes
            // written counts as written by this call; anything else is left.
            let settingsFile = try SQLiteArchiveDatabase.PublishedFile(regularFileAt: settingsURL)
            guard settingsFile.sha256 == sha256Hex(of: settingsData) else {
                throw ProjectVaultRecoveryError.ioFailed("settings file bytes differ from encoded bytes; left as it is: \(settingsURL.path)")
            }
            written.append(settingsFile)
            let manifest = Manifest(
                version: bundleVersion, createdAt: Date(),
                files: [databaseFileName: databaseFile.sha256, settingsFileName: settingsFile.sha256], note: scopeNote
            )
            try encoder.encode(manifest).write(
                to: bundleURL.appendingPathComponent(manifestFileName, isDirectory: false), options: [.atomic]
            )
        } catch let error as ProjectVaultRecoveryError {
            throw error
        } catch {
            throw ProjectVaultRecoveryError.ioFailed("cannot write the recovery bundle: \(error)")
        }
        completed = true
    }

    // MARK: - Import

    /// Validates the bundle at `bundleURL` and builds a NEW isolated library from it.
    public static func importRecoveredLibrary(
        from bundleURL: URL,
        supportBase: URL? = nil,
        defaultsProvider: DefaultsProvider? = nil,
        suiteName: String? = nil
    ) throws -> ProjectVaultRecoveredLibrary {
        let suiteName = suiteName ?? recoveredSuitePrefix + UUID().uuidString
        let defaults = defaultsProvider ?? { UserDefaults(suiteName: $0) }
        let directory = (supportBase ?? defaultSupportBase())
            .appendingPathComponent("Isolated", isDirectory: true)
            .appendingPathComponent(sanitizedPathComponent(suiteName), isDirectory: true)
        guard let suite = defaults(suiteName) else { throw ProjectVaultRecoveryError.recoveredSuiteUnavailable }
        // A fresh suite only: one that holds anything is refused, so recovered
        // settings never land in, or inherit from, settings that exist.
        if let domain = suite.persistentDomain(forName: suiteName), !domain.isEmpty {
            throw ProjectVaultRecoveryError.recoveryDestinationOccupied("settings suite occupied: \(suiteName)")
        }
        do {
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw ProjectVaultRecoveryError.ioFailed("cannot create isolated support parent: \(error)")
        }
        let staged = try stageBundle(from: bundleURL, into: directory)
        do {
            // A failed `synchronize()` ends the import: the value would still
            // read back from the suite's cache. Then the suite is asked again, as
            // the recovered library will ask it, before success is reported.
            try UserDefaultsSettingsStore(userDefaults: suite).saveSettingsRequiringSynchronize(staged.settings)
            guard let reopened = defaults(suiteName) else { throw ProjectVaultRecoveryError.recoveredSuiteUnavailable }
            let saved = try UserDefaultsSettingsStore(userDefaults: reopened).loadSettings()
            guard saved == staged.settings, !saved.vault.isEnabled, saved.vault.automationEmergencyStop else {
                throw ProjectVaultRecoveryError.ioFailed("the suite returned other settings than the ones saved")
            }
        } catch {
            // Only what this call created: its database copy while the name still
            // holds that file (device and inode), and its folder while empty.
            let left = staged.database.withdraw()
                ? "" : "; \(staged.database.url.path) could not be confirmed as the copy this call made and was left as it is"
            Darwin.rmdir(directory.path)
            throw ProjectVaultRecoveryError.recoveredSettingsNotSaved(String(describing: error) + left)
        }
        return ProjectVaultRecoveredLibrary(
            settingsSuiteName: suiteName, supportDirectoryURL: directory,
            databaseURL: staged.database.url, settings: staged.settings
        )
    }

    /// Validates the manifest and the settings of the bundle, then installs its
    /// database into the NEW folder `directory` under the name the app expects.
    /// Nothing is written before the manifest and the settings are valid, and
    /// the database is hashed and checked as the staged copy that is installed.
    static func stageBundle(
        from bundleURL: URL, into directory: URL
    ) throws -> (database: SQLiteArchiveDatabase.PublishedFile, settings: AppSettings) {
        typealias Failure = ProjectVaultRecoveryError
        guard entryType(bundleURL) == S_IFDIR else { throw Failure.bundleNotFound(bundleURL.path) }
        let manifestURL = bundleURL.appendingPathComponent(manifestFileName, isDirectory: false)
        let sourceDatabaseURL = bundleURL.appendingPathComponent(databaseFileName, isDirectory: false)
        let settingsURL = bundleURL.appendingPathComponent(settingsFileName, isDirectory: false)
        guard [manifestURL, sourceDatabaseURL, settingsURL].allSatisfy({ entryType($0) == S_IFREG }) else {
            throw Failure.manifestInvalid("bundle is missing expected files at \(bundleURL.path)")
        }
        // A sidecar says the database was opened after the export: the file alone may not be all of it.
        // The install below looks again once its copy is made.
        for suffix in ["-wal", "-shm", "-journal"] where entryType(URL(fileURLWithPath: sourceDatabaseURL.path + suffix)) != nil {
            throw Failure.databaseIntegrityFailed("unexpected sidecar \(databaseFileName)\(suffix)")
        }
        let manifestData: Data, settingsData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
            settingsData = try Data(contentsOf: settingsURL)
        } catch {
            throw Failure.ioFailed("cannot read the bundle: \(error)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let manifest = try? decoder.decode(Manifest.self, from: manifestData) else {
            throw Failure.manifestInvalid("cannot decode manifest")
        }
        guard manifest.version == bundleVersion else { throw Failure.unsupportedVersion(manifest.version) }
        guard let databaseDigest = manifest.files[databaseFileName], let settingsDigest = manifest.files[settingsFileName],
              [databaseDigest, settingsDigest].allSatisfy({ $0.count == 64 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } })
        else { throw Failure.manifestInvalid("manifest is missing file checksums") }
        let actualSettingsDigest = sha256Hex(of: settingsData)
        guard actualSettingsDigest == settingsDigest.lowercased() else {
            throw Failure.checksumMismatch(file: settingsFileName, expected: settingsDigest, actual: actualSettingsDigest)
        }
        // The hashed bytes are the decoded bytes. A payload without a `vault`
        // section is refused instead of read as default settings.
        guard let object = try? JSONSerialization.jsonObject(with: settingsData) as? [String: Any], object["vault"] != nil,
              var settings = try? decoder.decode(AppSettings.self, from: settingsData)
        else { throw Failure.settingsSchemaInvalid("cannot decode \(settingsFileName)") }
        // Vault stays off until the person turns it on.
        settings.vault.isEnabled = false
        settings.vault.automationEmergencyStop = true

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            throw entryType(directory) != nil
                ? Failure.recoveryDestinationOccupied(directory.path)
                : Failure.ioFailed("cannot create recovery destination \(directory.path): \(error)")
        }
        let databaseURL = directory.appendingPathComponent(recoveredDatabaseFileName, isDirectory: false)
        do {
            let database = try SQLiteArchiveDatabase.installVerifiedCopy(
                of: sourceDatabaseURL, to: databaseURL, expectedSHA256: databaseDigest
            )
            return (database, settings)
        } catch {
            Darwin.rmdir(directory.path) // created above; it goes only while it is empty
            switch error as? SQLiteArchiveDatabase.BackupError {
            case .checksumMismatch(let expected, let actual):
                throw Failure.checksumMismatch(file: databaseFileName, expected: expected, actual: actual)
            case .integrityFailed(let detail): throw Failure.databaseIntegrityFailed(detail)
            case .destinationOccupied(let path), .destinationIsSymlink(let path): throw Failure.recoveryDestinationOccupied(path)
            default: throw Failure.ioFailed("cannot stage the recovered database: \(error)")
            }
        }
    }

    // MARK: - Helpers

    public static func defaultSupportBase() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Niko Music Hub", isDirectory: true)
    }

    /// `S_IFDIR`, `S_IFREG`, … of the entry itself (a symlink is not followed), or nil when there is none.
    private static func entryType(_ url: URL) -> mode_t? {
        var info = stat()
        return Darwin.lstat(url.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    private static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The sanitization `AppComposition` applies to isolated suite directory
    /// names, so the recovered support directory matches the runtime layout.
    private static func sanitizedPathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let scalars = value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let sanitized = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: ".-"))
        return sanitized.isEmpty ? "isolated" : sanitized
    }
}
