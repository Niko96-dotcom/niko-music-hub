import CryptoKit
import Darwin
import Foundation
import SQLite3

/// Database export and install for recovery bundles.
///
/// Both end in the same steps on ONE file inside an owned staging folder: a
/// single SHA-256, a read-only `PRAGMA integrity_check`, and a move to the
/// destination that never replaces. The live database is never raw-copied (SQLite
/// online backup, normalized to a standalone DELETE-mode file), a source is only
/// read, and a failure removes only what this call created.
public extension SQLiteArchiveDatabase {
    enum BackupError: Error, Equatable, Sendable {
        case destinationOccupied(String)
        case destinationIsSymlink(String)
        case backupFailed(String)
        case busy(String)
        case checksumMismatch(expected: String, actual: String)
        case integrityFailed(String)
        case ioFailed(String)
    }

    /// The two system calls of the promotion, each returning 0 or the errno. Tests
    /// replace them to stand for a volume without `RENAME_EXCL`, a destination
    /// that appears in the last instant, a failed sync or a damaged copy.
    internal struct BackupSystemCalls {
        var rename: (_ staged: String, _ destination: String) -> Int32 = {
            Darwin.renamex_np($0, $1, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
        var sync: (_ descriptor: Int32) -> Int32 = {
            Darwin.fcntl($0, F_FULLFSYNC) == 0 || Darwin.fsync($0) == 0 ? 0 : errno
        }
    }

    /// Exports a consistent standalone copy of the live database, including
    /// un-checkpointed WAL frames, and returns the SHA-256 of the promoted file.
    /// `destinationURL` must not exist.
    @discardableResult
    func backup(to destinationURL: URL) throws -> String {
        try backup(to: destinationURL, calls: BackupSystemCalls())
    }

    @discardableResult
    internal func backup(to destinationURL: URL, calls: BackupSystemCalls) throws -> String {
        try Self.stageVerifyPromote(to: destinationURL, expectedSHA256: nil, calls: calls) { staged in
            let descriptor = Darwin.open(staged.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, mode_t(0o600))
            guard descriptor >= 0, Darwin.close(descriptor) == 0 else {
                throw BackupError.ioFailed("cannot create staging file \(staged.path) (errno \(errno))")
            }
            try withConnection { source in try Self.exportLiveDatabase(source, to: staged) }
        }
    }

    /// Installs a copy of the standalone database file at `sourceURL` (a recovery
    /// bundle's) as `destinationURL`, which must not exist. The copy must hash to
    /// `expectedSHA256` and pass the integrity check before it moves.
    static func installVerifiedCopy(of sourceURL: URL, to destinationURL: URL, expectedSHA256: String) throws {
        try installVerifiedCopy(of: sourceURL, to: destinationURL, expectedSHA256: expectedSHA256, calls: BackupSystemCalls())
    }

    internal static func installVerifiedCopy(
        of sourceURL: URL, to destinationURL: URL, expectedSHA256: String, calls: BackupSystemCalls
    ) throws {
        _ = try stageVerifyPromote(to: destinationURL, expectedSHA256: expectedSHA256, calls: calls) { staged in
            try exclusiveCopy(from: sourceURL, to: staged, expectedSHA256: nil, sync: calls.sync)
        }
    }

    /// Read-only check of a quiescent file, never a live database: a regular file
    /// and no symlink, no sidecars, a DELETE-mode header (so no WAL content is
    /// consumed), opened immutable (so no sidecar is created), `integrity_check`
    /// ok, and the archive tables present.
    static func verifyBackupFileIntegrity(at url: URL) throws {
        let name = url.lastPathComponent
        guard entryType(url.path) == S_IFREG else { throw BackupError.integrityFailed("not a regular file: \(name)") }
        try rejectSidecars(of: url)
        let header = try? openForReading(url).read(upToCount: 100)
        guard let header, header.count >= 100, header[18] == 1, header[19] == 1 else {
            throw BackupError.integrityFailed("not a standalone DELETE-mode database: \(name)")
        }
        // Only unreserved characters and "/" pass, so nothing in the path can split it from "?immutable=1".
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~/")
        let uri = "file:\(url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path)?immutable=1"
        var opened: OpaquePointer?
        guard sqlite3_open_v2(uri, &opened, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK, let db = opened else {
            sqlite3_close(opened)
            throw BackupError.integrityFailed("cannot open \(name) read-only")
        }
        var isOpen = true
        defer { if isOpen { sqlite3_close(db) } }
        let check = try textRows(db, "PRAGMA integrity_check;")
        guard check.count == 1, check[0].caseInsensitiveCompare("ok") == .orderedSame else {
            throw BackupError.integrityFailed(check.first ?? "integrity check returned no status row")
        }
        // Minimal app-database identity: every archive database carries the snapshot tables.
        let tables = Set(try textRows(db, "SELECT name FROM sqlite_master WHERE type='table';"))
        guard tables.isSuperset(of: ["archive_snapshot_meta", "archive_snapshot_song"]) else {
            throw BackupError.integrityFailed("not an archive database (missing expected tables)")
        }
        try rejectSidecars(of: url)
        isOpen = false
        guard sqlite3_close(db) == SQLITE_OK else {
            throw BackupError.integrityFailed("cannot close the read-only handle for \(name)")
        }
    }

    // MARK: - Stage, verify, promote

    /// The shared end of both paths. `fill` writes the candidate into a new file
    /// in an owned staging folder beside the destination. The hash and the
    /// integrity check read that file, and that file is what moves.
    private static func stageVerifyPromote(
        to destinationURL: URL, expectedSHA256: String?, calls: BackupSystemCalls, fill: (URL) throws -> Void
    ) throws -> String {
        let parent = destinationURL.deletingLastPathComponent()
        let stagingDirectory = parent.appendingPathComponent(
            destinationURL.lastPathComponent + ".staging-\(UUID().uuidString)", isDirectory: true
        )
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if entryType(destinationURL.path) != nil { throw occupied(destinationURL) }
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: false)
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.ioFailed("cannot prepare staging beside \(destinationURL.path): \(error)")
        }
        // Owned: created here under a new name. After the move it is empty;
        // after a copy or a failure it holds only this call's files.
        defer { try? FileManager.default.removeItem(at: stagingDirectory) }
        let staged = stagingDirectory.appendingPathComponent(destinationURL.lastPathComponent, isDirectory: false)
        try fill(staged)
        // Empty helpers of a closed DELETE-mode file. A `-wal` holds data and fails the check below.
        for suffix in ["-shm", "-journal"] where entryType(staged.path + suffix) == S_IFREG {
            try? FileManager.default.removeItem(atPath: staged.path + suffix)
        }
        let digest = try sha256Hex(of: openForReading(staged))
        if let expectedSHA256, digest != expectedSHA256.lowercased() {
            throw BackupError.checksumMismatch(expected: expectedSHA256, actual: digest)
        }
        try verifyBackupFileIntegrity(at: staged)
        try rejectSidecars(of: destinationURL)
        try promote(staged, to: destinationURL, digest: digest, calls: calls)
        do {
            try rejectSidecars(of: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL) // created by the promotion above
            throw error
        }
        return digest
    }

