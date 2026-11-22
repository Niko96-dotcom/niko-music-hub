import CoreTestSupport
import CryptoKit
import Darwin
import Foundation
import SQLite3
import XCTest
@testable import NikoMusicCore

/// Restores from a Vault copy whose manifest was saved before allocation and
/// extended-attribute sizes were recorded (a "legacy" manifest), and from a
/// copy an older build made with Finder's `.DS_Store` files in it. Both stay
/// fail closed: the engine never downloads such a copy, never copies from one
/// that does not match its manifest, and a resumed restore needs the exact
/// verified transfer it was started from.
final class VaultLegacyManifestRestoreTests: XCTestCase {
    func testLegacyOnlineUnknownAndErrorPersistReviewWithZeroHydrationOrCopy() async throws {
        let outcomes: [LegacyProviderSpy.Outcome] = [
            .locality(.materializationRequired),
            .locality(.unknown),
            .failure,
        ]
        for outcome in outcomes {
            let fixture = try LegacyProjectionFixture()
            defer { fixture.remove() }
            let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
            try store.save(fixture.legacyTransfer)
            let provider = LegacyProviderSpy(outcome: outcome)
            let admission = LegacyAdmissionSpy()
            let hashSpy = LegacyHashSpy()
            let engine = fixture.engine(
                store: store,
                provider: provider,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                },
                manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
            )

            await XCTAssertThrowsErrorAsync(
                try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/Legacy Song"
                )
            )

