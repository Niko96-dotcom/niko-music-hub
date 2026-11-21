import AppCore
import Foundation
import NikoMusicCore

extension LiveProjectVaultRuntime {
    public func restoreProgress(for projectID: ProjectID) async -> ProjectVaultRestoreProgress? {
        guard let record = try? transferStore.recoverableRestoreRecords()
            .filter({ $0.projectID == projectID && $0.error == nil && $0.failureReason == nil })
            .max(by: { $0.updatedAt < $1.updatedAt }) else { return nil }
        let copiedBytes = Self.stagingCopiedBytes(at: record.stagingURL, totalBytes: record.manifest.totalBytes)
        return ProjectVaultRestoreProgress(phase: record.phase, manifest: record.manifest, copiedBytes: copiedBytes)
    }

    public func restoreOptions(snapshot: ProjectVaultRuntimeSnapshot) async throws -> ProjectVaultRestoreOptions? {
        let configuration = try configuration()
        guard let archive = try transferStore.verifiedArchiveGeneration(projectID: snapshot.record.id),
              let manifest = archive.manifest else {
            throw ProjectVaultRuntimeError.noVerifiedArchive
        }
        return ProjectVaultRestoreOptions(manifest: manifest, activeRoot: configuration.active.url,
            destinationRelativePath: archive.sourceURL.lastPathComponent)
    }

    public func restoreAndOpen(snapshot: ProjectVaultRuntimeSnapshot) async throws -> VaultRestoreRecord {
        try await restoreAndOpen(snapshot: snapshot, selectedProjectRelativePath: nil, destinationRelativePath: nil)
    }