    /// A move that never replaces (`RENAME_EXCL`). Where the volume has none
    /// (exFAT, FAT, SMB): an exclusive-create copy, synced, that must hash like
    /// the staged file. An existing destination is never overwritten.
    private static func promote(_ staged: URL, to destination: URL, digest: String, calls: BackupSystemCalls) throws {
        let renameError = calls.rename(staged.path, destination.path)
        guard renameError != 0 else { return }
        if renameError == EEXIST { throw occupied(destination) }
        guard [ENOTSUP, EOPNOTSUPP, EINVAL, EXDEV].contains(renameError) else {
            throw BackupError.ioFailed("cannot promote backup to \(destination.path) (errno \(renameError))")
        }
        try exclusiveCopy(from: staged, to: destination, expectedSHA256: digest, sync: calls.sync)
    }

    private static func exclusiveCopy(
        from source: URL, to destination: URL, expectedSHA256: String?, sync: (Int32) -> Int32
    ) throws {
        let input = try openForReading(source)
        let descriptor = Darwin.open(destination.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else {
            let code = errno
            throw code == EEXIST ? occupied(destination) : BackupError.ioFailed("cannot create \(destination.path) (errno \(code))")
        }
        // Created exclusively here, so it is owned: removed when the copy does not complete or verify.
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
            let syncError = sync(descriptor)
            guard syncError == 0 else { throw BackupError.ioFailed("cannot sync \(destination.path) (errno \(syncError))") }
            if let expectedSHA256, try sha256Hex(of: output) != expectedSHA256 {
                throw BackupError.integrityFailed("the copy at \(destination.lastPathComponent) differs from the verified staged file")
            }
            try output.close()
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: destination)
            throw (error as? BackupError) ?? BackupError.ioFailed("cannot copy to \(destination.path): \(error)")
        }
    }