            let restore = try XCTUnwrap(try store.recoverableRestoreRecords().first)
            XCTAssertEqual(restore.failureReason, .legacyProjectionEvidenceUnavailable)
            XCTAssertEqual(restore.reviewGenerationURL, fixture.generation)
            XCTAssertEqual(provider.prepareCount, 0)
            XCTAssertEqual(provider.materializeCount, 0)
            XCTAssertTrue(admission.requests.isEmpty)
            XCTAssertEqual(hashSpy.openCount, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: restore.stagingURL.path))
        }
    }

    func testLegacyCopyingPhaseWithNonlocalCopyGoesToReviewWithoutDownload() async throws {
        for invocation in LegacyInvocation.resumed {
            let fixture = try LegacyProjectionFixture()
            defer { fixture.remove() }
            let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
            try store.save(fixture.legacyTransfer)
            let restoreID = UUID()
            let stagingURL = fixture.stagingURL(restoreID: restoreID)
            let restore = VaultRestoreRecord(
                id: restoreID,
                projectID: fixture.projectID,
                archiveGenerationURL: fixture.generation,
                stagingURL: stagingURL,
                destinationURL: fixture.active.appendingPathComponent("Restored/Legacy Song", isDirectory: true),
                manifest: fixture.legacyManifest,
                archiveTransferID: fixture.legacyTransfer.id,
                archiveTransferState: .archiveVerified,
                requiresArchiveMaterialization: true,
                phase: .copyingToActiveStaging
            )
            try store.saveRestore(restore)
            let provider = LegacyProviderSpy(locality: .materializationRequired)
            let admission = LegacyAdmissionSpy()
            let sideEffects = LegacyRestoreSideEffectSpy()
            let engine = fixture.engine(
                store: store,
                provider: provider,
                sideEffects: sideEffects,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                }
            )

            switch invocation {
            case .retry:
                await XCTAssertThrowsErrorAsync(try await engine.retryRestore(id: restoreID))
            case .recovery:
                _ = await engine.recoverAtLaunch()
            case .fresh:
                XCTFail("not a resumed invocation")
            }

            let persisted = try XCTUnwrap(try store.restoreRecord(id: restoreID))
            XCTAssertEqual(persisted.failureReason, .legacyProjectionEvidenceUnavailable, "\(invocation)")
            XCTAssertEqual(persisted.reviewGenerationURL, fixture.generation, "\(invocation)")
            XCTAssertEqual(persisted.phase, .copyingToActiveStaging, "\(invocation): no step back to download")
            XCTAssertNil(persisted.completedAt, "\(invocation)")
            XCTAssertEqual(provider.localityCount, 1, "\(invocation): held on the first answer")
            XCTAssertEqual(provider.prepareCount, 0, "\(invocation)")
            XCTAssertEqual(provider.materializeCount, 0, "\(invocation)")
            XCTAssertTrue(admission.requests.isEmpty, "\(invocation)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path), "\(invocation)")
            XCTAssertEqual(sideEffects.catalogCount, 0, "\(invocation)")
            XCTAssertEqual(sideEffects.openCount, 0, "\(invocation)")
        }
    }

    /// The copy is local again on the second question. The first answer already
    /// holds the restore, so launch neither loops nor copies; the person's
    /// retry then restores it.
    func testLegacyCopyingPhaseIsHeldOnTheFirstNonlocalAnswerOfAProviderWhoseAnswerChanges() async throws {
        let fixture = try LegacyProjectionFixture()
        defer { fixture.remove() }
        let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
        try store.save(fixture.legacyTransfer)
        let restoreID = UUID()
        let stagingURL = fixture.stagingURL(restoreID: restoreID)
        let destinationURL = fixture.active.appendingPathComponent("Restored/Legacy Song", isDirectory: true)
        try store.saveRestore(VaultRestoreRecord(
            id: restoreID,
            projectID: fixture.projectID,
            archiveGenerationURL: fixture.generation,
            stagingURL: stagingURL,
            destinationURL: destinationURL,
            manifest: fixture.legacyManifest,
            archiveTransferID: fixture.legacyTransfer.id,
            archiveTransferState: .archiveVerified,
            requiresArchiveMaterialization: true,
            phase: .copyingToActiveStaging
        ))
        let provider = LegacyProviderSpy(localities: [.materializationRequired, .fullyLocalCurrent])
        let admission = LegacyAdmissionSpy()
        let sideEffects = LegacyRestoreSideEffectSpy()
        let engine = fixture.engine(
            store: store,
            provider: provider,
            sideEffects: sideEffects,
            admission: { request, operation in
                admission.record(request)
                try await operation()
            }
        )

        let firstLaunch = await engine.recoverAtLaunch()

        let held = try XCTUnwrap(try store.restoreRecord(id: restoreID))
        XCTAssertEqual(firstLaunch.map(\.id), [restoreID])
        XCTAssertEqual(held.failureReason, .legacyProjectionEvidenceUnavailable)
        XCTAssertEqual(held.phase, .copyingToActiveStaging)
        XCTAssertNil(held.completedAt)
        XCTAssertEqual(provider.localityCount, 1, "the first non-local answer ends the launch attempt")
        XCTAssertEqual(provider.prepareCount, 0)
        XCTAssertEqual(provider.materializeCount, 0)
        XCTAssertTrue(admission.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))

        let secondLaunch = await engine.recoverAtLaunch()

        XCTAssertTrue(secondLaunch.isEmpty, "a held restore is not resumed at launch")
        XCTAssertEqual(provider.localityCount, 1)
        XCTAssertEqual(try store.restoreRecord(id: restoreID), held)
        XCTAssertTrue(admission.requests.isEmpty)
        XCTAssertEqual(sideEffects.catalogCount, 0)
        XCTAssertEqual(sideEffects.openCount, 0)

        let completed = try await engine.retryRestore(id: restoreID)

        XCTAssertEqual(completed.id, restoreID)
        XCTAssertNotNil(completed.completedAt)
        XCTAssertNil(completed.failureReason)
        XCTAssertNil(completed.error)
        XCTAssertEqual(try store.restoreRecord(id: restoreID), completed)
        XCTAssertEqual(provider.materializeCount, 0)
        XCTAssertEqual(admission.requests.map(\.projection), [.liveSource(fixture.generation)])
        XCTAssertEqual(
            try Data(contentsOf: destinationURL.appendingPathComponent("Legacy Song.cpr")),
            Data("legacy-cubase".utf8)
        )
        XCTAssertEqual(sideEffects.openCount, 1)
    }

    /// A restore claimed a moment ago is tied to its transfer again after the
    /// provider awaits: the transfer row can go or change while the files of
    /// the Vault copy still match.
    func testFreshLegacyRestoreIsRefusedWhenItsTransferGoesOrChangesDuringAProviderAwait() async throws {
        enum Change: CaseIterable { case rowRemoved, noLongerVerified, manifestReplaced }
        enum Window: CaseIterable { case whileMaterializing, beforeTheCopyIsAdmitted }

        for window in Window.allCases {
            for change in Change.allCases {
                let fixture = try LegacyProjectionFixture()
                defer { fixture.remove() }
                let database = try SQLiteArchiveDatabase(databaseURL: fixture.databaseURL)
                let store = try SQLiteVaultTransferStore(database: database)
                try store.save(fixture.legacyTransfer)
                let generationBefore = try fixture.generationSnapshot()
                let transfer = fixture.legacyTransfer
                let changeTransfer: @Sendable () throws -> Void = {
                    switch change {
                    case .rowRemoved:
                        try sqliteDeleteTransferRow(database, id: transfer.id)
                    case .noLongerVerified:
                        var changed = transfer
                        changed.plantJournalState(.failedRecoverable)
                        try store.save(changed)
                    case .manifestReplaced:
                        var changed = transfer
                        let replacement = VaultManifest(
                            createdAt: fixture.legacyManifest.createdAt,
                            entries: fixture.legacyManifest.entries
                        )
                        changed.manifestID = replacement.id
                        changed.manifest = replacement
                        try store.save(changed)
                    }
                }
                // Locality is asked before and after `prepareForRead`, then
                // once more in front of the copy.
                let provider = LegacyProviderSpy(locality: .fullyLocalCurrent, onLocalityCall: { call in
                    if window == .beforeTheCopyIsAdmitted, call == 3 { try changeTransfer() }
                }, onPrepareForRead: {
                    if window == .whileMaterializing { try changeTransfer() }
                })
                let admission = LegacyAdmissionSpy()
                let sideEffects = LegacyRestoreSideEffectSpy()
                let hashSpy = LegacyHashSpy()
                let engine = fixture.engine(
                    store: store,
                    provider: provider,
                    sideEffects: sideEffects,
                    admission: { request, operation in
                        admission.record(request)
                        try await operation()
                    },
                    manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
                )
                let name = "\(window)/\(change)"

                do {
                    _ = try await engine.restoreAndOpen(
                        projectID: fixture.projectID,
                        destinationRelativePath: "Restored/Legacy Song"
                    )
                    XCTFail("\(name) must be refused")
                } catch {
                    XCTAssertEqual(error as? LocalVaultRestoreError, .archiveTransferBindingUnavailable, name)
                }

                let restore = try XCTUnwrap(try store.recoverableRestoreRecords().first, name)
                XCTAssertEqual(restore.failureReason, .archiveTransferBindingUnavailable, name)
                XCTAssertNil(restore.completedAt, name)
                switch window {
                case .whileMaterializing:
                    XCTAssertEqual(restore.phase, .materializingArchive, name)
                    XCTAssertEqual(hashSpy.openCount, 0, "\(name): refused before the copy is read")
                case .beforeTheCopyIsAdmitted:
                    XCTAssertEqual(restore.phase, .copyingToActiveStaging, name)
                }
                XCTAssertTrue(admission.requests.isEmpty, "\(name): refused before the copy is admitted")
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: fixture.active.appendingPathComponent(".niko-staging").path
                ), name)
                XCTAssertFalse(FileManager.default.fileExists(atPath: restore.destinationURL.path), name)
                XCTAssertEqual(sideEffects.catalogCount, 0, name)
                XCTAssertEqual(sideEffects.openCount, 0, name)
                XCTAssertEqual(try fixture.generationSnapshot(), generationBefore, "\(name): the files still match")
                // A typed blocker: launch does not resume it.
                let resumed = await engine.recoverAtLaunch()
                XCTAssertTrue(resumed.isEmpty, name)
                XCTAssertTrue(admission.requests.isEmpty, name)
            }
        }
    }

    /// Only a legacy manifest needs the transfer journal for a restore that was
    /// just claimed. Without it, that restore waits for review.
    func testFreshLegacyRestoreWithoutATransferJournalWaitsForReview() async throws {
        for hasAllocationEvidence in [false, true] {
            let fixture = try LegacyProjectionFixture(useAllocationAwareManifest: hasAllocationEvidence)
            defer { fixture.remove() }
            let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
            try store.save(fixture.legacyTransfer)
            let admission = LegacyAdmissionSpy()
            let sideEffects = LegacyRestoreSideEffectSpy()
            let hashSpy = LegacyHashSpy()
            let engine = LocalVaultRestoreEngine(
                activeRoot: fixture.active,
                archiveRoot: fixture.root.appendingPathComponent("Archive"),
                activeRootID: UUID(),
                resolver: store,
                store: store,
                transferStore: nil,
                provider: LegacyProviderSpy(locality: .fullyLocalCurrent),
                catalog: sideEffects,
                projectOpener: sideEffects,
                writeAdmission: { request, operation in
                    admission.record(request)
                    try await operation()
                },
                manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
            )

            guard !hasAllocationEvidence else {
                let completed = try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/Legacy Song"
                )
                XCTAssertNotNil(completed.completedAt, "a manifest with allocation sizes restores as before")
                XCTAssertNil(completed.failureReason)
                continue
            }
            do {
                _ = try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/Legacy Song"
                )
                XCTFail("a legacy restore without its transfer journal must wait for review")
            } catch {
                XCTAssertEqual(error as? LocalVaultRestoreError, .archiveLocalityUnavailable)
            }

            let restore = try XCTUnwrap(try store.recoverableRestoreRecords().first)
            XCTAssertEqual(restore.failureReason, .legacyProjectionEvidenceUnavailable)
            XCTAssertEqual(restore.phase, .materializingArchive)
            XCTAssertNil(restore.completedAt)
            XCTAssertEqual(hashSpy.openCount, 0)
            XCTAssertTrue(admission.requests.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.active.appendingPathComponent(".niko-staging").path
            ))
            XCTAssertFalse(FileManager.default.fileExists(atPath: restore.destinationURL.path))
            XCTAssertEqual(sideEffects.catalogCount, 0)
            XCTAssertEqual(sideEffects.openCount, 0)
        }
    }

    /// A copy with a changed file of the same size passes the locality check
    /// and fails the hash. Launch leaves that restore alone; the person's
    /// retry hashes the whole copy again before anything is copied, and
    /// restores once the copy is repaired.
    func testRetryOfALegacyCopyWithSameSizeChangeVerifiesItInFullAndClearsTheBlockerOnceRepaired() async throws {
        let fixture = try LegacyProjectionFixture()
        defer { fixture.remove() }
        let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
        try store.save(fixture.legacyTransfer)
        let projectFile = fixture.generation.appendingPathComponent("Legacy Song.cpr")
        let original = try Data(contentsOf: projectFile)
        try Data("LEGACY-CUBASE".utf8).write(to: projectFile)
        XCTAssertEqual(try Data(contentsOf: projectFile).count, original.count)
        let admission = LegacyAdmissionSpy()
        let sideEffects = LegacyRestoreSideEffectSpy()
        let hashSpy = LegacyHashSpy()
        let engine = fixture.engine(
            store: store,
            provider: LocalFolderArchiveStorage(root: fixture.root.appendingPathComponent("Archive")),
            sideEffects: sideEffects,
            admission: { request, operation in
                // The whole Vault copy is hashed before the copy is admitted.
                XCTAssertGreaterThanOrEqual(hashSpy.openCount, 3)
                admission.record(request)
                try await operation()
            },
            manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
        )

        do {
            _ = try await engine.restoreAndOpen(
                projectID: fixture.projectID,
                destinationRelativePath: "Restored/Legacy Song"
            )
            XCTFail("a changed copy must not restore")
        } catch {
            XCTAssertEqual(error as? LocalVaultRestoreError, .legacyProjectionIdentityMismatch)
        }
        let blocked = try XCTUnwrap(try store.recoverableRestoreRecords().first)
        XCTAssertEqual(blocked.failureReason, .legacyProjectionIdentityMismatch)
        XCTAssertEqual(hashSpy.openCount, 1)

        let resumed = await engine.recoverAtLaunch()
        XCTAssertTrue(resumed.isEmpty, "launch does not hash the changed copy again")
        XCTAssertEqual(hashSpy.openCount, 1)

        do {
            _ = try await engine.retryRestore(id: blocked.id)
            XCTFail("a retry of the unrepaired copy must fail its verification")
        } catch {
            XCTAssertEqual(error as? LocalVaultRestoreError, .legacyProjectionIdentityMismatch)
        }
        XCTAssertEqual(hashSpy.openCount, 2, "the retry hashes the copy again")
        XCTAssertEqual(try store.restoreRecord(id: blocked.id)?.failureReason, .legacyProjectionIdentityMismatch)
        XCTAssertEqual(try store.restoreRecord(id: blocked.id)?.phase, .materializingArchive)
        XCTAssertTrue(admission.requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: fixture.active.appendingPathComponent(".niko-staging").path
        ))
        XCTAssertEqual(sideEffects.openCount, 0)

        try original.write(to: projectFile)
        let completed = try await engine.retryRestore(id: blocked.id)

        XCTAssertEqual(completed.id, blocked.id)
        XCTAssertNotNil(completed.completedAt)
        XCTAssertNil(completed.failureReason)
        XCTAssertNil(completed.error)
        XCTAssertEqual(try store.restoreRecord(id: blocked.id), completed)
        XCTAssertTrue(try store.recoverableRestoreRecords().isEmpty)
        XCTAssertEqual(admission.requests.map(\.target), [.active])
        XCTAssertEqual(try Data(contentsOf: completed.destinationURL.appendingPathComponent("Legacy Song.cpr")), original)
        XCTAssertEqual(sideEffects.catalogCount, 1)
        XCTAssertEqual(sideEffects.openCount, 1)
    }

    func testLegacyCopyThatNoLongerMatchesItsManifestWaitsForReviewBeforeAnyCopy() async throws {
        enum Mutation: CaseIterable { case mismatch, extra, symlink, unreadable }

        for mutation in Mutation.allCases {
            let fixture = try LegacyProjectionFixture()
            defer { fixture.remove() }
            let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
            try store.save(fixture.legacyTransfer)
            let projectFile = fixture.generation.appendingPathComponent("Legacy Song.cpr")
            var unreadableURL: URL?
            switch mutation {
            case .mismatch:
                try Data("changed".utf8).write(to: projectFile)
            case .extra:
                try Data("unexpected".utf8).write(
                    to: fixture.generation.appendingPathComponent("Unexpected.wav")
                )
            case .symlink:
                let outside = fixture.root.appendingPathComponent("outside.cpr")
                try Data("outside".utf8).write(to: outside)
                try FileManager.default.removeItem(at: projectFile)
                try FileManager.default.createSymbolicLink(at: projectFile, withDestinationURL: outside)
            case .unreadable:
                unreadableURL = projectFile
                XCTAssertEqual(chmod(projectFile.path, 0), 0)
            }
            defer {
                if let unreadableURL { chmod(unreadableURL.path, S_IRUSR | S_IWUSR) }
            }
            let admission = LegacyAdmissionSpy()
            let sideEffects = LegacyRestoreSideEffectSpy()
            let engine = fixture.engine(
                store: store,
                provider: LegacyProviderSpy(locality: .fullyLocalCurrent),
                sideEffects: sideEffects,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                }
            )

            var thrown: Error?
            do {
                _ = try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/Legacy Song"
                )
                XCTFail("\(mutation) must fail exact verification before any copy")
            } catch {
                thrown = error
            }

            let restore = try XCTUnwrap(try store.recoverableRestoreRecords().first)
            XCTAssertNil(restore.completedAt, "\(mutation)")
            XCTAssertEqual(restore.phase, .materializingArchive, "\(mutation)")
            XCTAssertTrue(admission.requests.isEmpty, "\(mutation) must fail before admission")
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.active.appendingPathComponent(".niko-staging").path
            ), "\(mutation)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: restore.destinationURL.path), "\(mutation)")
            XCTAssertEqual(sideEffects.catalogCount, 0, "\(mutation)")
            XCTAssertEqual(sideEffects.openCount, 0, "\(mutation)")
            guard mutation == .mismatch || mutation == .extra else { continue }

            XCTAssertEqual(thrown as? LocalVaultRestoreError, .legacyProjectionIdentityMismatch, "\(mutation)")
            XCTAssertEqual(restore.failureReason, .legacyProjectionIdentityMismatch, "\(mutation)")
            // A typed blocker: launch does not hash the changed copy again.
            let hashSpy = LegacyHashSpy()
            let relaunched = fixture.engine(
                store: store,
                provider: LegacyProviderSpy(locality: .fullyLocalCurrent),
                sideEffects: sideEffects,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                },
                manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
            )
            let resumed = await relaunched.recoverAtLaunch()
            XCTAssertTrue(resumed.isEmpty, "\(mutation)")
            XCTAssertEqual(hashSpy.openCount, 0, "\(mutation)")
            XCTAssertTrue(admission.requests.isEmpty, "\(mutation)")
            XCTAssertEqual(
                try store.restoreRecord(id: restore.id)?.failureReason,
                .legacyProjectionIdentityMismatch,
                "\(mutation)"
            )
        }
    }

    /// v1.4.1 and v1.4.2 copied Finder's `.DS_Store` files and listed them in
    /// the manifest. A check leaves those files out, so that copy never
    /// matches its manifest and a restore never copies from it.
    func testRestoreOfAnOldLayoutCopyThatListsDSStoreFailsClosed() async throws {
        for hasAllocationEvidence in [true, false] {
            let fixture = try LegacyProjectionFixture(
                useAllocationAwareManifest: hasAllocationEvidence,
                listsDSStore: true
            )
            defer { fixture.remove() }
            let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
            try store.save(fixture.legacyTransfer)
            let generationBefore = try fixture.generationSnapshot()
            XCTAssertNotNil(generationBefore[".DS_Store"])
            let admission = LegacyAdmissionSpy()
            let sideEffects = LegacyRestoreSideEffectSpy()
            let engine = fixture.engine(
                store: store,
                provider: LocalFolderArchiveStorage(root: fixture.root.appendingPathComponent("Archive")),
                sideEffects: sideEffects,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                }
            )

            var thrown: Error?
            do {
                _ = try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/Legacy Song"
                )
                XCTFail("an old-layout copy must not restore as verified")
            } catch {
                thrown = error
            }

            let restore = try XCTUnwrap(try store.recoverableRestoreRecords().first)
            XCTAssertNil(restore.completedAt)
            XCTAssertEqual(restore.phase, .materializingArchive)
            XCTAssertNotNil(restore.error)
            if hasAllocationEvidence {
                XCTAssertEqual(thrown as? VaultManifestError, .mismatch)
            } else {
                XCTAssertEqual(thrown as? LocalVaultRestoreError, .legacyProjectionIdentityMismatch)
                XCTAssertEqual(restore.failureReason, .legacyProjectionIdentityMismatch)
            }
            XCTAssertTrue(admission.requests.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.active.appendingPathComponent(".niko-staging").path
            ))
            XCTAssertFalse(FileManager.default.fileExists(atPath: restore.destinationURL.path))
            XCTAssertEqual(sideEffects.catalogCount, 0)
            XCTAssertEqual(sideEffects.openCount, 0)
            XCTAssertEqual(try fixture.generationSnapshot(), generationBefore, "the Vault copy is kept as it is")
        }
    }

    func testFullyLocalLegacyRestoreCompletesWithOneActiveAdmission() async throws {
        for invocation in LegacyInvocation.allCases {
            let fixture = try LegacyProjectionFixture()
            defer { fixture.remove() }
            let database = try SQLiteArchiveDatabase(databaseURL: fixture.databaseURL)
            let store = try SQLiteVaultTransferStore(database: database)
            try store.save(fixture.legacyTransfer)
            let restoreID = UUID()
            let destinationURL = fixture.active
                .appendingPathComponent("Restored", isDirectory: true)
                .appendingPathComponent("\(invocation)", isDirectory: true)
            if invocation != .fresh {
                var restore = VaultRestoreRecord(
                    id: restoreID,
                    projectID: fixture.projectID,
                    archiveGenerationURL: fixture.generation,
                    stagingURL: fixture.stagingURL(restoreID: restoreID),
                    destinationURL: destinationURL,
                    manifest: fixture.legacyManifest,
                    archiveTransferID: fixture.legacyTransfer.id,
                    archiveTransferState: .archiveVerified,
                    requiresArchiveMaterialization: false
                )
                if invocation == .retry {
                    restore.failureReason = .legacyProjectionEvidenceUnavailable
                }
                try store.saveRestore(restore)
            }
            let admission = LegacyAdmissionSpy()
            let sideEffects = LegacyRestoreSideEffectSpy()
            let provider = LegacyProviderSpy(locality: .fullyLocalCurrent)
            let engine = fixture.engine(
                store: store,
                provider: provider,
                sideEffects: sideEffects,
                admission: { request, operation in
                    admission.record(request)
                    try await operation()
                }
            )

            let result: VaultRestoreRecord?
            switch invocation {
            case .fresh:
                result = try await engine.restoreAndOpen(
                    projectID: fixture.projectID,
                    destinationRelativePath: "Restored/\(invocation)"
                )
            case .retry:
                result = try await engine.retryRestore(id: restoreID)
            case .recovery:
                result = await engine.recoverAtLaunch().first
            }

            let completed = try XCTUnwrap(result, "\(invocation)")
            let persisted = try XCTUnwrap(try store.restoreRecord(id: completed.id))
            XCTAssertEqual(try sqliteRestoreRowCount(database), 1, "\(invocation) must use one job")
            if invocation != .fresh { XCTAssertEqual(completed.id, restoreID) }
            XCTAssertNotNil(persisted.completedAt, "\(invocation)")
            XCTAssertNil(persisted.failureReason, "\(invocation)")
            XCTAssertNil(persisted.error, "\(invocation)")
            XCTAssertEqual(admission.requests.map(\.target), [.active], "\(invocation)")
            XCTAssertEqual(admission.requests.map(\.projection), [.liveSource(fixture.generation)], "\(invocation)")
            XCTAssertEqual(provider.materializeCount, 0, "\(invocation)")
            XCTAssertEqual(
                try Data(contentsOf: destinationURL.appendingPathComponent("Legacy Song.cpr")),
                Data("legacy-cubase".utf8),
                "\(invocation)"
            )
            XCTAssertEqual(sideEffects.catalogCount, 1, "\(invocation)")
            XCTAssertEqual(sideEffects.openCount, 1, "\(invocation)")
            XCTAssertEqual(
                try store.record(id: fixture.legacyTransfer.id),
                fixture.legacyTransfer,
                "\(invocation): a restore never rewrites the verified transfer"
            )
        }
    }

    func testActiveRestoreProjectsFreshLiveSourceAfterPostManifestXattrGrowth() async throws {
        let fixture = try LegacyProjectionFixture(useAllocationAwareManifest: true)
        defer { fixture.remove() }
        let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
        try store.save(fixture.legacyTransfer)
        let file = fixture.generation.appendingPathComponent("Legacy Song.cpr")
        let xattr = [UInt8](repeating: 7, count: 128 * 1_024)
        let result = file.withUnsafeFileSystemRepresentation { path in
            xattr.withUnsafeBytes { bytes in
                setxattr(path, "com.niko.restore-growth", bytes.baseAddress, bytes.count, 0, 0)
            }
        }
        XCTAssertEqual(result, 0)
        let liveAfterGrowth = try VaultManifestBuilder().build(at: fixture.generation)
        let beforeXattrs = fixture.liveManifest.entries.first?.extendedAttributeBytes ?? 0
        let afterXattrs = liveAfterGrowth.entries.first?.extendedAttributeBytes ?? 0
        XCTAssertGreaterThanOrEqual(afterXattrs - beforeXattrs, Int64(xattr.count))
        let admission = LegacyAdmissionSpy()
        let engine = fixture.engine(
            store: store,
            provider: LegacyProviderSpy(locality: .fullyLocalCurrent),
            admission: { request, _ in
                admission.record(request)
                guard request.target == .active else { throw LegacyTestError.stop }
                XCTAssertEqual(request.projection, .liveSource(fixture.generation))
                XCTAssertNil(request.manifest)
                throw LegacyTestError.stop
            }
        )

        await XCTAssertThrowsErrorAsync(
            try await engine.restoreAndOpen(
                projectID: fixture.projectID,
                destinationRelativePath: "Restored/Legacy Song"
            )
        )
        XCTAssertEqual(admission.requests.map(\.target), [.active])
    }

    func testRetryAndRecoveryRejectARestoreWithoutExactArchiveTransferBinding() async throws {
        enum BindingFailure: CaseIterable {
            case transferStoreAbsent
            case transferRecordAbsent
            case archiveTransferIDAbsent
            case projectMismatch
            case nonterminalState
            case destinationMismatchWithinGenerations
            case manifestIDMismatch
            case archiveLayoutMismatch
            case immutableManifestMismatch
        }

        for invocation in LegacyInvocation.resumed {
            for failure in BindingFailure.allCases {
                let fixture = try LegacyProjectionFixture()
                defer { fixture.remove() }
                let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
                var storedTransfer = fixture.legacyTransfer
                var archiveTransferID: UUID? = storedTransfer.id
                var transferStore: (any VaultTransferStoring)? = store

                switch failure {
                case .transferStoreAbsent:
                    transferStore = nil
                case .transferRecordAbsent:
                    break
                case .archiveTransferIDAbsent:
                    archiveTransferID = nil
                case .projectMismatch:
                    var mismatch = VaultTransferRecord(
                        id: storedTransfer.id,
                        projectID: ProjectID(),
                        sourceURL: storedTransfer.sourceURL,
                        stagingURL: storedTransfer.stagingURL,
                        destinationURL: storedTransfer.destinationURL,
                        state: storedTransfer.state,
                        createdAt: storedTransfer.createdAt
                    )
                    mismatch.manifestID = storedTransfer.manifestID
                    mismatch.manifest = storedTransfer.manifest
                    mismatch.durability = storedTransfer.durability
                    storedTransfer = mismatch
                case .nonterminalState:
                    storedTransfer.plantJournalState(.failedRecoverable)
                case .destinationMismatchWithinGenerations:
                    storedTransfer.destinationURL = fixture.generation
                        .deletingLastPathComponent()
                        .appendingPathComponent("different-generation", isDirectory: true)
                case .manifestIDMismatch:
                    let replacement = VaultManifest(
                        createdAt: fixture.legacyManifest.createdAt,
                        entries: fixture.legacyManifest.entries
                    )
                    storedTransfer.manifestID = replacement.id
                    storedTransfer.manifest = replacement
                case .archiveLayoutMismatch:
                    storedTransfer.manifest = VaultManifest(
                        id: fixture.legacyManifest.id,
                        createdAt: fixture.legacyManifest.createdAt,
                        entries: fixture.legacyManifest.entries,
                        archiveLayout: .portableNamesV1
                    )
                case .immutableManifestMismatch:
                    let original = try XCTUnwrap(fixture.legacyManifest.entries.first)
                    let changed = VaultManifest.Entry(
                        relativePath: original.relativePath,
                        type: original.type,
                        byteCount: original.byteCount + 1,
                        modifiedAt: original.modifiedAt,
                        sha256: String(repeating: "f", count: 64)
                    )
                    storedTransfer.manifest = VaultManifest(
                        id: fixture.legacyManifest.id,
                        createdAt: fixture.legacyManifest.createdAt,
                        entries: [changed]
                    )
                }
                if failure != .transferRecordAbsent {
                    try store.save(storedTransfer)
                }

                let restoreID = UUID()
                let stagingURL = fixture.stagingURL(restoreID: restoreID)
                var restore = VaultRestoreRecord(
                    id: restoreID,
                    projectID: fixture.projectID,
                    archiveGenerationURL: fixture.generation,
                    stagingURL: stagingURL,
                    destinationURL: fixture.active.appendingPathComponent("Restored/Legacy Song", isDirectory: true),
                    manifest: fixture.legacyManifest,
                    archiveTransferID: archiveTransferID,
                    archiveTransferState: .archiveVerified,
                    requiresArchiveMaterialization: false
                )
                if invocation == .retry {
                    restore.failureReason = .legacyProjectionEvidenceUnavailable
                }
                try store.saveRestore(restore)

                let provider = LegacyProviderSpy(locality: .fullyLocalCurrent)
                let admission = LegacyAdmissionSpy()
                let sideEffects = LegacyRestoreSideEffectSpy()
                let hashSpy = LegacyHashSpy()
                let engine = LocalVaultRestoreEngine(
                    activeRoot: fixture.active,
                    archiveRoot: fixture.root.appendingPathComponent("Archive"),
                    activeRootID: UUID(),
                    resolver: store,
                    store: store,
                    transferStore: transferStore,
                    provider: provider,
                    catalog: sideEffects,
                    projectOpener: sideEffects,
                    writeAdmission: { request, _ in
                        admission.record(request)
                        throw LegacyTestError.stop
                    },
                    manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
                )

                switch invocation {
                case .retry:
                    do {
                        _ = try await engine.retryRestore(id: restoreID)
                        XCTFail("\(invocation)/\(failure) must be refused")
                    } catch {
                        XCTAssertEqual(
                            error as? LocalVaultRestoreError,
                            .archiveTransferBindingUnavailable,
                            "\(invocation)/\(failure)"
                        )
                    }
                case .recovery:
                    _ = await engine.recoverAtLaunch()
                case .fresh:
                    XCTFail("not a resumed invocation")
                }

                let persisted = try XCTUnwrap(try store.restoreRecord(id: restoreID))
                XCTAssertEqual(
                    persisted.failureReason?.rawValue,
                    "archiveTransferBindingUnavailable",
                    "\(invocation)/\(failure) must persist a typed Review blocker"
                )
                XCTAssertTrue(admission.requests.isEmpty, "\(invocation)/\(failure) must fail before admission")
                XCTAssertEqual(provider.prepareCount, 0, "\(invocation)/\(failure) must not read the Vault copy")
                XCTAssertEqual(provider.materializeCount, 0, "\(invocation)/\(failure) must not hydrate")
                XCTAssertEqual(hashSpy.openCount, 0, "\(invocation)/\(failure) must not hash")
                XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
                XCTAssertEqual(sideEffects.catalogCount, 0)
                XCTAssertEqual(sideEffects.openCount, 0)
                XCTAssertNil(persisted.completedAt)
            }
        }
    }

    func testRetryKeepsTheLegacyBlockerUntilExactArchiveVerification() async throws {
        let fixture = try LegacyProjectionFixture()
        defer { fixture.remove() }
        let database = try SQLiteArchiveDatabase(databaseURL: fixture.databaseURL)
        let store = try SQLiteVaultTransferStore(database: database)
        try store.save(fixture.legacyTransfer)

        let restoreID = UUID()
        let stagingURL = fixture.stagingURL(restoreID: restoreID)
        let destinationURL = fixture.active
            .appendingPathComponent("Restored/Crash Window", isDirectory: true)
        var restore = VaultRestoreRecord(
            id: restoreID,
            projectID: fixture.projectID,
            archiveGenerationURL: fixture.generation,
            stagingURL: stagingURL,
            destinationURL: destinationURL,
            manifest: fixture.legacyManifest,
            archiveTransferID: fixture.legacyTransfer.id,
            archiveTransferState: .archiveVerified,
            requiresArchiveMaterialization: false
        )
        restore.failureReason = .legacyProjectionEvidenceUnavailable
        restore.error = "Archive projection evidence still needs exact verification."
        try store.saveRestore(restore)

        let admission = LegacyAdmissionSpy()
        let provider = LegacyProviderSpy(locality: .fullyLocalCurrent)
        let sideEffects = LegacyRestoreSideEffectSpy()
        let hashSpy = LegacyHashSpy()
        let engine = LocalVaultRestoreEngine(
            activeRoot: fixture.active,
            archiveRoot: fixture.root.appendingPathComponent("Archive"),
            activeRootID: UUID(),
            resolver: store,
            store: store,
            transferStore: store,
            provider: provider,
            catalog: sideEffects,
            projectOpener: sideEffects,
            faultInjector: { point, _ in
                guard point == .materializingArchive else { return }
                throw VaultTransferInterruption()
            },
            writeAdmission: { request, operation in
                admission.record(request)
                try await operation()
            },
            manifestBuilder: VaultManifestBuilder(contentHasher: hashSpy.hash)
        )

        do {
            _ = try await engine.retryRestore(id: restoreID)
            XCTFail("expected interruption before exact archive verification")
        } catch is VaultTransferInterruption {}

        let persisted = try XCTUnwrap(try store.restoreRecord(id: restoreID))
        XCTAssertEqual(try sqliteRestoreRowCount(database), 1)
        XCTAssertEqual(persisted.id, restoreID)
        XCTAssertEqual(persisted.phase, .materializingArchive)
        XCTAssertEqual(persisted.failureReason, .legacyProjectionEvidenceUnavailable)
        XCTAssertEqual(persisted.error, "Archive projection evidence still needs exact verification.")
        XCTAssertTrue(admission.requests.isEmpty)
        XCTAssertEqual(provider.prepareCount, 0)
        XCTAssertEqual(provider.materializeCount, 0)
        XCTAssertEqual(hashSpy.openCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagingURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destinationURL.path))
        XCTAssertEqual(sideEffects.catalogCount, 0)
        XCTAssertEqual(sideEffects.openCount, 0)
    }

    func testTransientTransferReadFailureKeepsRestoreRetryable() async throws {
        let fixture = try LegacyProjectionFixture()
        defer { fixture.remove() }
        let database = try SQLiteArchiveDatabase(databaseURL: fixture.databaseURL)
        let store = try SQLiteVaultTransferStore(database: database)
        try store.save(fixture.legacyTransfer)

        let restoreID = UUID()
        let destinationURL = fixture.active
            .appendingPathComponent("Restored/Transient Read", isDirectory: true)
        let restore = VaultRestoreRecord(
            id: restoreID,
            projectID: fixture.projectID,
            archiveGenerationURL: fixture.generation,
            stagingURL: fixture.stagingURL(restoreID: restoreID),
            destinationURL: destinationURL,
            manifest: fixture.legacyManifest,
            archiveTransferID: fixture.legacyTransfer.id,
            archiveTransferState: .archiveVerified,
            requiresArchiveMaterialization: false
        )
        try store.saveRestore(restore)

        let sideEffects = LegacyRestoreSideEffectSpy()
        let engine = LocalVaultRestoreEngine(
            activeRoot: fixture.active,
            archiveRoot: fixture.root.appendingPathComponent("Archive"),
            activeRootID: UUID(),
            resolver: store,
            store: store,
            transferStore: FailingOnceTransferReadSpy(store: store),
            provider: LegacyProviderSpy(locality: .fullyLocalCurrent),
            catalog: sideEffects,
            projectOpener: sideEffects,
            writeAdmission: { _, operation in try await operation() }
        )

        do {
            _ = try await engine.retryRestore(id: restoreID)
            XCTFail("expected the transient read failure")
        } catch LegacyTestError.persistence {}

        let blocked = try XCTUnwrap(try store.restoreRecord(id: restoreID))
        XCTAssertNil(blocked.failureReason, "a store read error must not block the restore")
        XCTAssertNil(blocked.completedAt)

        let completed = try await engine.retryRestore(id: restoreID)
        XCTAssertEqual(completed.id, restoreID)
        XCTAssertNotNil(completed.completedAt)
        XCTAssertNil(completed.failureReason)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationURL.path))
    }
}

