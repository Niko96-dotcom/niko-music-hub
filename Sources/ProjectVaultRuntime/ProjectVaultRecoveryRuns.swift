import AppCore
import Foundation

/// The Settings ▸ Project Vault work that quit must ask about (ADR-019): exporting or opening a recovery
/// copy, and the test restore.
///
/// Rules it owns:
///
/// - The job center's entry is the one guard against a second run. A run starts only when it claims its
///   source (`ShellJobStatusCenter.claimExtraJob`); otherwise it returns `nil` and does nothing. The
///   export and the open share `recoveryCopy`, so one cannot start while the other runs, even after
///   SwiftUI rebuilt the Settings section.
/// - The file work runs off the main actor, so ⌘Q and the quit alert stay responsive while it runs.
/// - The entry lives exactly as long as the file work and ends however the work ends. It registers no
///   cancel: the copy, its checks and the test restore cannot stop part-way, so a confirmed quit waits
///   for them up to the termination deadline.
///
/// Settings builds one per call from `ToolContext.jobStatusCenter`; the state lives in the center.
public struct ProjectVaultRecoveryRuns: Sendable {
    private let jobStatusCenter: ShellJobStatusCenter

    public init(jobStatusCenter: ShellJobStatusCenter) {
        self.jobStatusCenter = jobStatusCenter
    }

    /// Exports a recovery copy to `destination`; `nil` when a recovery copy is already being exported or opened.
    public func exportRecoveryCopy(
        with service: ProjectVaultRecoveryService,
        to destination: URL
    ) async -> Result<Void, any Error>? {
        await runRecoveryCopy(ShellJobStatusCopy.exportingRecoveryCopy) {
            try service.exportRecoveryBundle(to: destination)
        }
    }

    /// Validates the copy at `bundleURL`, stages it as a separate library and runs `launch` with it; `nil`
    /// when a recovery copy is already being exported or opened. The entry lasts until `launch` returns, so
    /// Settings offers no second run while the separate library is still starting.
    public func openRecoveryCopy(
        at bundleURL: URL,
        launching launch: @escaping @Sendable (ProjectVaultRecoveredLibrary) async -> Void
    ) async -> Result<ProjectVaultRecoveredLibrary, any Error>? {
        await runRecoveryCopy(ShellJobStatusCopy.openingRecoveryCopy, then: launch) {
            try ProjectVaultRecoveryService.importRecoveredLibrary(from: bundleURL)
        }
    }

    /// Runs the test restore on its own temporary fixture; `nil` when one is already running.
    public func testRestore(
        using drill: ProjectVaultRestoreDrill = ProjectVaultRestoreDrill()
    ) async -> Result<ProjectVaultRestoreDrillResult, any Error>? {
        guard jobStatusCenter.claimExtraJob(
            sourceID: ShellJobExtraSourceID.restoreDrill,
            status: ShellJobStatusCopy.testingRestore
        ) else { return nil }
        defer { jobStatusCenter.setExtraJob(sourceID: ShellJobExtraSourceID.restoreDrill, status: nil) }
        return await Self.offTheMainActor { try drill.run() }
    }

    /// The export and the open, under the one `recoveryCopy` entry; `finish` runs with the work's value
    /// while the entry still holds.
    func runRecoveryCopy<Value: Sendable>(
        _ status: ShellJobStatus,
        then finish: (@Sendable (Value) async -> Void)? = nil,
        _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, any Error>? {
        guard jobStatusCenter.claimExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: status) else {
            return nil
        }
        defer { jobStatusCenter.setExtraJob(sourceID: ShellJobExtraSourceID.recoveryCopy, status: nil) }
        let result = await Self.offTheMainActor(work)
        if case .success(let value) = result, let finish {
            await finish(value)
        }
        return result
    }

    /// Runs blocking file work on a background thread; the caller awaits it to the end, also when its own
    /// task is cancelled, so the entry never ends before the work does.
    private static func offTheMainActor<Value: Sendable>(
        _ work: @escaping @Sendable () throws -> Value
    ) async -> Result<Value, any Error> {
        await Task.detached(priority: .userInitiated) {
            Result { try work() }
        }.value
    }
}