    /// SQLite online backup of the live connection into the empty file `staged`,
    /// then checkpointed and switched to DELETE mode (header 1,1) so the file
    /// needs no sidecars, then really closed.
    private static func exportLiveDatabase(_ source: OpaquePointer, to staged: URL) throws {
        var opened: OpaquePointer?
        guard sqlite3_open(staged.path, &opened) == SQLITE_OK, let destination = opened else {
            let detail = opened.flatMap { sqlite3_errmsg($0) }.map { String(cString: $0) } ?? "cannot open staging file"
            sqlite3_close(opened)
            throw BackupError.backupFailed(detail)
        }
        var isOpen = true
        defer { if isOpen { sqlite3_close(destination) } }
        func detail() -> String { String(cString: sqlite3_errmsg(destination)) }
        sqlite3_busy_timeout(destination, 5_000)
        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw BackupError.backupFailed(detail())
        }
        var busyRetries = 0
        var step = sqlite3_backup_step(backup, -1)
        while step != SQLITE_DONE {
            if step == SQLITE_BUSY || step == SQLITE_LOCKED {
                busyRetries += 1
                guard busyRetries <= 100 else {
                    sqlite3_backup_finish(backup)
                    throw BackupError.busy("backup step remained busy/locked after \(CountCopy.count(100, "retry", plural: "retries")): \(detail())")
                }
                _ = Darwin.usleep(5_000)
            } else if step != SQLITE_OK {
                let message = detail()
                sqlite3_backup_finish(backup)
                throw BackupError.backupFailed("backup step failed (\(step)): \(message)")
            }
            step = sqlite3_backup_step(backup, -1)
        }
        let finish = sqlite3_backup_finish(backup)
        guard finish == SQLITE_OK else { throw BackupError.backupFailed("backup finish failed (\(finish)): \(detail())") }
        sqlite3_exec(destination, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
        guard sqlite3_exec(destination, "PRAGMA journal_mode=DELETE;", nil, nil, nil) == SQLITE_OK else {
            throw BackupError.backupFailed(detail())
        }
        // A BUSY close would leave the connection open: fail instead of promoting under a live handle.
        isOpen = false
        let closeResult = sqlite3_close(destination)
        guard closeResult == SQLITE_OK else {
            throw BackupError.backupFailed("cannot close the staging database (sqlite3_close rc \(closeResult))")
        }
    }

    // MARK: - Helpers

    /// `S_IFREG`, `S_IFLNK`, … of the entry itself (a symlink is not followed), or nil when there is none.
    private static func entryType(_ path: String) -> mode_t? {
        var info = stat()
        return Darwin.lstat(path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }

    /// The refusal for a destination that exists.
    private static func occupied(_ destination: URL) -> BackupError {
        entryType(destination.path) == S_IFLNK ? .destinationIsSymlink(destination.path) : .destinationOccupied(destination.path)
    }

    private static func rejectSidecars(of url: URL) throws {
        for suffix in ["-wal", "-shm", "-journal"] where entryType(url.path + suffix) != nil {
            throw BackupError.integrityFailed("unexpected sidecar \(url.lastPathComponent)\(suffix)")
        }
    }

    /// Never follows a symlink.
    private static func openForReading(_ url: URL) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { throw BackupError.ioFailed("cannot read \(url.path) (errno \(errno))") }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// The SHA-256 of everything the open file holds, read through `handle` from the start.
    private static func sha256Hex(of handle: FileHandle) throws -> String {
        do {
            try handle.seek(toOffset: 0)
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            throw BackupError.ioFailed("cannot hash the staged file: \(error)")
        }
    }

    /// Column 0 of every row, as text.
    private static func textRows(_ db: OpaquePointer, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw BackupError.integrityFailed(String(cString: sqlite3_errmsg(db)))
        }
        var rows: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            case SQLITE_DONE: return rows
            default: throw BackupError.integrityFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