private enum LegacyInvocation: CaseIterable {
    case fresh, retry, recovery

    static let resumed: [LegacyInvocation] = [.retry, .recovery]
}

private struct LegacyProjectionFixture {
    let root: URL
    let active: URL
    let generation: URL
    let databaseURL: URL
    let projectID = ProjectID()
    let liveManifest: VaultManifest
    let legacyManifest: VaultManifest
    let legacyTransfer: VaultTransferRecord

    init(useAllocationAwareManifest: Bool = false, listsDSStore: Bool = false) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-manifest-restore-\(UUID().uuidString)", isDirectory: true)
        active = root.appendingPathComponent("Active", isDirectory: true)
        generation = root.appendingPathComponent("Archive/generations/verified", isDirectory: true)
        databaseURL = root.appendingPathComponent("State/vault.sqlite")
        try FileManager.default.createDirectory(at: active, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: true)
        try Data("legacy-cubase".utf8).write(to: generation.appendingPathComponent("Legacy Song.cpr"))
        let observed = try VaultManifestBuilder().build(at: generation)
        if listsDSStore {
            // The copy and its manifest as v1.4.1 and v1.4.2 left them.
            let metadata = Data("finder metadata".utf8)
            try metadata.write(to: generation.appendingPathComponent(".DS_Store"))
            let project = try XCTUnwrap(observed.entries.first)
            liveManifest = VaultManifest(
                id: observed.id,
                createdAt: observed.createdAt,
                entries: observed.entries + [.init(
                    relativePath: ".DS_Store",
                    type: .regularFile,
                    byteCount: Int64(metadata.count),
                    modifiedAt: project.modifiedAt,
                    sha256: SHA256.hash(data: metadata).map { String(format: "%02x", $0) }.joined(),
                    allocatedByteCount: project.allocatedByteCount,
                    extendedAttributeBytes: 0
                )],
                rootAllocatedByteCount: observed.rootAllocatedByteCount,
                rootExtendedAttributeBytes: observed.rootExtendedAttributeBytes
            )
        } else {
            liveManifest = observed
        }
        legacyManifest = useAllocationAwareManifest ? liveManifest : Self.legacy(from: liveManifest)
        var transfer = VaultTransferRecord(
            projectID: projectID,
            sourceURL: active.appendingPathComponent("former-active"),
            stagingURL: root.appendingPathComponent("Archive/.niko-staging/old"),
            destinationURL: generation,
            state: .archiveVerified,
            createdAt: Date(timeIntervalSince1970: 100)
        )
        transfer.manifestID = legacyManifest.id
        transfer.manifest = legacyManifest
        transfer.durability = .verifiedLocal
        legacyTransfer = transfer
    }

    func engine(
        store: SQLiteVaultTransferStore,
        provider: any ArchiveStorageProvider,
        sideEffects: LegacyRestoreSideEffectSpy = LegacyRestoreSideEffectSpy(),
        admission: @escaping LocalVaultTransferEngine.WriteAdmission,
        manifestBuilder: VaultManifestBuilder? = nil
    ) -> LocalVaultRestoreEngine {
        LocalVaultRestoreEngine(
            activeRoot: active,
            archiveRoot: root.appendingPathComponent("Archive"),
            activeRootID: UUID(),
            resolver: store,
            store: store,
            transferStore: store,
            provider: provider,
            catalog: sideEffects,
            projectOpener: sideEffects,
            writeAdmission: admission,
            manifestBuilder: manifestBuilder
        )
    }

    func stagingURL(restoreID: UUID) -> URL {
        active
            .appendingPathComponent(".niko-staging", isDirectory: true)
            .appendingPathComponent(restoreID.uuidString.lowercased(), isDirectory: true)
    }

    func generationSnapshot() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: generation.path) {
            result[name] = try Data(contentsOf: generation.appendingPathComponent(name))
        }
        return result
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    private static func legacy(from manifest: VaultManifest) -> VaultManifest {
        VaultManifest(
            id: manifest.id,
            createdAt: manifest.createdAt,
            entries: manifest.entries.map {
                .init(
                    relativePath: $0.relativePath,
                    type: $0.type,
                    byteCount: $0.byteCount,
                    modifiedAt: $0.modifiedAt,
                    sha256: $0.sha256
                )
            }
        )
    }
}