    public func restoreAndOpen(snapshot: ProjectVaultRuntimeSnapshot, selectedProjectRelativePath: String?, destinationRelativePath: String?) async throws -> VaultRestoreRecord {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard !settings.vault.automationEmergencyStop else { throw ProjectVaultRuntimeError.emergencyStop }
        guard try transferStore.verifiedArchiveGeneration(projectID: snapshot.record.id) != nil else {
            throw ProjectVaultRuntimeError.noVerifiedArchive
        }
        let engine = makeRestoreEngine(
            configuration,
            provider: archiveProvider(root: configuration.archive.url),
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        let relativePath = destinationRelativePath ?? snapshot.transfer?.sourceURL.lastPathComponent
            ?? snapshot.record.canonicalTitle
        // Fail closed: persist Keep Local before any materialization or DAW
        // open. A settings-write failure aborts before the engine runs, so a
        // failed pin never reports a successful unpinned restore and no
        // interruption window permits later background rearchive.
        try prePersistRestoreProtection(projectID: snapshot.record.id, relativePath: relativePath, activeRoot: configuration.active.url)
        do {
            let record = try await engine.restoreAndOpen(projectID: snapshot.record.id, destinationRelativePath: relativePath, selectedProjectRelativePath: selectedProjectRelativePath)
            // A restored Active copy must stay local until the owner says
            // otherwise: pin the catalog project ID plus the actual Active
            // folder identity before any rearchive can observe the copy.
            // Workflow metadata is untouched; only the Keep Local set changes.
            persistRestoredKeepLocal(projectID: record.projectID, destinationURL: record.destinationURL)
            return record
        } catch {
            // A DAW-open failure still leaves a verified local copy behind.
            // Keep it pinned under the same keys so retry stays local.
            persistKeepLocalForVerifiedDestination(projectID: snapshot.record.id)
            throw error
        }
    }

    public func retryRestore(id: UUID) async throws -> VaultRestoreRecord {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard !settings.vault.automationEmergencyStop else { throw ProjectVaultRuntimeError.emergencyStop }
        let engine = makeRestoreEngine(
            configuration,
            provider: archiveProvider(root: configuration.archive.url),
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        // Fail closed before any materialization or DAW open: pin the known
        // intended Active destination first. A settings-write failure aborts
        // before the engine runs, so retry never materializes unpinned. A
        // storage read error propagates here before the engine re-reads, so a
        // transient failure never falls through to unprotected materialization.
        if let known = try transferStore.restoreRecord(id: id) {
            try prePersistRestoreProtection(projectID: known.projectID, destinationURL: known.destinationURL, activeRoot: configuration.active.url)
        }
        do {
            let record = try await engine.retryRestore(id: id)
            persistRestoredKeepLocal(projectID: record.projectID, destinationURL: record.destinationURL)
            return record
        } catch {
            if let known = try? transferStore.restoreRecord(id: id) {
                persistKeepLocalForVerifiedDestination(projectID: known.projectID)
            }
            throw error
        }
    }

    /// Pins a restored Active copy under the catalog project ID plus the
    /// actual Active folder, so a later archive observes Keep Local before it
    /// can remove the copy.
    /// Metadata-only: the Vault generation, catalog rows, and song metadata
    /// are untouched, and workflow status never changes here.
    func persistRestoredKeepLocal(projectID: ProjectID, destinationURL: URL) {
        let project = KeepLocalPins.Project(projectIDs: [projectID], folders: [destinationURL])
        try? settingsStore.updateSettings { settings in
            settings.vault.keepLocalPins.pin(project)
        }
    }

    /// Throwing pre-materialization pin. Must run before any copy/promote/DAW
    /// open on ordinary and retry paths; callers propagate the error
    /// fail-closed so a settings-write failure never reports a successful
    /// unpinned restore.
    private func persistRestoredKeepLocalThrowing(projectID: ProjectID, destinationURL: URL) throws {
        let project = KeepLocalPins.Project(projectIDs: [projectID], folders: [destinationURL])
        try settingsStore.updateSettings { settings in
            settings.vault.keepLocalPins.pin(project)
        }
    }

    /// Safely resolves an intended Active destination exactly like the restore
    /// engine: rejects empty/absolute/dot segments, requires strict containment
    /// in the Active root, and rejects the root itself plus the staging tree.
    /// Returns the resolved candidate, or nil when the relative path is not a
    /// safely contained Active destination. Never touches the filesystem.
    private func safeRestoreDestinationURL(relativePath: String, activeRoot: URL) -> URL? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        let resolvedRoot = activeRoot.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = resolvedRoot.appendingPathComponent(relativePath, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        return safeContainedRestoreDestination(candidate, activeRoot: resolvedRoot)
    }

    /// Validates an already-resolved Active URL (notably retry records) with
    /// the same containment rules. Returns the resolved URL when safely
    /// contained, otherwise nil. Never pins an unvalidated escape path.
    private func safeContainedRestoreDestination(_ url: URL, activeRoot: URL) -> URL? {
        let resolvedRoot = activeRoot.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = resolvedRoot.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count > rootComponents.count,
              Array(candidateComponents.prefix(rootComponents.count)) == rootComponents else {
            return nil
        }
        if VaultFolders.isInReservedActiveFolder(candidate, activeRoot: resolvedRoot) {
            return nil
        }
        return candidate
    }

    /// Fail-closed pre-persist for a user-requested restore by relative path.
    /// Pins the project identity plus the safely resolved intended Active path
    /// before any materialization/DAW open. When the relative path is not
    /// safely contained, pins only the project identity (conservative) and lets
    /// the engine report invalidDestination with its existing protections.
    /// Never unpins on failure; settings errors propagate to abort the restore.
    func prePersistRestoreProtection(projectID: ProjectID, relativePath: String, activeRoot: URL) throws {
        if let destination = safeRestoreDestinationURL(relativePath: relativePath, activeRoot: activeRoot) {
            try persistRestoredKeepLocalThrowing(projectID: projectID, destinationURL: destination)
        } else {
            try settingsStore.updateSettings { settings in
                settings.vault.keepLocalPins.pin(KeepLocalPins.Project(projectIDs: [projectID]))
            }
        }
    }

    /// Fail-closed pre-persist for retry by already-stored destination URL.
    /// Pins only a safely contained Active path plus the project identity.
    func prePersistRestoreProtection(projectID: ProjectID, destinationURL: URL, activeRoot: URL) throws {
        if let safe = safeContainedRestoreDestination(destinationURL, activeRoot: activeRoot) {
            try persistRestoredKeepLocalThrowing(projectID: projectID, destinationURL: safe)
        } else {
            try settingsStore.updateSettings { settings in
                settings.vault.keepLocalPins.pin(KeepLocalPins.Project(projectIDs: [projectID]))
            }
        }
    }

    /// Pins the verified Active destination after a failed attempt (notably a
    /// DAW-open failure) that still restored a verified local copy. Failures
    /// without a verified destination pin nothing; settings errors never mask
    /// the original restore error.
    func persistKeepLocalForVerifiedDestination(projectID: ProjectID) {
        guard let latest = try? transferStore.recoverableRestoreRecords()
            .filter({ $0.projectID == projectID && $0.failureReason == nil })
            .max(by: { $0.updatedAt < $1.updatedAt }),
              FileManager.default.fileExists(atPath: latest.destinationURL.path),
              (try? VaultManifestBuilder().verify(latest.manifest, at: latest.destinationURL)) != nil else {
            return
        }
        persistRestoredKeepLocal(projectID: projectID, destinationURL: latest.destinationURL)
    }

    /// NMH-054: honest bytes-from-disk for the determinate restore bar.
    /// Sums logical sizes of regular files under staging; clamps to `totalBytes`.
    /// Returns 0 when staging does not exist yet or holds no files, and nil when
    /// the size cannot be read (callers fall back to the phase checklist).
    static func stagingCopiedBytes(at stagingURL: URL, totalBytes: Int64) -> Int64? {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: stagingURL.path, isDirectory: &isDirectory) else {
            return 0
        }
        // A lone staging file (not a directory) counts directly.
        if !isDirectory.boolValue {
            do {
                let values = try stagingURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values.isRegularFile == true, let size = values.fileSize, size >= 0 {
                    return min(Int64(size), max(totalBytes, 0))
                }
                return 0
            } catch {
                return nil
            }
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let enumerator = fileManager.enumerator(
            at: stagingURL,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true else { continue }
                guard let size = values.fileSize, size >= 0 else { continue }
                let (next, overflow) = total.addingReportingOverflow(Int64(size))
                if overflow {
                    return min(total, max(totalBytes, 0))
                }
                total = next
                if totalBytes > 0, total >= totalBytes {
                    return totalBytes
                }
            } catch {
                return nil
            }
        }
        if totalBytes > 0 {
            return min(total, totalBytes)
        }
        return total
    }
}
