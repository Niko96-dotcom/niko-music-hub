@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import NikoMusicCore
import SQLite3
import XCTest

@MainActor
final class ProjectIdentityReviewViewModelTests: XCTestCase {
    func testIdentityAmbiguousPresentsReviewAndKeepSeparateAllowsArchive() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let first = ProjectID(rawValue: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
        let second = ProjectID(rawValue: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)
        try seedDuplicateCatalogEntries(on: fixture, projectIDs: [first, second])

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.archiveInProjectVault(song, trigger: .manual)
        try await waitUntil("the identity review", on: viewModel) {
            viewModel.vault.dialogs.identityReviewPresentation != nil && viewModel.vault.operations.busySongIDs.isEmpty
        }

        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.title, song.effectiveDisplayTitle)
        XCTAssertEqual(
            presentation.message,
            ProjectIdentityReviewCopy.message(title: song.effectiveDisplayTitle, reason: presentation.review.reason)
        )
        XCTAssertTrue(presentation.message.contains("Nothing is archived until you choose."))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)

        // V2: identity resolution itself NEVER archives. A still-resolving
        // initiating song earns a fresh explicit Archive Now confirmation.
        // V3: that fresh confirmation captures its bound authorization first.
        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vault.dialogs.pendingArchiveConfirmation != nil }

        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertTrue(viewModel.vault.identityReviewViewModel.pendingReviews.isEmpty)
        XCTAssertEqual(
            try fixture.catalogStore().loadReviews().first { $0.id == presentation.review.id }?.resolution,
            .keepSeparate
        )
        let confirmation = try XCTUnwrap(
            viewModel.vault.dialogs.pendingArchiveConfirmation,
            "explicit Link/Keep Separate flow requires fresh Archive Now confirmation"
        )
        _ = try XCTUnwrap(confirmation.authorization, "V3 fresh confirmation must carry its captured token")
        XCTAssertEqual(confirmation.trigger, .manual)
        XCTAssertEqual(confirmation.songID, song.id)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)

        viewModel.vault.confirmPendingArchive()

        try await waitUntil("the confirmed archive to finish", on: viewModel) {
            viewModel.vault.dialogs.pendingArchiveConfirmation == nil && viewModel.vault.operations.busySongIDs.isEmpty
        }
        let transfers = try fixture.transferStore().allTransferRecords()
        XCTAssertFalse(transfers.isEmpty, viewModel.statusMessage ?? "confirmed archive produced no transfer")
        XCTAssertTrue(
            transfers.contains { VaultTransferOwnershipPolicy.isVerifiedTerminal($0.state) },
            viewModel.statusMessage ?? "confirmed archive did not finish a verified generation"
        )
    }

    func testPendingReviewsPresentOnAppearAndCancelDoesNotRetryArchive() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let existingID = ProjectID()
        let candidateID = ProjectID()
        let review = ProjectIdentityReview(
            existingProjectID: existingID,
            candidateProjectID: candidateID,
            reason: "The names match, but the files don’t clearly show it’s the same project."
        )
        try fixture.catalogStore().apply(ProjectCatalogReconciliation(
            entries: [
                ProjectCatalogEntry(
                    record: ProjectRecord(id: existingID, canonicalTitle: "Friends Workflow Song", locations: []),
                    evidence: ProjectIdentityEvidence(folderName: "Friends Workflow Song", cubaseFiles: [])
                ),
                ProjectCatalogEntry(
                    record: ProjectRecord(id: candidateID, canonicalTitle: "Friends Workflow Song copy", locations: []),
                    evidence: ProjectIdentityEvidence(folderName: "Friends Workflow Song", cubaseFiles: [])
                ),
            ],
            reviews: [review],
            metadataMigrations: [:]
        ))

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)

        viewModel.vault.presentPendingIdentityReviewsIfNeeded()

        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.review.id, review.id)
        XCTAssertEqual(presentation.title, "Friends Workflow Song")
        // V2 stable identity: entries carry no locations, so no song binds by
        // title alone, and a persisted review invents no authorization.
        XCTAssertNil(
            presentation.song,
            "persisted review must not bind an unrelated same-title song by title"
        )
        XCTAssertNil(presentation.trigger)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        viewModel.vault.cancelPresentedIdentityReview()

        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(viewModel.vault.identityReviewViewModel.pendingReviews.map(\.id), [review.id])
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertEqual(try fixture.catalogStore().loadReviews().first?.resolution, .pending)
    }

    func testPersistedReviewWithStableLocationDoesNotInventAuthorization() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let existingID = ProjectID()
        let candidateID = ProjectID()
        let review = ProjectIdentityReview(
            existingProjectID: existingID,
            candidateProjectID: candidateID,
            reason: "The names match, but the files don’t clearly show it’s the same project."
        )
        try fixture.catalogStore().apply(ProjectCatalogReconciliation(
            entries: [
                ProjectCatalogEntry(
                    record: ProjectRecord(
                        id: existingID,
                        canonicalTitle: "Friends Workflow Song",
                        locations: [ProjectLocation(
                            rootID: fixture.activeID,
                            relativePath: fixture.project.lastPathComponent,
                            kind: .active,
                            availability: .local
                        )]
                    ),
                    evidence: ProjectIdentityEvidence(folderName: "Friends Workflow Song", cubaseFiles: [])
                ),
                ProjectCatalogEntry(
                    record: ProjectRecord(
                        id: candidateID,
                        canonicalTitle: "Elsewhere",
                        locations: [ProjectLocation(
                            rootID: fixture.activeID,
                            relativePath: "Elsewhere",
                            kind: .active,
                            availability: .local
                        )]
                    ),
                    evidence: ProjectIdentityEvidence(folderName: "Elsewhere", cubaseFiles: [])
                ),
            ],
            reviews: [review],
            metadataMigrations: [:]
        ))

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let stable = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.presentPendingIdentityReviewsIfNeeded()
        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.song?.id, stable.id, "stable location/id must resolve the scanned song")
        XCTAssertNil(presentation.trigger, "persisted review carries no authorization even when stable")
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)

        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)
        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(
            viewModel.vault.dialogs.pendingArchiveConfirmation,
            "stable persisted resolution alone must not invent Archive Now/Done authorization"
        )
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
    }

    func testFailedIdentityResolutionDoesNotTriggerArchiveOrConfirmation() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let review = ProjectIdentityReview(
            existingProjectID: ProjectID(),
            candidateProjectID: ProjectID(),
            reason: "The names match, but the files don’t clearly show it’s the same project."
        )
        try fixture.catalogStore().apply(ProjectCatalogReconciliation(
            entries: [],
            reviews: [review],
            metadataMigrations: [:]
        ))

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()

        viewModel.vault.presentPendingIdentityReviewsIfNeeded()
        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.title, "this project")
        XCTAssertNil(presentation.song, "unknown IDs are failed resolution, never a title match")
        XCTAssertNil(presentation.trigger)

        viewModel.vault.resolvePresentedIdentityReview(as: .link)
        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation, "failed resolution must not trigger a new archive")
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
    }

    func testCurrentIntentLostBindingReportsSavedButUnavailable() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let first = ProjectID(rawValue: UUID(uuidString: "99999999-9999-4999-8999-999999999999")!)
        let second = ProjectID(rawValue: UUID(uuidString: "abababab-abab-4aba-8aba-abababababab")!)
        try seedDuplicateCatalogEntries(on: fixture, projectIDs: [first, second])

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.archiveInProjectVault(song, trigger: .manual)
        try await waitUntil("the identity review", on: viewModel) {
            viewModel.vault.dialogs.identityReviewPresentation != nil && viewModel.vault.operations.busySongIDs.isEmpty
        }
        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.trigger, .manual)

        // Project disappears before the decision: stable binding is lost.
        try FileManager.default.removeItem(at: fixture.project)

        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)

        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation, "lost binding must not earn fresh confirmation or auto-archive")
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertEqual(
            try fixture.catalogStore().loadReviews().first { $0.id == presentation.review.id }?.resolution,
            .keepSeparate
        )
        let status = try XCTUnwrap(viewModel.statusMessage, "lost binding needs actionable status")
        XCTAssertTrue(status.contains("Identity choice saved"))
        XCTAssertTrue(status.contains("changed or is unavailable"))
        XCTAssertTrue(status.contains("Refresh"))
        XCTAssertTrue(status.contains("Nothing was archived"))
    }

    func testExplicitWorkflowDoneResolutionCapturesAFreshTokenAndBacksUp() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let first = ProjectID(rawValue: UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
        let second = ProjectID(rawValue: UUID(uuidString: "44444444-4444-4433-8433-444444444444")!)
        try seedDuplicateCatalogEntries(on: fixture, projectIDs: [first, second])

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        XCTAssertNotEqual(song.workflowStatus, .done)

        // Done without a removal choice backs up at once; the backup stops at
        // the identity question.
        viewModel.vault.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the identity review", on: viewModel) {
            viewModel.vault.dialogs.identityReviewPresentation != nil && viewModel.vault.operations.busySongIDs.isEmpty
        }
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(presentation.trigger, .workflowDone)
        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .done)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)

        // Resolving it captures a fresh token and backs up without asking again.
        viewModel.vault.resolvePresentedIdentityReview(as: .link)
        try await waitUntil("the backup after the review", on: viewModel) {
            viewModel.vault.operations.busySongIDs.isEmpty
                && (try? fixture.transferStore().allTransferRecords().isEmpty) == false
        }
        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertEqual(viewModel.songs.first { $0.id == song.id }?.workflowStatus, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testResolvePersistenceFailureStaysVisibleAndQueuesNothing() async throws {
        let review = ProjectIdentityReview(
            existingProjectID: ProjectID(),
            candidateProjectID: ProjectID(),
            reason: "Conflicting fixture evidence"
        )
        let viewModel = ProjectIdentityReviewViewModel(reviews: [review])
        viewModel.persistenceOverride = { _, _ in throw NSError(domain: "nmh-test", code: 1) }

        XCTAssertFalse(viewModel.resolve(review.id, as: .keepSeparate))
        XCTAssertEqual(viewModel.pendingReviews.map(\.id), [review.id])

        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let first = ProjectID(rawValue: UUID(uuidString: "55555555-5555-4555-8555-555555555555")!)
        let second = ProjectID(rawValue: UUID(uuidString: "66666666-6666-4666-8666-666666666666")!)
        try seedDuplicateCatalogEntries(on: fixture, projectIDs: [first, second])

        let browser = fixture.viewModel(runtime: try fixture.runtime())
        await browser.scan()
        let song = try XCTUnwrap(browser.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        browser.vault.archiveInProjectVault(song, trigger: .manual)
        try await waitUntil("the identity review", on: browser) {
            browser.vault.dialogs.identityReviewPresentation != nil && browser.vault.operations.busySongIDs.isEmpty
        }
        let presentedID = try XCTUnwrap(browser.vault.dialogs.identityReviewPresentation?.review.id)
        browser.vault.identityReviewViewModel.persistenceOverride = { _, _ in throw NSError(domain: "nmh-test", code: 1) }

        browser.vault.resolvePresentedIdentityReview(as: .keepSeparate)

        XCTAssertNotNil(browser.vault.dialogs.identityReviewPresentation, "persistence failure must stay visible")
        XCTAssertEqual(browser.vault.identityReviewViewModel.pendingReviews.map(\.id), [presentedID])
        XCTAssertNil(browser.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(browser.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(browser.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(browser.vault.operations.activeOperation)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)

        browser.vault.identityReviewViewModel.persistenceOverride = nil
        browser.vault.resolvePresentedIdentityReview(as: .keepSeparate)
        try await waitUntil("the archive confirmation", on: browser) { browser.vault.dialogs.pendingArchiveConfirmation != nil }

        XCTAssertNil(browser.vault.dialogs.identityReviewPresentation)
        XCTAssertEqual(browser.vault.dialogs.pendingArchiveConfirmation?.trigger, .manual)
        XCTAssertEqual(browser.vault.dialogs.pendingArchiveConfirmation?.songID, song.id)
        XCTAssertNotNil(browser.vault.dialogs.pendingArchiveConfirmation?.authorization)
        browser.vault.cancelPendingArchive()
    }

    func testBackupCopyResolutionPreservesCopyOnlyScope() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.setSpaceIntent(.keepCopy) }
        let first = ProjectID(rawValue: UUID(uuidString: "77777777-7777-4777-8777-777777777777")!)
        let second = ProjectID(rawValue: UUID(uuidString: "88888888-8888-4888-8888-888888888888")!)
        try seedDuplicateCatalogEntries(on: fixture, projectIDs: [first, second])

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.vault.archiveInProjectVault(song, trigger: .backupCopy)
        try await waitUntil("the identity review", on: viewModel) {
            viewModel.vault.dialogs.identityReviewPresentation != nil && viewModel.vault.operations.busySongIDs.isEmpty
        }
        XCTAssertEqual(viewModel.vault.dialogs.identityReviewPresentation?.trigger, .backupCopy)

        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)

        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(
            viewModel.vault.dialogs.pendingArchiveConfirmation,
            "backup-copy resolution must not escalate to an Archive Now confirmation"
        )
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertNil(viewModel.vault.operations.activeOperation)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertTrue(viewModel.statusMessage?.contains("Create Backup Copy") == true)
        XCTAssertTrue(viewModel.statusMessage?.contains("Active project stays") == true)

        let current = try XCTUnwrap(viewModel.songs.first { $0.id == song.id })
        XCTAssertTrue(viewModel.vault.canArchiveInProjectVault(current))
        viewModel.vault.archiveInProjectVault(current, trigger: .backupCopy)
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.vault.operations.busySongIDs.isEmpty }
        XCTAssertFalse(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testStaleFallbackRootDoesNotAuthorizeAnotherProject() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-stale-root-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let elsewhereBookmark = try elsewhere.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let staleRootID = UUID()
        let activeURL = fixture.active
        try fixture.settingsStore.updateSettings { settings in
            settings.musicRoots.append(StoredMusicRoot(
                id: staleRootID,
                role: .scanOnly,
                displayName: activeURL.lastPathComponent,
                pathFallback: activeURL.path,
                securityScopedBookmark: elsewhereBookmark
            ))
        }
        let existingID = ProjectID()
        let candidateID = ProjectID()
        let review = ProjectIdentityReview(
            existingProjectID: existingID,
            candidateProjectID: candidateID,
            reason: "The names match, but the files don’t clearly show it’s the same project."
        )
        try fixture.catalogStore().apply(ProjectCatalogReconciliation(
            entries: [
                ProjectCatalogEntry(
                    record: ProjectRecord(
                        id: existingID,
                        canonicalTitle: "Friends Workflow Song",
                        locations: [ProjectLocation(
                            rootID: staleRootID,
                            relativePath: fixture.project.lastPathComponent,
                            kind: .active,
                            availability: .local
                        )]
                    ),
                    evidence: ProjectIdentityEvidence(folderName: "Friends Workflow Song", cubaseFiles: [])
                ),
                ProjectCatalogEntry(
                    record: ProjectRecord(
                        id: candidateID,
                        canonicalTitle: "Elsewhere",
                        locations: [ProjectLocation(
                            rootID: staleRootID,
                            relativePath: "Elsewhere",
                            kind: .active,
                            availability: .local
                        )]
                    ),
                    evidence: ProjectIdentityEvidence(folderName: "Elsewhere", cubaseFiles: [])
                ),
            ],
            reviews: [review],
            metadataMigrations: [:]
        ))

        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        XCTAssertNotNil(
            viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent },
            "fixture song must be scanned so the nil binding is meaningful"
        )
        viewModel.vault.presentPendingIdentityReviewsIfNeeded()
        let presentation = try XCTUnwrap(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(
            presentation.song,
            "stale fallback path must not authorize another project when the bookmark resolves elsewhere"
        )
        XCTAssertNil(presentation.trigger)

        viewModel.vault.resolvePresentedIdentityReview(as: .keepSeparate)
        XCTAssertNil(viewModel.vault.dialogs.identityReviewPresentation)
        XCTAssertNil(viewModel.vault.dialogs.pendingArchiveConfirmation)
        XCTAssertTrue(viewModel.vault.operations.busySongIDs.isEmpty)
        XCTAssertTrue(viewModel.vault.operations.pendingOperations.isEmpty)
        XCTAssertTrue(try fixture.transferStore().allTransferRecords().isEmpty)
        XCTAssertEqual(
            try fixture.catalogStore().loadReviews().first { $0.id == review.id }?.resolution,
            .keepSeparate
        )
    }

    func testAdoptedPendingLinkReplacesStoredKeepSeparateForSamePair() throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("nmh-identity-pair-\(UUID().uuidString).sqlite")
        defer { removeDatabase(at: databaseURL) }
        let store = try SQLiteProjectCatalogStore(databaseURL: databaseURL)
        let existingID = ProjectID(rawValue: UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa")!)
        let candidateID = ProjectID(rawValue: UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")!)
        let otherExisting = ProjectID(rawValue: UUID(uuidString: "cccccccc-cccc-cccc-cccc-cccccccccccc")!)
        let otherCandidate = ProjectID(rawValue: UUID(uuidString: "dddddddd-dddd-dddd-dddd-dddddddddddd")!)
        let rootID = UUID(uuidString: "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee")!
        func entry(for id: ProjectID, title: String) -> ProjectCatalogEntry {
            ProjectCatalogEntry(
                record: ProjectRecord(
                    id: id,
                    canonicalTitle: title,
                    locations: [ProjectLocation(rootID: rootID, relativePath: title, kind: .active)]
                ),
                evidence: ProjectIdentityEvidence(folderName: title, cubaseFiles: [])
            )
        }
        let oldReview = ProjectIdentityReview(
            existingProjectID: existingID,
            candidateProjectID: candidateID,
            reason: "old evidence",
            resolution: .keepSeparate
        )
        let unrelated = ProjectIdentityReview(
            existingProjectID: otherExisting,
            candidateProjectID: otherCandidate,
            reason: "unrelated",
            resolution: .keepSeparate
        )
        let initialEntries = [
            entry(for: existingID, title: "Same Song"),
            entry(for: candidateID, title: "Same Song copy"),
            entry(for: otherExisting, title: "Other Song"),
        ]
        try store.apply(ProjectCatalogReconciliation(
            entries: initialEntries,
            reviews: [oldReview, unrelated],
            metadataMigrations: [:]
        ))

        let viewModel = ProjectIdentityReviewViewModel(reviews: [], catalogStore: store)
        XCTAssertEqual(viewModel.reviews.count, 2)

        let newReview = ProjectIdentityReview(
            existingProjectID: existingID,
            candidateProjectID: candidateID,
            reason: "new evidence"
        )
        viewModel.adopt(newReview)
        let adoptedPair = viewModel.reviews.filter {
            Set([$0.existingProjectID, $0.candidateProjectID]) == Set([existingID, candidateID])
        }
        XCTAssertEqual(adoptedPair.count, 1)
        XCTAssertEqual(adoptedPair.first?.id, newReview.id)
        XCTAssertEqual(Set(viewModel.pendingReviews.map(\.id)), Set([newReview.id]))

        XCTAssertTrue(viewModel.resolve(newReview.id, as: .link))

        let stored = try store.loadReviews()
        let pairMatches = stored.filter {
            Set([$0.existingProjectID, $0.candidateProjectID]) == Set([existingID, candidateID])
        }
        XCTAssertEqual(pairMatches.count, 1, "expected single stored row for pair, got \(stored)")
        XCTAssertEqual(pairMatches.first?.id, newReview.id)
        XCTAssertEqual(pairMatches.first?.resolution, .link)
        XCTAssertEqual(Set(stored.map(\.id)), Set([newReview.id, unrelated.id]))
        XCTAssertEqual(
            try store.loadReviews().first(where: { $0.id == unrelated.id })?.resolution,
            .keepSeparate
        )
        XCTAssertEqual(
            Set(try store.loadEntries().map(\.record.id)),
            Set(initialEntries.map(\.record.id))
        )
        let inMemoryPair = viewModel.reviews.filter {
            Set([$0.existingProjectID, $0.candidateProjectID]) == Set([existingID, candidateID])
        }
        XCTAssertEqual(inMemoryPair.count, 1)
        XCTAssertEqual(inMemoryPair.first?.resolution, .link)
        XCTAssertTrue(viewModel.pendingReviews.isEmpty)

        let conflictRoot = UUID()
        let conflictLocation = ProjectLocation(rootID: conflictRoot, relativePath: "Same Folder", kind: .active)
        let conflictEvidence = ProjectIdentityEvidence(
            folderName: "Same Folder",
            cubaseFiles: [ProjectFileIdentity(name: "Same.cpr", byteCount: 10, modifiedAt: .distantPast)]
        )
        func conflictEntry(for id: ProjectID) -> ProjectCatalogEntry {
            ProjectCatalogEntry(
                record: ProjectRecord(id: id, canonicalTitle: "Same Folder", locations: [conflictLocation]),
                evidence: conflictEvidence
            )
        }
        let observation = ProjectCatalogObservation(
            canonicalTitle: "Same Folder",
            location: conflictLocation,
            evidence: conflictEvidence
        )
        let oldResult = try ProjectCatalogReconciler().reconcile(
            existing: [conflictEntry(for: existingID), conflictEntry(for: candidateID)],
            existingReviews: [oldReview],
            observation: observation
        )
        XCTAssertEqual(oldResult.entries.count, 2)
        let latestResult = try ProjectCatalogReconciler().reconcile(
            existing: [conflictEntry(for: existingID), conflictEntry(for: candidateID)],
            existingReviews: stored,
            observation: observation
        )
        XCTAssertEqual(latestResult.entries.count, 1)
        XCTAssertEqual(latestResult.entries.first?.record.id, existingID)
    }

    private func seedDuplicateCatalogEntries(on fixture: FriendsWorkflowFixture, projectIDs: [ProjectID]) throws {
        let cpr = fixture.project.appendingPathComponent("Friends Workflow Song.cpr")
        let attributes = try FileManager.default.attributesOfItem(atPath: cpr.path)
        let modifiedAt = try XCTUnwrap(attributes[.modificationDate] as? Date)
        let byteCount = try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
        let evidence = ProjectIdentityEvidence(
            folderName: fixture.project.lastPathComponent,
            cubaseFiles: [ProjectFileIdentity(
                name: "Friends Workflow Song.cpr",
                byteCount: byteCount,
                modifiedAt: modifiedAt
            )]
        )
        let entries = projectIDs.map { projectID in
            ProjectCatalogEntry(
                record: ProjectRecord(
                    id: projectID,
                    canonicalTitle: "Friends Workflow Song",
                    locations: [ProjectLocation(
                        rootID: fixture.activeID,
                        relativePath: fixture.project.lastPathComponent,
                        kind: .active,
                        availability: .local
                    )],
                    workflowState: .prod
                ),
                evidence: evidence
            )
        }
        try fixture.catalogStore().apply(
            ProjectCatalogReconciliation(entries: entries, reviews: [], metadataMigrations: [:])
        )
    }

    private func removeDatabase(at url: URL) {
        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
    }
}