private final class FailingOnceTransferReadSpy: VaultTransferStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let store: SQLiteVaultTransferStore
    private var failed = false

    init(store: SQLiteVaultTransferStore) {
        self.store = store
    }

    func record(id: UUID) throws -> VaultTransferRecord? {
        let shouldFail = lock.withLock { () -> Bool in
            defer { failed = true }
            return !failed
        }
        if shouldFail { throw LegacyTestError.persistence }
        return try store.record(id: id)
    }

    func save(_ record: VaultTransferRecord) throws { try store.save(record) }
    func recoverableRecords() throws -> [VaultTransferRecord] { try store.recoverableRecords() }
}

private final class LegacyProviderSpy: ArchiveStorageProvider, @unchecked Sendable {
    enum Outcome { case locality(ArchiveStorageLocality), failure }
    private let lock = NSLock()
    /// One answer per locality question; the last one repeats.
    private let outcomes: [Outcome]
    private let onLocalityCall: @Sendable (Int) throws -> Void
    private let onPrepareForRead: @Sendable () throws -> Void
    private var storedLocalityCount = 0
    private var storedPrepareCount = 0
    private var storedMaterializeCount = 0

    init(
        locality: ArchiveStorageLocality,
        onLocalityCall: @escaping @Sendable (Int) throws -> Void = { _ in },
        onPrepareForRead: @escaping @Sendable () throws -> Void = {}
    ) {
        outcomes = [.locality(locality)]
        self.onLocalityCall = onLocalityCall
        self.onPrepareForRead = onPrepareForRead
    }
    init(localities: [ArchiveStorageLocality]) {
        outcomes = localities.map(Outcome.locality)
        onLocalityCall = { _ in }
        onPrepareForRead = {}
    }
    init(outcome: Outcome) {
        outcomes = [outcome]
        onLocalityCall = { _ in }
        onPrepareForRead = {}
    }
    var localityCount: Int { lock.withLock { storedLocalityCount } }
    var prepareCount: Int { lock.withLock { storedPrepareCount } }
    var materializeCount: Int { lock.withLock { storedMaterializeCount } }

