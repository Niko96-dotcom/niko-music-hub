import CoreTestSupport
import CryptoKit
import Darwin
import Foundation
import SQLite3
import XCTest
@testable import NikoMusicCore

/// Bounded recovery-backend tests using disposable fixtures only.
///
/// Proves the online-backup export carries WAL-committed rows and every
/// workflow table, normalizes to standalone DELETE mode, rejects
/// occupied/symlink destinations, preserves the source on failure, and
/// round-trips through a reopened database.
final class SQLiteArchiveBackupTests: XCTestCase {
    func testBackupIncludesWALContentsAndAllWorkflowMetadata() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("archive-index.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        XCTAssertEqual(try database.journalMode().lowercased(), "wal")

        let indexStore = try SQLiteArchiveIndexStore(database: database)
        let metadataStore = try SQLiteSongUserMetadataStore(database: database)
        let collaboratorStore = try SQLiteCollaboratorStore(database: database)
        let transferStore = try SQLiteVaultTransferStore(database: database)
        // Project catalog stores complete the real on-disk schema so the
        // backup must carry every expected table, not just snapshots.
        _ = try SQLiteProjectCatalogStore(database: database)

        let song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/WAL Song", isDirectory: true),
            originalFolderName: "WAL Song",
            displayTitle: "WAL Song"
        )
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive/active"],
            songs: [song],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try indexStore.save(snapshot)
        // Workflow metadata: status + note must survive the export.
        try metadataStore.upsert(SongUserMetadata(
            songID: song.id,
            virtualTitle: "Virtual",
            appNote: "workflow note",
            workflowStatus: .prod
        ))
        let collaborator = Collaborator(displayName: "Jamie")
        try collaboratorStore.upsert(collaborator)
        let projectID = ProjectID()
        let transfer = VaultTransferRecord(
            projectID: projectID,
            sourceURL: root.appendingPathComponent("active/project"),
            stagingURL: root.appendingPathComponent("archive/.niko-staging/project"),
            destinationURL: root.appendingPathComponent("archive/generations/project"),
            state: .activeLocal,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        try transferStore.save(transfer)
        // Last write immediately before backup with no explicit checkpoint:
        // it is only durable via WAL, so its presence in the export proves
        // the online backup carried WAL contents (a raw file copy could miss it).
        try metadataStore.upsert(SongUserMetadata(songID: "/tmp/wal-tail", workflowStatus: .prod))

        let destinationURL = root.appendingPathComponent("archive-index.backup.sqlite", isDirectory: false)
        try database.backup(to: destinationURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationURL.path))
        try assertIntegrityOk(at: destinationURL)
        // Full expected real schema survives the export.
        let exportedTables = try tableNames(at: destinationURL)
        for expected in expectedArchiveTables {
            XCTAssertTrue(exportedTables.contains(expected), "backup is missing expected table \(expected)")
        }
        XCTAssertEqual(try headerBytes(at: destinationURL), [1, 1])

        let backupDatabase = try SQLiteArchiveDatabase(databaseURL: destinationURL)
        let backupIndex = try SQLiteArchiveIndexStore(database: backupDatabase)
        let backupMetadata = try SQLiteSongUserMetadataStore(database: backupDatabase)
        let backupCollaborators = try SQLiteCollaboratorStore(database: backupDatabase)
        let backupTransfers = try SQLiteVaultTransferStore(database: backupDatabase)

