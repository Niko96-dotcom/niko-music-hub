import AppCore
@testable import FeatureArchiveBrowser
import Foundation
import ProjectVaultRuntime
import XCTest

/// Archive Now and Done while a Keep Local review is pending: no removal
/// prompt is ever presented; a plain message points at the review and a
/// copy-only archive may still proceed explicitly. Disposable fixture roots.
@MainActor
final class KeepLocalReviewRequiredTests: XCTestCase {
    func testArchiveNowShowsReviewMessageAndCapturesCopyOnly() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.keepLocalReviewRequired = true }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vaultDialogs.pendingArchiveConfirmation)
        XCTAssertEqual(pending.trigger, .manual)
        XCTAssertFalse(pending.willRemoveActiveCopy, "no removal prompt while review is required")
        let bound = try XCTUnwrap(pending.authorization)
        XCTAssertEqual(bound.maximumDestructiveness, .copyOnly)
        XCTAssertEqual(
            viewModel.statusBaseMessage,
            ProjectVaultConfirmationCopy.keepLocalReviewRequiredArchiveNowMessage
        )

        viewModel.confirmPendingArchive()
        try await waitUntil("the Vault queue to finish", on: viewModel) { viewModel.projectVaultBusySongIDs.isEmpty }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    /// Unreadable settings used to read as "no review pending" and request
    /// removal; the capture now refuses before it asks the runtime.
    func testArchiveNowRefusesWhenSettingsAreUnreadable() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        UserDefaults(suiteName: fixture.suite)?.set(
            Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8),
            forKey: "nikoMusicHub.settings"
        )
        XCTAssertThrowsError(try fixture.settingsStore.loadSettings(), "precondition: saved settings are unreadable")
        let refusal = try XCTUnwrap(ArchiveWriteGuardError.settingsUnreadable.errorDescription)

        viewModel.requestArchiveNow(for: song)
        // A footer change does not send through the view model's `objectWillChange`, so this
        // wait follows the footer itself.
        try await waitUntil("the refusal in the footer", onEachOf: viewModel.$footer) { viewModel.statusBaseMessage == refusal }

        XCTAssertNil(viewModel.vaultDialogs.pendingArchiveConfirmation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testDoneOffersNoFreeSpaceWhileReviewRequired() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.keepLocalReviewRequired = true }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        // No removal while review is required, so Done opens no dialog: it
        // marks Done and backs up, and the folder stays.
        viewModel.requestWorkflowDoneArchive(for: song)
        try await waitUntil("the song marked Done and backed up", on: viewModel) {
            viewModel.songs.first { $0.id == song.id }?.workflowStatus == .done
                && viewModel.projectVaultBusySongIDs.isEmpty
        }
        XCTAssertNil(viewModel.vaultDialogs.pendingArchiveConfirmation, "no free-space removal while review is required")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.project.path))
    }

    func testRemovalPromptReturnsAfterReviewCleared() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        try fixture.settingsStore.updateSettings { $0.vault.keepLocalReviewRequired = true }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        // Done Reviewing: clear the flag, keep the pins.
        try fixture.settingsStore.updateSettings { $0.vault.keepLocalReviewRequired = false }

        viewModel.requestArchiveNow(for: song)
        try await waitUntil("the archive confirmation", on: viewModel) { viewModel.vaultDialogs.pendingArchiveConfirmation != nil }

        let pending = try XCTUnwrap(viewModel.vaultDialogs.pendingArchiveConfirmation)
        XCTAssertTrue(pending.willRemoveActiveCopy, "normal removal rules return after Done Reviewing")
        XCTAssertEqual(pending.authorization?.maximumDestructiveness, .mayRemoveActiveCopy)
        viewModel.cancelPendingArchive()
    }
}