    func capabilities() async throws -> StorageCapabilities {
        .init(waitsForDurability: false, supportsMaterialization: true, supportsEviction: false)
    }
    func currentLocality(at location: URL, manifest: VaultManifest) async throws -> ArchiveStorageLocality {
        let call = lock.withLock { () -> Int in
            storedLocalityCount += 1
            return storedLocalityCount
        }
        try onLocalityCall(call)
        switch outcomes[min(call, outcomes.count) - 1] {
        case .locality(let locality): return locality
        case .failure: throw LegacyTestError.provider
        }
    }
    func prepareForRead(_ location: URL) async throws {
        lock.withLock { storedPrepareCount += 1 }
        try onPrepareForRead()
    }
    func prepareForWrite(at root: URL) async throws {}
    func waitUntilDurable(_ location: URL) async throws -> VaultDurability { .verifiedLocal }
    func materialize(_ location: URL) async throws { lock.withLock { storedMaterializeCount += 1 } }
    func evictIfSupported(_ location: URL) async throws -> EvictionResult { .unsupported }
}

private final class LegacyAdmissionSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedRequests: [VaultWriteAdmissionRequest] = []
    var requests: [VaultWriteAdmissionRequest] { lock.withLock { storedRequests } }
    func record(_ request: VaultWriteAdmissionRequest) { lock.withLock { storedRequests.append(request) } }
}