        XCTAssertEqual(try backupIndex.loadLatest(), snapshot)
        let loadedMetadata = try backupMetadata.loadAll()
        XCTAssertEqual(loadedMetadata[song.id]?.workflowStatus, .prod)
        XCTAssertEqual(loadedMetadata[song.id]?.appNote, "workflow note")
        XCTAssertEqual(loadedMetadata["/tmp/wal-tail"]?.workflowStatus, .prod)
        XCTAssertTrue(try backupCollaborators.loadAll().contains(where: { $0.id == collaborator.id }))
        let reloadedTransfer = try XCTUnwrap(try backupTransfers.record(id: transfer.id))
        XCTAssertEqual(reloadedTransfer.id, transfer.id)
        XCTAssertEqual(reloadedTransfer.projectID, transfer.projectID)
        XCTAssertEqual(reloadedTransfer.state, transfer.state)
        XCTAssertEqual(reloadedTransfer.sourceURL, transfer.sourceURL)
        XCTAssertEqual(reloadedTransfer.destinationURL, transfer.destinationURL)
    }

    func testBackupRejectsExistingDestinationAndPreservesSource() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [Song(
                folderPath: URL(fileURLWithPath: "/tmp/Keep", isDirectory: true),
                originalFolderName: "Keep",
                displayTitle: "Keep"
            )],
            scannedAt: Date(timeIntervalSince1970: 42)
        )
        try indexStore.save(snapshot)

        let occupiedURL = root.appendingPathComponent("occupied.sqlite", isDirectory: false)
        let occupant = Data("occupant".utf8)
        try occupant.write(to: occupiedURL)
        XCTAssertThrowsError(try database.backup(to: occupiedURL)) { error in
            guard let backupError = error as? SQLiteArchiveDatabase.BackupError else {
                return XCTFail("expected BackupError, got \(error)")
            }
            guard case .destinationOccupied = backupError else {
                return XCTFail("expected destinationOccupied, got \(backupError)")
            }
        }
        // Occupant untouched, source still readable, no sidecar partials created.
        XCTAssertEqual(try Data(contentsOf: occupiedURL), occupant)
        XCTAssertEqual(try indexStore.loadLatest(), snapshot)
        XCTAssertFalse(FileManager.default.fileExists(atPath: occupiedURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: occupiedURL.path + "-shm"))
    }

    func testBackupRejectsSymlinkDestination() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        try indexStore.save(ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [],
            scannedAt: Date(timeIntervalSince1970: 7)
        ))
        let targetURL = root.appendingPathComponent("target.sqlite", isDirectory: false)
        try Data("target".utf8).write(to: targetURL)
        let linkURL = root.appendingPathComponent("link.sqlite", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: targetURL.path)

        XCTAssertThrowsError(try database.backup(to: linkURL)) { error in
            guard let backupError = error as? SQLiteArchiveDatabase.BackupError else {
                return XCTFail("expected BackupError, got \(error)")
            }
            guard case .destinationIsSymlink = backupError else {
                return XCTFail("expected destinationIsSymlink, got \(backupError)")
            }
        }
        // Symlink target untouched and source still readable.
        XCTAssertEqual(try Data(contentsOf: targetURL), Data("target".utf8))
        XCTAssertNotNil(try indexStore.loadLatest())
    }

    func testBackupRejectsOccupiedDirectory() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        _ = try SQLiteArchiveIndexStore(database: database)
        let occupiedDir = root.appendingPathComponent("occupied-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: occupiedDir, withIntermediateDirectories: false)
        XCTAssertThrowsError(try database.backup(to: occupiedDir))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path))
    }

    func testBackupIsStandaloneDeleteAndReopens() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        // Initialize the remaining stores so the standalone copy must carry
        // the full real schema through WAL writes and reopening.
        _ = try SQLiteSongUserMetadataStore(database: database)
        _ = try SQLiteCollaboratorStore(database: database)
        _ = try SQLiteVaultTransferStore(database: database)
        _ = try SQLiteProjectCatalogStore(database: database)
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [Song(
                folderPath: URL(fileURLWithPath: "/tmp/Standalone", isDirectory: true),
                originalFolderName: "Standalone",
                displayTitle: "Standalone"
            )],
            scannedAt: Date(timeIntervalSince1970: 1_700_000_001)
        )
        try indexStore.save(snapshot)
        // Extra WAL write immediately before export with no checkpoint, so the
        // standalone copy must include WAL-committed content.
        try SQLiteSongUserMetadataStore(database: database).upsert(
            SongUserMetadata(songID: "/tmp/standalone-tail", workflowStatus: .prod)
        )
        let destinationURL = root.appendingPathComponent("standalone.sqlite", isDirectory: false)
        try database.backup(to: destinationURL)
        // Owned export normalized to standalone DELETE (header 1,1), no sidecars.
        XCTAssertEqual(try headerBytes(at: destinationURL), [1, 1])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-shm"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-journal"))
        for expected in expectedArchiveTables {
            XCTAssertTrue(
                try tableNames(at: destinationURL).contains(expected),
                "standalone backup is missing expected table \(expected)"
            )
        }
        // Immutable read-only validation creates no sidecars.
        try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-shm"))
        // Reopened as a live database the snapshot and WAL tail round-trip.
        let reopened = try SQLiteArchiveDatabase(databaseURL: destinationURL)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: reopened).loadLatest(), snapshot)
        XCTAssertEqual(
            try SQLiteSongUserMetadataStore(database: reopened).loadAll()["/tmp/standalone-tail"]?.workflowStatus,
            .prod
        )
    }

    func testBackupHandlesSpecialCharactersInDestinationPath() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        let indexStore = try SQLiteArchiveIndexStore(database: database)
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [],
            scannedAt: Date(timeIntervalSince1970: 9)
        )
        try indexStore.save(snapshot)
        // Spaces, "%", "#" and "?" exercise the immutable URI encoding: they
        // must never split the path from "?immutable=1" or create sidecars.
        let trickyDir = root.appendingPathComponent("dir with spaces #hash", isDirectory: true)
        try FileManager.default.createDirectory(at: trickyDir, withIntermediateDirectories: true)
        let destinationURL = trickyDir.appendingPathComponent("backup %?#.sqlite", isDirectory: false)
        try database.backup(to: destinationURL)
        XCTAssertEqual(try headerBytes(at: destinationURL), [1, 1])
        try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-shm"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path + "-journal"))
        let reopened = try SQLiteArchiveDatabase(databaseURL: destinationURL)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: reopened).loadLatest(), snapshot)
    }

    // MARK: - Stage, verify, promote

    /// The one SHA-256 is of the staged file: the file in the owned staging
    /// folder that the integrity check read and that the move then promotes.
    /// It is not the live source (WAL mode, other bytes), and the destination
    /// holds exactly the hashed bytes.
    func testBackupReturnsTheHashOfTheStagedFileItPromotes() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let (database, snapshot) = try seededDatabase(in: root)
        let destinationURL = root.appendingPathComponent("export.sqlite", isDirectory: false)
        let promoted = PromotionLog()
        var calls = SQLiteArchiveDatabase.BackupSystemCalls()
        calls.rename = { staged, destination in
            promoted.record(staged: staged, digest: Self.sha256Hex(atPath: staged), destinationExisted:
                FileManager.default.fileExists(atPath: destination))
            return Darwin.renamex_np(staged, destination, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }

        let digest = try database.backup(to: destinationURL, calls: calls).sha256

        XCTAssertEqual(promoted.staged.count, 1, "one promotion")
        let staged = URL(fileURLWithPath: try XCTUnwrap(promoted.staged.first))
        XCTAssertEqual(staged.lastPathComponent, "export.sqlite")
        XCTAssertTrue(staged.deletingLastPathComponent().lastPathComponent.hasPrefix("export.sqlite.staging-"),
            "the staged file sits in the owned staging folder: \(staged.path)")
        XCTAssertEqual(staged.deletingLastPathComponent().deletingLastPathComponent().path, root.path)
        XCTAssertEqual(promoted.destinationExisted, [false], "nothing is at the destination before the move")
        XCTAssertEqual(digest, promoted.digests.first, "the returned hash is the staged file's at the move")
        XCTAssertEqual(digest, Self.sha256Hex(atPath: destinationURL.path), "the destination is the hashed file")
        XCTAssertNotEqual(digest, Self.sha256Hex(atPath: database.fileURL.path), "the hash is not the live source's")
        XCTAssertEqual(try headerBytes(at: destinationURL), [1, 1])
        try assertNoStagingLeftovers(in: root)
        let reopened = try SQLiteArchiveDatabase(databaseURL: destinationURL)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: reopened).loadLatest(), snapshot)
    }

    /// The promotion is a no-replace move (the production `RENAME_EXCL` call
    /// runs here), and the copy that stands in for it creates exclusively. A
    /// file or a symlink that appears at the destination after it was found
    /// free, while the staged copy is written, is never overwritten.
    func testPromotionNeverReplacesADestinationThatAppearsInTheLastInstant() throws {
        for path in ["the exclusive rename", "the exclusive copy"] {
            for occupant in ["a file", "a symlink"] {
                let root = temporaryRoot()
                defer { removeTemporaryRoot(root) }
                let (database, _) = try seededDatabase(in: root)
                let sourceURL = root.appendingPathComponent("bundle.sqlite", isDirectory: false)
                let sourceDigest = try database.backup(to: sourceURL).sha256
                let destinationURL = root.appendingPathComponent("installed.sqlite", isDirectory: false)
                let targetURL = root.appendingPathComponent("target.txt", isDirectory: false)
                try Data("target".utf8).write(to: targetURL)
                var calls = SQLiteArchiveDatabase.BackupSystemCalls()
                let productionSync = calls.sync
                // The staged copy is synced after the destination was found
                // free and before the promotion: the occupant arrives there.
                calls.sync = { descriptor in
                    if occupant == "a file" {
                        FileManager.default.createFile(atPath: destinationURL.path, contents: Data("occupant".utf8))
                    } else {
                        try? FileManager.default.createSymbolicLink(atPath: destinationURL.path, withDestinationPath: targetURL.path)
                    }
                    return productionSync(descriptor)
                }
                if path == "the exclusive copy" { calls.rename = { _, _ in ENOTSUP } }

                XCTAssertThrowsError(try SQLiteArchiveDatabase.installVerifiedCopy(
                    of: sourceURL, to: destinationURL, expectedSHA256: sourceDigest, calls: calls
                ), "\(path), \(occupant)") { error in
                    XCTAssertEqual(
                        error as? SQLiteArchiveDatabase.BackupError,
                        occupant == "a file" ? .destinationOccupied(destinationURL.path) : .destinationIsSymlink(destinationURL.path),
                        "\(path), \(occupant)"
                    )
                }

                if occupant == "a file" {
                    XCTAssertEqual(try Data(contentsOf: destinationURL), Data("occupant".utf8), "\(path): the occupant is as it was")
                } else {
                    XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destinationURL.path), targetURL.path, path)
                }
                XCTAssertEqual(try Data(contentsOf: targetURL), Data("target".utf8), "\(path), \(occupant)")
                try assertNoStagingLeftovers(in: root)
                XCTAssertEqual(Self.sha256Hex(atPath: sourceURL.path), sourceDigest, "the source is as it was")
            }
        }
    }

    /// exFAT, FAT and SMB have no `RENAME_EXCL`. The copy that stands in is
    /// created exclusively, synced once, and holds exactly the bytes of the
    /// verified staged file.
    func testBackupCopiesWhereTheVolumeHasNoExclusiveRename() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let (database, snapshot) = try seededDatabase(in: root)
        let destinationURL = root.appendingPathComponent("copied.sqlite", isDirectory: false)
        let promoted = PromotionLog()
        let synced = PromotionLog()
        var calls = SQLiteArchiveDatabase.BackupSystemCalls()
        calls.rename = { staged, _ in
            promoted.record(staged: staged, digest: Self.sha256Hex(atPath: staged), destinationExisted: false)
            return ENOTSUP
        }
        calls.sync = { descriptor in
            synced.record(staged: "", digest: "", destinationExisted: false)
            return Darwin.fcntl(descriptor, F_FULLFSYNC) == 0 || Darwin.fsync(descriptor) == 0 ? 0 : errno
        }

        let digest = try database.backup(to: destinationURL, calls: calls).sha256

        XCTAssertEqual(synced.staged.count, 1, "the copy is synced once")
        XCTAssertEqual(digest, promoted.digests.first)
        XCTAssertEqual(digest, Self.sha256Hex(atPath: destinationURL.path), "the copy holds the staged file's bytes")
        try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL)
        XCTAssertEqual(try headerBytes(at: destinationURL), [1, 1])
        let reopened = try SQLiteArchiveDatabase(databaseURL: destinationURL)
        XCTAssertEqual(try SQLiteArchiveIndexStore(database: reopened).loadLatest(), snapshot)
        try assertNoStagingLeftovers(in: root)
    }

    /// The copy counts only once it is synced and hashes like the staged file.
    /// A failed sync, or a copy that differs from the verified staged file,
    /// ends in a refusal, and the copy this call created is removed.
    func testTheFallbackCopyMustSyncAndHashLikeTheStagedFile() throws {
        for failure in ["the sync fails", "the copy differs"] {
            let root = temporaryRoot()
            defer { removeTemporaryRoot(root) }
            let (database, _) = try seededDatabase(in: root)
            let destinationURL = root.appendingPathComponent("copied.sqlite", isDirectory: false)
            var calls = SQLiteArchiveDatabase.BackupSystemCalls()
            calls.rename = { _, _ in ENOTSUP }
            calls.sync = { descriptor in
                guard failure == "the copy differs" else { return EIO }
                // One changed byte in the copy, written through its own descriptor.
                XCTAssertEqual(Darwin.pwrite(descriptor, [UInt8(0x58)], 1, 200), 1)
                return 0
            }

            XCTAssertThrowsError(try database.backup(to: destinationURL, calls: calls), failure) { error in
                guard let backupError = error as? SQLiteArchiveDatabase.BackupError else {
                    return XCTFail("expected BackupError, got \(error)")
                }
                switch (failure, backupError) {
                case ("the sync fails", .ioFailed), ("the copy differs", .integrityFailed): break
                default: XCTFail("\(failure): unexpected \(backupError)")
                }
            }

            XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path), "\(failure): the unfinished copy is removed")
            try assertNoStagingLeftovers(in: root)
        }
    }

    /// Installing a bundle's database: the hash and the integrity check read
    /// the staged copy, not the source. A copy that is not the bytes the
    /// manifest names, or that fails the check, never reaches the destination.
    func testInstallHashesAndChecksTheStagedCopyBeforeItMoves() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let (database, snapshot) = try seededDatabase(in: root)
        let sourceURL = root.appendingPathComponent("bundle.sqlite", isDirectory: false)
        let sourceDigest = try database.backup(to: sourceURL).sha256
        let sourceBytes = try Data(contentsOf: sourceURL)
        var damagedBytes = sourceBytes
        damagedBytes[0] ^= 0xFF // the SQLite signature
        let damagedDigest = SHA256.hash(data: damagedBytes).map { String(format: "%02x", $0) }.joined()
        let installURL = root.appendingPathComponent("installed/archive-index.sqlite", isDirectory: false)
        // The staged copy is damaged after it was written: the source stays good.
        var damaging = SQLiteArchiveDatabase.BackupSystemCalls()
        damaging.sync = { descriptor in
            XCTAssertEqual(Darwin.pwrite(descriptor, [damagedBytes[0]], 1, 0), 1)
            return 0
        }

        XCTAssertThrowsError(try SQLiteArchiveDatabase.installVerifiedCopy(
            of: sourceURL, to: installURL, expectedSHA256: sourceDigest, calls: damaging
        )) { error in
            XCTAssertEqual(error as? SQLiteArchiveDatabase.BackupError,
                .checksumMismatch(expected: sourceDigest, actual: damagedDigest), "the hash is the staged copy's")
        }
        XCTAssertThrowsError(try SQLiteArchiveDatabase.installVerifiedCopy(
            of: sourceURL, to: installURL, expectedSHA256: damagedDigest, calls: damaging
        )) { error in
            guard case .integrityFailed? = error as? SQLiteArchiveDatabase.BackupError else {
                return XCTFail("the integrity check reads the staged copy; got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: installURL.path))
        try assertNoStagingLeftovers(in: installURL.deletingLastPathComponent())
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes, "the source is only read")

        // The good copy installs, upper-case manifest digits included, and is never replaced.
        try SQLiteArchiveDatabase.installVerifiedCopy(of: sourceURL, to: installURL, expectedSHA256: sourceDigest.uppercased())
        XCTAssertEqual(try Data(contentsOf: installURL), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes)
        try assertNoStagingLeftovers(in: installURL.deletingLastPathComponent())
        XCTAssertEqual(
            try SQLiteArchiveIndexStore(database: SQLiteArchiveDatabase(databaseURL: installURL)).loadLatest(), snapshot
        )
        let installedBytes = try Data(contentsOf: installURL)
        XCTAssertThrowsError(try SQLiteArchiveDatabase.installVerifiedCopy(
            of: sourceURL, to: installURL, expectedSHA256: sourceDigest
        )) { error in
            XCTAssertEqual(error as? SQLiteArchiveDatabase.BackupError, .destinationOccupied(installURL.path))
        }
        XCTAssertEqual(try Data(contentsOf: installURL), installedBytes)
    }

    // MARK: - After the promotion (fix round 1 of T3-6b)

    /// Finding 1. Once the file has its final name, a late failure never
    /// removes that name as a name. Here another process replaces the published
    /// database with a folder, and a sidecar or a failed sync makes a late step
    /// fail: the folder and what it holds stay, and the failure names the path.
    func testALateFailureNeverRemovesWhatReplacedThePublishedFile() throws {
        for path in ["the exclusive rename", "the exclusive copy", "the exclusive copy, not synced"] {
            let root = temporaryRoot()
            defer { removeTemporaryRoot(root) }
            let (database, _) = try seededDatabase(in: root)
            let destinationURL = root.appendingPathComponent("export.sqlite", isDirectory: false)
            let sentinelURL = destinationURL.appendingPathComponent("someone-elses.txt", isDirectory: false)
            let replace: @Sendable () -> Void = {
                XCTAssertEqual(Darwin.unlink(destinationURL.path), 0, "the published file was there")
                try? FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false)
                FileManager.default.createFile(atPath: sentinelURL.path, contents: Data("keep".utf8))
                FileManager.default.createFile(atPath: destinationURL.path + "-wal", contents: Data("wal".utf8))
            }
            var calls = SQLiteArchiveDatabase.BackupSystemCalls()
            if path == "the exclusive rename" {
                calls.rename = { staged, destination in
                    guard Darwin.renamex_np(staged, destination, UInt32(RENAME_EXCL)) == 0 else { return errno }
                    replace()
                    return 0
                }
            } else {
                calls.rename = { _, _ in ENOTSUP }
                // The copy has its final name when it is synced.
                calls.sync = { _ in replace(); return path == "the exclusive copy" ? 0 : EIO }
            }

            XCTAssertThrowsError(try database.backup(to: destinationURL, calls: calls), path) { error in
                switch (path, error as? SQLiteArchiveDatabase.BackupError) {
                case ("the exclusive copy, not synced", .ioFailed(let detail)?),
                     ("the exclusive rename", .integrityFailed(let detail)?), ("the exclusive copy", .integrityFailed(let detail)?):
                    XCTAssertTrue(detail.contains(destinationURL.path), "\(path): the failure names the path: \(detail)")
                default: XCTFail("\(path): unexpected \(error)")
                }
            }

            XCTAssertEqual(try Data(contentsOf: sentinelURL), Data("keep".utf8), "\(path): what replaced the file is as it was")
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: destinationURL.path + "-wal")), Data("wal".utf8), path)
            try assertNoStagingLeftovers(in: root)
        }
    }

    /// The other side of finding 1: the file this call published, still under
    /// its name when a late check fails, is withdrawn (by its identity), and
    /// nothing else goes.
    func testALateFailureWithdrawsThePublishedFileWhileTheNameStillHoldsIt() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let (database, _) = try seededDatabase(in: root)
        let destinationURL = root.appendingPathComponent("export.sqlite", isDirectory: false)
        let sidecarURL = URL(fileURLWithPath: destinationURL.path + "-wal")
        var calls = SQLiteArchiveDatabase.BackupSystemCalls()
        calls.rename = { staged, destination in
            guard Darwin.renamex_np(staged, destination, UInt32(RENAME_EXCL)) == 0 else { return errno }
            FileManager.default.createFile(atPath: destination + "-wal", contents: Data("wal".utf8))
            return 0
        }

        XCTAssertThrowsError(try database.backup(to: destinationURL, calls: calls)) { error in
            XCTAssertEqual(error as? SQLiteArchiveDatabase.BackupError, .integrityFailed("unexpected sidecar export.sqlite-wal"))
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path), "the published file is withdrawn")
        XCTAssertEqual(try Data(contentsOf: sidecarURL), Data("wal".utf8), "the sidecar is not this call's")
        try assertNoStagingLeftovers(in: root)
    }

    /// `withdraw()` removes one name, and only while it holds the published
    /// file: not a file that has the same bytes, not a folder, not a symlink
    /// to the file.
    func testWithdrawRemovesOnlyTheFileItPublished() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        let (database, _) = try seededDatabase(in: root)
        let destinationURL = root.appendingPathComponent("export.sqlite", isDirectory: false)
        let published = try database.backup(to: destinationURL)
        let bytes = try Data(contentsOf: destinationURL)
        let asideURL = root.appendingPathComponent("aside.sqlite", isDirectory: false)
        try FileManager.default.moveItem(at: destinationURL, to: asideURL)

        try bytes.write(to: destinationURL) // the same bytes, another file
        XCTAssertFalse(published.withdraw())
        XCTAssertEqual(try Data(contentsOf: destinationURL), bytes)
        try FileManager.default.removeItem(at: destinationURL)

        try FileManager.default.createSymbolicLink(at: destinationURL, withDestinationURL: asideURL)
        XCTAssertFalse(published.withdraw(), "a symlink to the published file is not the published file")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: destinationURL.path), asideURL.path)
        try FileManager.default.removeItem(at: destinationURL)

        try FileManager.default.createDirectory(at: destinationURL, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: destinationURL.appendingPathComponent("inside.txt"))
        XCTAssertFalse(published.withdraw())
        XCTAssertEqual(try Data(contentsOf: destinationURL.appendingPathComponent("inside.txt")), Data("keep".utf8))
        try FileManager.default.removeItem(at: destinationURL)

        XCTAssertFalse(published.withdraw(), "nothing has the name")
        try FileManager.default.moveItem(at: asideURL, to: destinationURL)
        XCTAssertTrue(published.withdraw())
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))
    }

    /// Finding 2. What is verified is what is published, for the export and the
    /// install, by the move and by the copy. A file that takes the staged
    /// file's name after the verification (other bytes, or the same bytes in
    /// another file), bytes changed in the verified file, or a file that takes
    /// the final name, never end in a reported success.
    func testOnlyTheVerifiedFileIsReportedAsPublished() throws {
        let scenarios = [
            "another file has the staged name at the move",
            "a second file with the same bytes has the staged name at the move",
            "the staged file changes after its hash",
            "another file has the staged name at the copy",
            "another file takes the final name after the copy",
        ]
        for operation in ["export", "install"] {
            for scenario in scenarios {
                let label = "\(operation): \(scenario)"
                let root = temporaryRoot()
                defer { removeTemporaryRoot(root) }
                let (database, snapshot) = try seededDatabase(in: root)
                let sourceURL = root.appendingPathComponent("bundle.sqlite", isDirectory: false)
                let sourceDigest = try database.backup(to: sourceURL).sha256
                let destinationURL = root.appendingPathComponent("out/published.sqlite", isDirectory: false)
                let intruder = Data("not the verified database".utf8)
                let move: @Sendable (String, String) -> Int32 = { staged, destination in
                    Darwin.renamex_np(staged, destination, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                }
                var calls = SQLiteArchiveDatabase.BackupSystemCalls()
                switch scenario {
                case "another file has the staged name at the move":
                    calls.rename = { staged, destination in
                        XCTAssertEqual(Darwin.unlink(staged), 0)
                        FileManager.default.createFile(atPath: staged, contents: intruder)
                        return move(staged, destination)
                    }
                case "a second file with the same bytes has the staged name at the move":
                    // The same bytes in another file are still not the file that was verified.
                    calls.rename = { staged, destination in
                        let sameBytes = FileManager.default.contents(atPath: staged)
                        XCTAssertEqual(Darwin.unlink(staged), 0)
                        FileManager.default.createFile(atPath: staged, contents: sameBytes)
                        return move(staged, destination)
                    }
                case "the staged file changes after its hash":
                    calls.rename = { staged, destination in
                        let descriptor = Darwin.open(staged, O_WRONLY)
                        XCTAssertEqual(Darwin.pwrite(descriptor, [UInt8(0x58)], 1, 200), 1)
                        Darwin.close(descriptor)
                        return move(staged, destination)
                    }
                case "another file has the staged name at the copy":
                    calls.rename = { staged, _ in
                        XCTAssertEqual(Darwin.unlink(staged), 0)
                        FileManager.default.createFile(atPath: staged, contents: intruder)
                        return ENOTSUP
                    }
                default:
                    calls.rename = { _, _ in ENOTSUP }
                    // The install also syncs its staged copy, before the destination exists.
                    calls.sync = { _ in
                        guard Darwin.unlink(destinationURL.path) == 0 else { return 0 }
                        FileManager.default.createFile(atPath: destinationURL.path, contents: intruder)
                        return 0
                    }
                }
                let run = {
                    operation == "export"
                        ? try database.backup(to: destinationURL, calls: calls)
                        : try SQLiteArchiveDatabase.installVerifiedCopy(
                            of: sourceURL, to: destinationURL, expectedSHA256: sourceDigest, calls: calls
                        )
                }

                if scenario == "another file has the staged name at the copy" {
                    // The copy reads the verified file through its open descriptor, so the intruder is never read.
                    let published = try run()
                    XCTAssertEqual(published.sha256, Self.sha256Hex(atPath: destinationURL.path), label)
                    try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL)
                    XCTAssertEqual(
                        try SQLiteArchiveIndexStore(database: SQLiteArchiveDatabase(databaseURL: destinationURL)).loadLatest(),
                        snapshot, label
                    )
                } else {
                    XCTAssertThrowsError(try run(), label) { error in
                        guard case .integrityFailed(let detail)? = error as? SQLiteArchiveDatabase.BackupError else {
                            return XCTFail("\(label): expected integrityFailed, got \(error)")
                        }
                        XCTAssertTrue(detail.contains(destinationURL.path), "\(label): the failure names the path: \(detail)")
                    }
                    if scenario == "the staged file changes after its hash" {
                        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path),
                            "\(label): this call's own file is withdrawn")
                    } else if scenario.hasPrefix("a second file") {
                        XCTAssertNoThrow(try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL),
                            "\(label): the other file is left as it is")
                    } else {
                        XCTAssertEqual(try Data(contentsOf: destinationURL), intruder, "\(label): the other file is left as it is")
                    }
                }
                try assertNoStagingLeftovers(in: destinationURL.deletingLastPathComponent())
                XCTAssertEqual(Self.sha256Hex(atPath: sourceURL.path), sourceDigest, "\(label): the source is only read")
            }
        }
    }

    /// Finding 4. A `-wal`, `-shm` or `-journal` that appears beside the
    /// bundle's database while it is copied is seen after the copy, and the
    /// install refuses: nothing is published and the bundle is only read.
    func testInstallRefusesASourceSidecarThatAppearsWhileItCopies() throws {
        for suffix in ["-wal", "-shm", "-journal"] {
            let root = temporaryRoot()
            defer { removeTemporaryRoot(root) }
            let (database, _) = try seededDatabase(in: root)
            let sourceURL = root.appendingPathComponent("bundle.sqlite", isDirectory: false)
            let sourceDigest = try database.backup(to: sourceURL).sha256
            let sidecarURL = URL(fileURLWithPath: sourceURL.path + suffix)
            let destinationURL = root.appendingPathComponent("installed/archive-index.sqlite", isDirectory: false)
            var calls = SQLiteArchiveDatabase.BackupSystemCalls()
            // The staged copy is synced once the source has been read.
            calls.sync = { _ in
                FileManager.default.createFile(atPath: sidecarURL.path, contents: Data("late".utf8))
                return 0
            }

            XCTAssertThrowsError(try SQLiteArchiveDatabase.installVerifiedCopy(
                of: sourceURL, to: destinationURL, expectedSHA256: sourceDigest, calls: calls
            ), suffix) { error in
                XCTAssertEqual(error as? SQLiteArchiveDatabase.BackupError, .integrityFailed("unexpected sidecar bundle.sqlite\(suffix)"))
            }

            XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path), "\(suffix): nothing is published")
            try assertNoStagingLeftovers(in: destinationURL.deletingLastPathComponent())
            XCTAssertEqual(try Data(contentsOf: sidecarURL), Data("late".utf8), "\(suffix): the bundle is only read")
            XCTAssertEqual(Self.sha256Hex(atPath: sourceURL.path), sourceDigest)
        }
    }

    func testVerifyRejectsSidecarsSymlinksAndForeignDatabase() throws {
        let root = temporaryRoot()
        defer { removeTemporaryRoot(root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sourceURL = root.appendingPathComponent("source.sqlite", isDirectory: false)
        let database = try SQLiteArchiveDatabase(databaseURL: sourceURL)
        _ = try SQLiteArchiveIndexStore(database: database)
        let destinationURL = root.appendingPathComponent("export.sqlite", isDirectory: false)
        try database.backup(to: destinationURL)

        // Unexpected sidecar is rejected and the main file is untouched.
        let digestBefore = try Data(contentsOf: destinationURL)
        try Data("wal".utf8).write(to: URL(fileURLWithPath: destinationURL.path + "-wal"))
        XCTAssertThrowsError(try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: destinationURL)) { error in
            guard let backupError = error as? SQLiteArchiveDatabase.BackupError,
                  case .integrityFailed = backupError
            else { return XCTFail("expected integrityFailed, got \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: destinationURL), digestBefore)
        removeOwnedSidecarIfPresent(atPath: destinationURL.path + "-wal")

        // Symlink payload is rejected.
        let linkURL = root.appendingPathComponent("export-link.sqlite", isDirectory: false)
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: destinationURL.path)
        XCTAssertThrowsError(try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: linkURL))

        // Arbitrary SQLite without expected tables is rejected.
        let foreignURL = root.appendingPathComponent("foreign.sqlite", isDirectory: false)
        var foreign: OpaquePointer?
        XCTAssertEqual(sqlite3_open(foreignURL.path, &foreign), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(foreign, "CREATE TABLE unrelated(id TEXT PRIMARY KEY);", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(foreign, "PRAGMA journal_mode=DELETE;", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(foreign), SQLITE_OK)
        XCTAssertThrowsError(try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: foreignURL)) { error in
            guard let backupError = error as? SQLiteArchiveDatabase.BackupError,
                  case .integrityFailed = backupError
            else { return XCTFail("expected integrityFailed for foreign DB, got \(error)") }
        }
    }

    // MARK: - Helpers

    /// What the injected system calls saw.
    private final class PromotionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [(staged: String, digest: String, destinationExisted: Bool)] = []

        var staged: [String] { lock.withLock { entries.map(\.staged) } }
        var digests: [String] { lock.withLock { entries.map(\.digest) } }
        var destinationExisted: [Bool] { lock.withLock { entries.map(\.destinationExisted) } }

        func record(staged: String, digest: String, destinationExisted: Bool) {
            lock.withLock { entries.append((staged, digest, destinationExisted)) }
        }
    }

    private func seededDatabase(in root: URL) throws -> (SQLiteArchiveDatabase, ArchiveIndexSnapshot) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try SQLiteArchiveDatabase(databaseURL: root.appendingPathComponent("source.sqlite", isDirectory: false))
        let snapshot = ArchiveIndexSnapshot(
            roots: ["/archive"],
            songs: [Song(
                folderPath: URL(fileURLWithPath: "/tmp/Staged", isDirectory: true),
                originalFolderName: "Staged",
                displayTitle: "Staged"
            )],
            scannedAt: Date(timeIntervalSince1970: 11)
        )
        try SQLiteArchiveIndexStore(database: database).save(snapshot)
        return (database, snapshot)
    }

    private static func sha256Hex(atPath path: String) -> String {
        guard let data = FileManager.default.contents(atPath: path) else { return "unreadable: \(path)" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func assertNoStagingLeftovers(in directory: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.contains(".staging-") }
        XCTAssertEqual(leftovers, [], file: file, line: line)
    }

    private func temporaryRoot() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("sqlite-archive-backup-\(UUID().uuidString)", isDirectory: true)
    }

    /// Idempotent cleanup restricted to known test-owned temporary paths.
    /// Never touches real archives: only removes paths inside the system
    /// temporary directory whose final component carries the test prefix.
    private func removeTemporaryRoot(_ root: URL) {
        guard root.lastPathComponent.hasPrefix("sqlite-archive-backup-") else { return }
        let tmp = FileManager.default.temporaryDirectory.standardizedFileURL.path
        guard root.standardizedFileURL.path.hasPrefix(tmp) else { return }
        try? FileManager.default.removeItem(at: root)
    }

    /// Idempotent removal for a known test-owned sidecar path. Missing files
    /// are ignored instead of throwing NSFileNoSuchFileError.
    private func removeOwnedSidecarIfPresent(atPath path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The full real on-disk schema created when every store is initialized.
    private var expectedArchiveTables: [String] {
        [
            "archive_snapshot_meta",
            "archive_snapshot_song",
            "song_metadata",
            "song_status_history",
            "collaborators",
            "vault_transfers",
            "vault_restores",
            "project_catalog",
            "project_identity_review",
        ]
    }

    /// Lists user tables via an immutable read-only open so the check itself
    /// never creates sidecars.
    private func tableNames(at url: URL) throws -> [String] {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~/")
        let encoded = url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path
        let uri = "file:\(encoded)?immutable=1"
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil), SQLITE_OK)
        guard let db else { throw makeTestFailure("cannot open \(url.lastPathComponent) read-only") }
        defer { _ = sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT name FROM sqlite_master WHERE type='table';", -1, &statement, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(statement) }
        var names: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) {
                names.append(String(cString: text))
            }
        }
        return names
    }

    private func assertIntegrityOk(at url: URL) throws {
        try SQLiteArchiveDatabase.verifyBackupFileIntegrity(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + "-shm"))
    }

    private func headerBytes(at url: URL) throws -> [UInt8] {
        let data = try Data(contentsOf: url)
        XCTAssertGreaterThanOrEqual(data.count, 100)
        return [data[18], data[19]]
    }

    private func makeTestFailure(_ message: String) -> Error {
        XCTFail(message)
        return NSError(domain: "SQLiteArchiveBackupTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
