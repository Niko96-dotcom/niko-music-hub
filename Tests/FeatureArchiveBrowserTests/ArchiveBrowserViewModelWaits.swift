import CoreTestSupport
@testable import FeatureArchiveBrowser
import Foundation
import XCTest

// The archive's own waits; they read state internal to FeatureArchiveBrowser. The general
// waits are in `CoreTestSupport/EventWaits.swift`.

extension ArchiveBrowserViewModel {
    /// Awaits the Project Vault queue until it holds no operation: every operation queued so far,
    /// and each one queued after it, has finished. All Vault work an action starts runs there, so
    /// this is also the barrier after actions that must start nothing.
    func waitForVaultQueueToDrain(file: StaticString = #filePath, line: UInt = #line) async throws {
        while let queue = vaultOperations.queueTask {
            try await waitFor("the Project Vault queue", queue, file: file, line: line)
            if vaultOperations.queueTask == queue { return }
        }
    }

    /// The barrier after Vault actions that must start nothing. An authorization capture and a
    /// restore-options load start at once and run outside the queue, so neither may be in
    /// flight; the queue then runs whatever it holds, so a queued operation reaches the runtime
    /// before the caller counts the runtime's calls.
    func waitForRefusedVaultActionsToSettle(file: StaticString = #filePath, line: UInt = #line) async throws {
        XCTAssertNil(vaultDialogs.captureSongID, "a refused action started an authorization capture", file: file, line: line)
        XCTAssertFalse(vaultDialogs.restoreOptionsLoading, "a refused action started a restore-options load", file: file, line: line)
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