private final class LegacyHashSpy: @unchecked Sendable {
    private let lock = NSLock()
    private var storedOpenCount = 0
    var openCount: Int { lock.withLock { storedOpenCount } }
    func hash(_ url: URL) throws -> (byteCount: Int64, sha256: String) {
        lock.withLock { storedOpenCount += 1 }
        let data = try Data(contentsOf: url)
        return (Int64(data.count), SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }
}

private final class LegacyRestoreSideEffectSpy: ActiveProjectLocationPersisting, VaultProjectOpening, @unchecked Sendable {
    private let lock = NSLock()
    private var storedCatalogCount = 0
    private var storedOpenCount = 0

    var catalogCount: Int { lock.withLock { storedCatalogCount } }
    var openCount: Int { lock.withLock { storedOpenCount } }

    func persistActiveLocation(projectID: ProjectID, location: ProjectLocation) throws {
        lock.withLock { storedCatalogCount += 1 }
    }

    func openProject(at projectURL: URL, allowedRoot: URL) throws -> MusicItemOpener.OpenResult? {
        lock.withLock { storedOpenCount += 1 }
        return nil
    }
}

private enum LegacyTestError: Error { case stop, persistence, provider }

private func sqliteDeleteTransferRow(_ database: SQLiteArchiveDatabase, id: UUID) throws {
    try database.withConnection { db in
        guard sqlite3_exec(db, "DELETE FROM vault_transfers WHERE id='\(id.uuidString)';", nil, nil, nil) == SQLITE_OK,
              sqlite3_changes(db) == 1 else {
            throw LegacyTestError.persistence
        }
    }
}

private func sqliteRestoreRowCount(_ database: SQLiteArchiveDatabase) throws -> Int {
    try database.withConnection { db in
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM vault_restores;", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw LegacyTestError.persistence
        }
        return Int(sqlite3_column_int64(statement, 0))
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("expected error", file: file, line: line)
    } catch {}
}
