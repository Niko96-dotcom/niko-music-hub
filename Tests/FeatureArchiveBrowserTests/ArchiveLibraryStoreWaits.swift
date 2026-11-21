import Combine
import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import XCTest

// The archive's own waits; they read state internal to FeatureArchiveBrowser. The general
// waits are in `CoreTestSupport/EventWaits.swift`.

/// Waits until `condition` holds, checked on each publish of any archive owner. Each owner
/// publishes only its own changes (a view observes the owners it reads), so a test that waits on
/// the archive as a whole waits on the store and every owner it wires.
@MainActor
func waitUntil(
    _ what: String,
    on store: ArchiveLibraryStore,
    timeout: TimeInterval = eventWaitTimeout,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: @escaping @MainActor () -> Bool
) async throws {
    try await CoreTestSupport.waitUntil(
        what, on: store, store.page, store.browse, store.songAnalysis, store.addressBook, store.fileAccess,
        store.metadata, store.vault.observation, store.vault.operations, store.vault.dialogs, store.previewSession,
        timeout: timeout, file: file, line: line, condition
    )
}

extension ArchiveLibraryStore {
    /// The publishes of the store and of every owner it wires but the preview session: what the
    /// former view model forwarded. A test that counts the archive's publishes counts these.
    var ownerChanges: AnyPublisher<Void, Never> {
        let owners: [ObservableObjectPublisher] = [
            objectWillChange, page.objectWillChange, browse.objectWillChange, songAnalysis.objectWillChange,
            addressBook.objectWillChange, fileAccess.objectWillChange, metadata.objectWillChange,
            vault.observation.objectWillChange, vault.operations.objectWillChange, vault.dialogs.objectWillChange,
        ]
        return Publishers.MergeMany(owners).eraseToAnyPublisher()
    }

    /// Awaits the Project Vault queue until it holds no operation: every operation queued so far,
    /// and each one queued after it, has finished. All Vault work an action starts runs there, so
    /// this is also the barrier after actions that must start nothing.
    func waitForVaultQueueToDrain(file: StaticString = #filePath, line: UInt = #line) async throws {
        while let queue = vault.operations.queueTask {
            try await waitFor("the Project Vault queue", queue, file: file, line: line)
            if vault.operations.queueTask == queue { return }
        }
    }

    /// The barrier after Vault actions that must start nothing. An authorization capture and a
    /// restore-options load start at once and run outside the queue, so neither may be in
    /// flight; the queue then runs whatever it holds, so a queued operation reaches the runtime
    /// before the caller counts the runtime's calls.
    func waitForRefusedVaultActionsToSettle(file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertNil(vault.dialogs.captureSongID, "a refused action started an authorization capture", file: file, line: line)
        XCTAssertFalse(vault.dialogs.restoreOptionsLoading, "a refused action started a restore-options load", file: file, line: line)
        try await waitForVaultQueueToDrain(file: file, line: line)
    }

    /// Awaits the scan orchestrator's drains of queued watcher work, and each drain one of them
    /// queued, until the last one has finished (or found nothing to do).
    func waitForQueuedScanDrains(file: StaticString = #filePath, line: UInt = #line) async throws {
        while let drain = scanOrchestrator.queuedDrain {
            try await waitFor("the queued scan drain", drain, file: file, line: line)
            if scanOrchestrator.queuedDrain == drain { return }
        }
    }
}
