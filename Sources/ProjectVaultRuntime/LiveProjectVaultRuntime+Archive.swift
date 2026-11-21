import AppCore
import Foundation
import NikoMusicCore

extension LiveProjectVaultRuntime {
    /// Inputs resolved once per `archive(song:trigger:)` call and shared by its steps.
    private struct ArchiveContext {
        let song: Song
        let trigger: ProjectVaultArchiveTrigger
        let settings: AppSettings
        let configuration: Configuration
        let provider: any ArchiveStorageProvider
    }

    /// A canonical source path is not a content identity: Restore/Edit can
    /// repopulate the same Active folder after an older terminal archive.
    /// Observes the current tree once and memoizes each terminal comparison so
    /// the two catalog lookup paths cannot hash a large project twice.
    private struct VerifiedTerminalReuseCheck {
        let sourceURL: URL
        let archiveRootURL: URL
        let sourceManifestBuilder: @Sendable (URL) throws -> VaultManifest
        let provider: any ArchiveStorageProvider
        private let archiveManifestBuilder = VaultManifestBuilder()
        private var observedSourceManifest: VaultManifest?
        private var terminalIdentityMatches: [UUID: Bool] = [:]
        private var terminalUsability: [UUID: Bool] = [:]

        init(
            sourceURL: URL,
            archiveRootURL: URL,
            sourceManifestBuilder: @escaping @Sendable (URL) throws -> VaultManifest,
            provider: any ArchiveStorageProvider
        ) {
            self.sourceURL = sourceURL
            self.archiveRootURL = archiveRootURL
            self.sourceManifestBuilder = sourceManifestBuilder
            self.provider = provider
        }

        mutating func matchesCurrentSource(_ transfer: VaultTransferRecord) throws -> Bool {
            if let cached = terminalIdentityMatches[transfer.id] { return cached }
            let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath()
            let expectedGeneration = VaultFolders.generation(
                in: archiveRootURL,
                projectID: transfer.projectID,
                transferID: transfer.id
            )
            guard transfer.sourceURL.standardizedFileURL.resolvingSymlinksInPath().path == canonicalSource.path,
                  transfer.destinationURL.standardizedFileURL.resolvingSymlinksInPath().path == expectedGeneration.standardizedFileURL.resolvingSymlinksInPath().path,
                  let expected = transfer.manifest,
                  transfer.manifestID == expected.id else {
                terminalIdentityMatches[transfer.id] = false
                return false
            }
            do {
                try expected.validatePersistedContentEnvelope()
            } catch {
                terminalIdentityMatches[transfer.id] = false
                return false
            }
            let observed: VaultManifest
            if let observedSourceManifest {
                observed = observedSourceManifest
            } else {
                observed = try sourceManifestBuilder(sourceURL)
                observedSourceManifest = observed
            }
            let matches = expected.hasSameImmutableContent(as: observed)
            terminalIdentityMatches[transfer.id] = matches
            return matches
        }

        mutating func hasUsableArchiveGeneration(_ transfer: VaultTransferRecord) async throws -> Bool {
            if let cached = terminalUsability[transfer.id] { return cached }
            let isUsable = try await LiveProjectVaultRuntime.hasUsableArchiveGeneration(
                transfer,
                provider: provider,
                manifestBuilder: archiveManifestBuilder
            )
            terminalUsability[transfer.id] = isUsable
            return isUsable
        }
    }

    /// Capture API usable before confirmation (no lease, no transfer). Binds
    /// source path + filesystem object, song/catalog identity where known,
    /// current root IDs + paths + filesystem objects, trigger, and the
    /// destructiveness ceiling. Stable live gates are checked now for removal
    /// requests so the UI can fall back to a copy-only capture; a copy-only
    /// capture (`removingActiveCopy: false`) is always permitted, even when
    /// live gates would forbid removal. Volatile activity probes run at
    /// execution. Never binds titles, never mutates settings.
    public func captureArchiveAuthorization(
        for song: Song,
        trigger: ProjectVaultArchiveTrigger,
        removingActiveCopy: Bool,
        catalogProjectID: ProjectID?
    ) async throws -> ProjectVaultArchiveAuthorization {
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard settings.vault.isEnabled else { throw ProjectVaultRuntimeError.disabled }
        if trigger == .backupCopy, removingActiveCopy {
            throw ProjectVaultAuthorizationError.backupCopyRemovalForbidden
        }
        let maximum: ProjectVaultArchiveDestructiveness = removingActiveCopy ? .mayRemoveActiveCopy : .copyOnly
        let canonicalSource = ProjectVaultArchiveAuthorization.canonicalPath(for: song.folderPath)
        guard FileManager.default.fileExists(atPath: song.folderPath.path) else {
            throw ProjectVaultRuntimeError.sourceUnavailable(title: song.effectiveDisplayTitle)
        }
        let identity: ProjectVaultSourceFileSystemIdentity
        do {
            identity = try ProjectVaultArchiveAuthorization.fileSystemIdentity(at: song.folderPath)
        } catch {
            throw ProjectVaultRuntimeError.sourceUnavailable(title: song.effectiveDisplayTitle)
        }
        if removingActiveCopy {
            // A pending Keep Local review refuses removal captures even with
            // Emergency Stop cleared. Copy-only captures stay allowed; the
            // execution gate re-reads live settings so a stale token cannot
            // bypass this either.
            guard !settings.vault.keepLocalReviewRequired else { throw ProjectVaultRuntimeError.keepLocalReviewRequired }
            guard !settings.vault.automationEmergencyStop else { throw ProjectVaultRuntimeError.emergencyStop }
            if trigger == .manual {
                guard settings.vault.independentBackupConfirmed else {
                    throw ProjectVaultRuntimeError.independentBackupRequired
                }
            } else {
                // Done removal is user-initiated: it honors the explicit
                // free-space intent plus the backup acknowledgement. A
                // copy-only capture stays copy-only; only an explicit removal
                // capture may proceed.
                try validateAutomaticArchivingEligibility(settings: settings, song: song)
                if let refusal = ProjectVaultRolloutPolicy.userInitiatedRefusal(settings.vault, removing: true) {
                    throw refusal
                }
            }
            let project = KeepLocalPins.Project(
                projectIDs: catalogProjectID.map { [$0] } ?? [],
                songIDs: [song.id],
                folders: [song.folderPath]
            )
            guard !settings.vault.keepLocalPins.contains(project) else {
                throw ProjectVaultRuntimeError.keepLocal
            }
        }
        let activeRootIdentity: ProjectVaultSourceFileSystemIdentity
        do {
            activeRootIdentity = try ProjectVaultArchiveAuthorization.fileSystemIdentity(at: configuration.active.url)
        } catch {
            throw ProjectVaultRuntimeError.rootUnavailable(.active)
        }
        let archiveRootIdentity: ProjectVaultSourceFileSystemIdentity
        do {
            archiveRootIdentity = try ProjectVaultArchiveAuthorization.fileSystemIdentity(at: configuration.archive.url)
        } catch {
            throw ProjectVaultRuntimeError.rootUnavailable(.archive)
        }
        return ProjectVaultArchiveAuthorization(
            sourceCanonicalPath: canonicalSource,
            sourceFileSystemIdentity: identity,
            songID: song.id,
            catalogProjectID: catalogProjectID,
            activeRootID: configuration.active.id,
            activeRootCanonicalPath: ProjectVaultArchiveAuthorization.canonicalPath(for: configuration.active.url),
            activeRootFileSystemIdentity: activeRootIdentity,
            archiveRootID: configuration.archive.id,
            archiveRootCanonicalPath: ProjectVaultArchiveAuthorization.canonicalPath(for: configuration.archive.url),
            archiveRootFileSystemIdentity: archiveRootIdentity,
            trigger: trigger,
            maximumDestructiveness: maximum,
            authorizedAt: now()
        )
    }

    public func archive(song: Song, trigger: ProjectVaultArchiveTrigger) async throws -> ProjectVaultRuntimeSnapshot {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        return try await performArchive(song: song, trigger: trigger, authorization: nil)
    }

    public func archive(
        song: Song,
        trigger: ProjectVaultArchiveTrigger,
        authorization: ProjectVaultArchiveAuthorization
    ) async throws -> ProjectVaultRuntimeSnapshot {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        return try await performArchive(song: song, trigger: trigger, authorization: authorization)
    }

    private func performArchive(
        song: Song,
        trigger: ProjectVaultArchiveTrigger,
        authorization: ProjectVaultArchiveAuthorization?
    ) async throws -> ProjectVaultRuntimeSnapshot {
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard settings.vault.isEnabled else { throw ProjectVaultRuntimeError.disabled }
        if trigger == .workflowDone {
            try validateAutomaticArchivingEligibility(settings: settings, song: song)
        }
        let executionStart = now()
        if let authorization {
            try validateConfirmationAuthorization(
                authorization,
                for: song,
                trigger: trigger,
                configuration: configuration,
                executionStart: executionStart
            )
            if trigger == .backupCopy, authorization.permitsRemoval {
                throw ProjectVaultAuthorizationError.backupCopyRemovalForbidden
            }
            let liveIdentity: ProjectVaultSourceFileSystemIdentity
            do {
                liveIdentity = try ProjectVaultArchiveAuthorization.fileSystemIdentity(at: song.folderPath)
            } catch {
                if !FileManager.default.fileExists(atPath: song.folderPath.path) {
                    throw ProjectVaultRuntimeError.sourceUnavailable(title: song.effectiveDisplayTitle)
                }
                throw ProjectVaultAuthorizationError.sourceIdentityMismatch
            }
            guard liveIdentity == authorization.sourceFileSystemIdentity else {
                throw ProjectVaultAuthorizationError.sourceIdentityMismatch
            }
        }

        let persistedSourceTransfer = try latestTransfer(sourceURL: song.folderPath)
        if let persistedSourceTransfer, VaultTransferOwnershipPolicy.ownsProject(persistedSourceTransfer.state) {
            throw ProjectVaultRuntimeError.transferOwned
        }

        let context = ArchiveContext(
            song: song,
            trigger: trigger,
            settings: settings,
            configuration: configuration,
            provider: archiveProvider(root: configuration.archive.url)
        )
        var reuseCheck = VerifiedTerminalReuseCheck(
            sourceURL: song.folderPath,
            archiveRootURL: configuration.archive.url,
            sourceManifestBuilder: sourceManifestBuilder,
            provider: context.provider
        )

        if let persistedSourceTransfer,
           VaultTransferOwnershipPolicy.isVerifiedTerminal(persistedSourceTransfer.state),
           try catalogStore.loadEntries().contains(where: {
                $0.record.id == persistedSourceTransfer.projectID
            }),
           try reuseCheck.matchesCurrentSource(persistedSourceTransfer),
           try await reuseCheck.hasUsableArchiveGeneration(persistedSourceTransfer) {
             let entry = try ensureCatalogEntry(for: song, configuration: configuration)
            try validateCatalogBinding(authorization, entry: entry)
            return try await reuseVerifiedTerminal(
                persistedSourceTransfer,
                entry: entry,
                context: context,
                authorization: authorization
            )
        }
        let entry = try ensureCatalogEntry(for: song, configuration: configuration)
        try validateCatalogBinding(authorization, entry: entry)
        let latest = try persistedSourceTransfer ?? latestTransfer(projectID: entry.record.id)
        if let latest {
            if VaultTransferOwnershipPolicy.isVerifiedTerminal(latest.state),
               try reuseCheck.matchesCurrentSource(latest),
               try await reuseCheck.hasUsableArchiveGeneration(latest) {
                return try await reuseVerifiedTerminal(
                    latest,
                    entry: entry,
                    context: context,
                    authorization: authorization
                )
            }
            if VaultTransferOwnershipPolicy.ownsProject(latest.state) {
                throw ProjectVaultRuntimeError.transferOwned
            }
        }
        let writeAdmission: LocalVaultTransferEngine.WriteAdmission
        if let authorization {
            // The entry validation above precedes the provider/terminal-reuse
            // awaits, so the copy mutations are additionally bound to the
            // confirmation inside the admission, which rechecks live identity
            // and restrictions after its awaits, immediately before each
            // enclosed mutation.
            writeAdmission = makeBoundWriteAdmission(
                authorization: authorization,
                song: song,
                trigger: trigger,
                settings: settings
            )
        } else {
            writeAdmission = makeWriteAdmission(settings: settings)
        }
        let removalAdmission: LocalVaultTransferEngine.RemovalAdmission
        if let authorization {
            removalAdmission = makeBoundRemovalAdmission(
                authorization: authorization,
                song: song,
                trigger: trigger
            )
        } else {
            removalAdmission = makeCopyOnlyRemovalAdmission()
        }
        let engine = try makeTransferEngine(
            configuration,
            provider: context.provider,
            writeAdmission: writeAdmission,
            removalAdmission: removalAdmission
        )
        let transfer: VaultTransferRecord
        if trigger == .workflowDone {
            transfer = try await runAutomaticArchive(
                entry: entry,
                engine: engine,
                context: context,
                authorization: authorization
            )
        } else {
            transfer = try await engine.archive(projectID: entry.record.id, sourceURL: song.folderPath)
        }
        if VaultTransferOwnershipPolicy.isVerifiedTerminal(transfer.state) {
            try settingsStore.updateSettings { $0.vault.lastSuccessfulVerificationAt = now() }
        }
        let updatedEntry = try catalogStore.loadEntries().first { $0.record.id == entry.record.id } ?? entry
        if trigger == .manual, !transfer.isWaitingForProviderUpload {
            // Compatibility (nil) and copy-only authorizations stay copy-only
            // inside `reuseVerifiedTerminal`; only a bound removal
            // authorization deletes. `.workflowDone` returns the Done steps'
            // result directly: those steps already attempted bound removal
            // when authorized, and the compatibility path is copy-only by
            // construction (see the Done contract in
            // `ProjectVaultArchiveAuthorization.swift`).
            return try await reuseVerifiedTerminal(
                transfer,
                entry: updatedEntry,
                context: context,
                authorization: authorization
            )
        }
        return try snapshot(entry: updatedEntry, transfer: transfer, configuration: configuration)
    }

    private func validateConfirmationAuthorization(
        _ authorization: ProjectVaultArchiveAuthorization,
        for song: Song,
        trigger: ProjectVaultArchiveTrigger,
        configuration: Configuration,
        executionStart: Date
    ) throws {
        guard authorization.trigger == trigger else {
            throw ProjectVaultAuthorizationError.triggerMismatch
        }
        guard authorization.songID == song.id else {
            throw ProjectVaultAuthorizationError.songMismatch
        }
        guard authorization.sourceCanonicalPath == ProjectVaultArchiveAuthorization.canonicalPath(for: song.folderPath) else {
            throw ProjectVaultAuthorizationError.sourcePathMismatch
        }
        guard authorization.activeRootID == configuration.active.id,
              authorization.activeRootCanonicalPath == ProjectVaultArchiveAuthorization.canonicalPath(for: configuration.active.url),
              authorization.archiveRootID == configuration.archive.id,
              authorization.archiveRootCanonicalPath == ProjectVaultArchiveAuthorization.canonicalPath(for: configuration.archive.url) else {
            throw ProjectVaultAuthorizationError.rootMismatch
        }
        let liveActiveRootIdentity = try? ProjectVaultArchiveAuthorization.fileSystemIdentity(at: configuration.active.url)
        let liveArchiveRootIdentity = try? ProjectVaultArchiveAuthorization.fileSystemIdentity(at: configuration.archive.url)
        guard liveActiveRootIdentity == authorization.activeRootFileSystemIdentity,
              liveArchiveRootIdentity == authorization.archiveRootFileSystemIdentity else {
            throw ProjectVaultAuthorizationError.rootMismatch
        }
        guard authorization.authorizedAt <= executionStart else {
            throw ProjectVaultAuthorizationError.authorizationRequired
        }
    }

    private func validateCatalogBinding(
        _ authorization: ProjectVaultArchiveAuthorization?,
        entry: ProjectCatalogEntry
    ) throws {
        guard let expected = authorization?.catalogProjectID else { return }
        guard entry.record.id == expected else {
            throw ProjectVaultAuthorizationError.catalogMismatch
        }
    }

    /// A Done archive copies when the vault is enabled, Emergency Stop is off,
    /// the legacy rollout is not disabled, both folders are chosen, and Keep
    /// Local is off for this song. A refusal names the gate that failed
    /// (`ProjectVaultRolloutPolicy.userInitiatedRefusal`).
    private func validateAutomaticArchivingEligibility(settings: AppSettings, song: Song) throws {
        if let refusal = ProjectVaultRolloutPolicy.userInitiatedRefusal(settings.vault, removing: false) {
            throw refusal
        }
        let project = KeepLocalPins.Project(songIDs: [song.id], folders: [song.folderPath])
        guard !settings.vault.keepLocalPins.contains(project) else {
            throw ProjectVaultRuntimeError.keepLocal
        }
    }

    /// Finishes a verified terminal transfer by removing the Active copy only
    /// when a bound authorization permits it; otherwise reports the transfer
    /// as it stands. The compatibility (nil authorization) path is always
    /// copy-only, and a copy-only authorization never escalates via live
    /// settings. Live restriction, root/source revalidation, and the final
    /// activity probe all happen inside the bound admission, which rechecks
    /// after its final await immediately before removal.
    private func reuseVerifiedTerminal(
        _ transfer: VaultTransferRecord,
        entry: ProjectCatalogEntry,
        context: ArchiveContext,
        authorization: ProjectVaultArchiveAuthorization?
    ) async throws -> ProjectVaultRuntimeSnapshot {
        let trigger = context.trigger
        let configuration = context.configuration
        guard let authorization,
              authorization.permitsRemoval,
              trigger != .backupCopy,
              authorization.trigger == trigger,
              VaultTransferOwnershipPolicy.isVerifiedTerminal(transfer.state),
              FileManager.default.fileExists(atPath: transfer.sourceURL.path) else {
            return try snapshot(entry: entry, transfer: transfer, configuration: configuration)
        }

        let removalAdmission = makeBoundRemovalAdmission(
            authorization: authorization,
            song: context.song,
            trigger: trigger
        )
        do {
            try await removalAdmission(transfer)
        } catch let error as ProjectVaultRuntimeError {
            if case .activityPostponed = error, trigger == .workflowDone {
                return try snapshot(entry: entry, transfer: transfer, configuration: configuration)
            }
            throw error
        }
        let engine = try makeTransferEngine(configuration, provider: context.provider, removalAdmission: removalAdmission)
        let completed = try await engine.removeActiveCopy(after: transfer)
        try settingsStore.updateSettings { $0.vault.lastSuccessfulVerificationAt = now() }
        return try snapshot(entry: entry, transfer: completed, configuration: configuration)
    }

    /// What the Done archive steps ended with: a record, or a postponement
    /// the caller turns into `activityPostponed` unless a verified copy landed.
    private enum AutomaticArchiveOutcome {
        case record(VaultTransferRecord)
        case postponed(VaultAutomationPostponement)
    }

    /// Runs a workflow-done archive: the capacity check before any journal row
    /// is claimed, the activity probes, the copy, and — only when a bound
    /// authorization permits it — the probes again and the removal. A busy or
    /// uncertain probe after the copy keeps both copies. The bound admission
    /// still restricts via live settings and revalidates after its final await.
    private func runAutomaticArchive(
        entry: ProjectCatalogEntry,
        engine: LocalVaultTransferEngine,
        context: ArchiveContext,
        authorization: ProjectVaultArchiveAuthorization?
    ) async throws -> VaultTransferRecord {
        let projectID = entry.record.id
        let previousVerifiedTransferID = try transferStore
            .verifiedArchiveGeneration(projectID: projectID)?.id
        let outcome = try await automaticArchiveOutcome(
            projectID: projectID,
            engine: engine,
            context: context,
            removesActiveCopy: authorization?.permitsRemoval == true
        )
        switch outcome {
        case .record(let record): return record
        case .postponed(let reason):
            guard let verified = try transferStore.verifiedArchiveGeneration(projectID: projectID),
                  verified.id != previousVerifiedTransferID else {
                throw ProjectVaultRuntimeError.activityPostponed(reason)
            }
            // The copy and provider verification completed, but a volatile
            // safety probe blocked Active-copy removal. Surface the verified
            // generation as success so the UI does not schedule another full
            // Dropbox copy; the Active project remains untouched.
            return verified
        }
    }

    /// The Done archive steps. Done already passed
    /// `validateAutomaticArchivingEligibility`, and `performArchive` refused a
    /// disabled Vault with these same settings. Every other gate — capacity,
    /// activity probes, backup / removal admission, Keep Local, Emergency
    /// Stop — stays enforced here, by the engine admissions, and by the bound
    /// removal admission.
    private func automaticArchiveOutcome(
        projectID: ProjectID,
        engine: LocalVaultTransferEngine,
        context: ArchiveContext,
        removesActiveCopy: Bool
    ) async throws -> AutomaticArchiveOutcome {
        let sourceURL = context.song.folderPath
        // Runs before `engine.archive` claims a row: a full or unreadable Vault
        // drive postpones with no journal row, and the typed reason tells the
        // archive browser not to schedule a Done retry.
        let capacity = try? capacityProbe.snapshot(
            sourceURL: sourceURL,
            archiveRootURL: context.configuration.archive.url
        )
        if let reason = VaultArchiveWriteAdmissionEvaluator().postponement(
            availableCapacityBytes: capacity?.archiveAvailableCapacityBytes,
            projectedCopyBytes: capacity?.projectedArchiveBytes,
            minimumFreeSpaceGiB: context.settings.vault.transferFreeSpaceReserveGiB
        ) {
            return .postponed(reason)
        }
        if let reason = await Self.doneActivityPostponement(activityProbe, in: sourceURL, now: now) {
            return .postponed(reason)
        }
        do {
            let archived = try await engine.archive(projectID: projectID, sourceURL: sourceURL)
            if archived.isWaitingForProviderUpload || !removesActiveCopy {
                return .record(archived)
            }
            // Repeat every volatile safety check after the copy. If anything
            // became busy or uncertain, retain both copies.
            if let reason = await Self.doneActivityPostponement(activityProbe, in: sourceURL, now: now) {
                return .postponed(reason)
            }
            return .record(try await engine.removeActiveCopy(after: archived))
        } catch VaultWriteAdmissionError.postponed(let reason) {
            // A write admission refused inside the engine (capacity or policy
            // re-read after its awaits): the same typed postponement.
            return .postponed(reason)
        } catch is CancellationError {
            // A stop is not a failure: let callers see it.
            throw CancellationError()
        } catch let interruption as VaultTransferInterruption {
            throw interruption
        } catch {
            throw ProjectVaultRuntimeError.archiveFailed(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
        }
    }

    /// A cancelled check throws instead of answering "not usable", which would
    /// start a fresh transfer for a project that already has a verified copy.
    static func hasUsableArchiveGeneration(
        _ transfer: VaultTransferRecord,
        provider: any ArchiveStorageProvider,
        manifestBuilder: VaultManifestBuilder
    ) async throws -> Bool {
        guard VaultTransferOwnershipPolicy.isVerifiedTerminal(transfer.state),
              let manifestID = transfer.manifestID,
              let manifest = transfer.manifest,
              manifest.id == manifestID,
              (try? manifest.validatePersistedContentEnvelope()) != nil else {
            return false
        }

        switch transfer.state {
        case .archiveVerified, .archivedLocal:
            do {
                try manifestBuilder.verifyArchive(manifest, at: transfer.destinationURL)
                return true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return false
            }
        case .archivedOnlineOnly:
            guard transfer.durability == .syncedToProvider
                    || transfer.durability == .independentlyBackedUp else {
                return false
            }
            do {
                switch try await provider.currentLocality(
                    at: transfer.destinationURL,
                    manifest: manifest
                ) {
                case .fullyLocalCurrent, .materializationRequired:
                    return true
                case .unknown:
                    return false
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return false
            }
        default:
            return false
        }
    }
}

// MARK: - Admissions

extension LiveProjectVaultRuntime {
    func makeWriteAdmission(settings _: AppSettings) -> LocalVaultTransferEngine.WriteAdmission {
        let capacityProbe = self.capacityProbe
        let settingsStore = self.settingsStore
        return { request, operation in
            let budget = try Self.resolveWriteAdmissionBudget(
                request: request,
                capacityProbe: capacityProbe,
                settingsStore: settingsStore
            )
            if let reason = VaultArchiveWriteAdmissionEvaluator().postponement(
                availableCapacityBytes: budget.availableCapacityBytes,
                projectedCopyBytes: budget.projectedCopyBytes,
                minimumFreeSpaceGiB: budget.settings.vault.transferFreeSpaceReserveGiB
            ) {
                throw VaultWriteAdmissionError.postponed(reason)
            }
            try await operation()
        }
    }

    /// Bound write admission for an authorized archive copy. The entry check in
    /// `performArchive` runs before the provider/terminal-reuse awaits, so this
    /// admission binds the same confirmation (trigger, `Song.id`, source path +
    /// filesystem object, root IDs + paths + filesystem objects, catalog
    /// `ProjectID` where known, `authorizedAt` ordering) and rechecks it after
    /// the projection/capacity/policy awaits, immediately before the enclosed
    /// mutation. A root/source replacement during an awaited provider check
    /// therefore cannot copy into a changed target or execute under a stale
    /// approval. Copy-only authorizations stay copy-only here: this admission
    /// admits writes only and never authorizes removal, however permissive
    /// live settings become. Recovery/restore flows keep the unbound admission
    /// above; their call signatures are unchanged.
    func makeBoundWriteAdmission(
        authorization: ProjectVaultArchiveAuthorization,
        song: Song,
        trigger: ProjectVaultArchiveTrigger,
        settings _: AppSettings
    ) -> LocalVaultTransferEngine.WriteAdmission {
        let capacityProbe = self.capacityProbe
        let settingsStore = self.settingsStore
        let catalogStore = self.catalogStore
        let now = self.now
        return { request, operation in
            try Self.validateBoundCopyIdentity(
                authorization: authorization,
                song: song,
                trigger: trigger,
                request: request,
                settingsStore: settingsStore,
                catalogStore: catalogStore,
                now: now()
            )
            let budget = try Self.resolveWriteAdmissionBudget(
                request: request,
                capacityProbe: capacityProbe,
                settingsStore: settingsStore
            )
            if let reason = VaultArchiveWriteAdmissionEvaluator().postponement(
                availableCapacityBytes: budget.availableCapacityBytes,
                projectedCopyBytes: budget.projectedCopyBytes,
                minimumFreeSpaceGiB: budget.settings.vault.transferFreeSpaceReserveGiB
            ) {
                throw VaultWriteAdmissionError.postponed(reason)
            }
            // Recheck after the final await boundary, immediately before the
            // enclosed mutation: live settings, roots, source identity, and
            // the full confirmation binding.
            try Self.validateBoundCopyIdentity(
                authorization: authorization,
                song: song,
                trigger: trigger,
                request: request,
                settingsStore: settingsStore,
                catalogStore: catalogStore,
                now: now()
            )
            try await operation()
        }
    }

    /// Shared projection/capacity/policy snapshot for write admissions.
    /// Projection runs first (it can be long), capacity is sampled after it so
    /// it is the last filesystem snapshot before policy, and the user floor is
    /// reloaded last so stale policy never authorizes the enclosed mutation.
    static func resolveWriteAdmissionBudget(
        request: VaultWriteAdmissionRequest,
        capacityProbe: any ProjectVaultCapacityProbing,
        settingsStore: any SettingsStore
    ) throws -> (
        projectedCopyBytes: Int64,
        availableCapacityBytes: Int64,
        settings: AppSettings
    ) {
        let projectedCopyBytes: Int64
        switch request.projection {
        case .persistedManifest(let manifest, let supplement):
            do {
                projectedCopyBytes = try capacityProbe.conservativeProjectedBytes(
                    manifest: manifest,
                    projectionSupplement: supplement,
                    targetRootURL: request.targetRootURL
                )
            } catch {
                throw VaultWriteAdmissionError.postponed(.archiveCapacityUnavailable)
            }
        case .liveSource(let sourceURL):
            do {
                let projection = try capacityProbe.conservativeProjectedBytes(
                    sourceURL: sourceURL,
                    targetRootURL: request.targetRootURL
                )
                projectedCopyBytes = max(projection, request.minimumProjectedBytes)
            } catch {
                throw VaultWriteAdmissionError.postponed(.archiveCapacityUnavailable)
            }
        case .minimum:
            do {
                projectedCopyBytes = try capacityProbe.conservativeProjectedBytes(
                    minimumBytes: request.minimumProjectedBytes,
                    targetRootURL: request.targetRootURL
                )
            } catch {
                throw VaultWriteAdmissionError.postponed(.archiveCapacityUnavailable)
            }
        }
        let availableCapacityBytes: Int64
        do {
            availableCapacityBytes = try capacityProbe.availableCapacityBytes(
                at: request.targetRootURL
            )
        } catch {
            throw VaultWriteAdmissionError.postponed(.archiveCapacityUnavailable)
        }
        let currentSettings: AppSettings
        do {
            currentSettings = try settingsStore.loadSettings()
        } catch {
            throw VaultWriteAdmissionError.postponed(.invalidPolicy)
        }
        return (projectedCopyBytes, availableCapacityBytes, currentSettings)
    }

    /// Shared confirmation binding for the archive copy path, used before and
    /// after the admission's awaits. Compares the confirmation-time
    /// authorization against live state: trigger, `Song.id` (never conflated
    /// with the catalog `ProjectID`), source canonical path and filesystem
    /// object, active/archive root IDs, canonical paths, and filesystem
    /// objects, and `authorizedAt` ordering. A known catalog `ProjectID` must
    /// still claim the source folder; its disappearance or reassignment fails
    /// closed. A nil catalog `ProjectID` (fresh unindexed project) skips only
    /// the catalog clause. Removal-specific restrictions (backup/rollout
    /// gates, Keep Local, Emergency Stop, activity probes) are intentionally
    /// absent: they gate removal, never the copy itself.
    static func validateBoundCopyIdentity(
        authorization: ProjectVaultArchiveAuthorization,
        song: Song,
        trigger: ProjectVaultArchiveTrigger,
        request: VaultWriteAdmissionRequest?,
        settingsStore: any SettingsStore,
        catalogStore: SQLiteProjectCatalogStore,
        now: Date
    ) throws {
        guard authorization.trigger == trigger else {
            throw ProjectVaultAuthorizationError.triggerMismatch
        }
        if trigger == .backupCopy, authorization.permitsRemoval {
            throw ProjectVaultAuthorizationError.backupCopyRemovalForbidden
        }
        guard authorization.authorizedAt <= now else {
            throw ProjectVaultAuthorizationError.authorizationRequired
        }
        guard authorization.songID == song.id else {
            throw ProjectVaultAuthorizationError.songMismatch
        }
        guard authorization.sourceCanonicalPath == ProjectVaultArchiveAuthorization.canonicalPath(for: song.folderPath) else {
            throw ProjectVaultAuthorizationError.sourcePathMismatch
        }
        let liveSettings = try settingsStore.loadSettings()
        let roots = try authorization.confirmedRoots(from: liveSettings)
        try authorization.requireSourceIdentity(at: song.folderPath)
        if let expectedProjectID = authorization.catalogProjectID {
            try validateBoundCatalogAssignment(
                expectedProjectID,
                sourceURL: song.folderPath,
                activeRootID: roots.activeID,
                activeRootPath: roots.activePath,
                catalogStore: catalogStore
            )
        }
        if let request {
            if let requestSourceURL = request.sourceURL {
                guard ProjectVaultArchiveAuthorization.canonicalPath(for: requestSourceURL) == authorization.sourceCanonicalPath else {
                    throw ProjectVaultAuthorizationError.sourcePathMismatch
                }
                try authorization.requireSourceIdentity(at: requestSourceURL)
            }
            guard ProjectVaultArchiveAuthorization.canonicalPath(for: request.targetRootURL) == authorization.archiveRootCanonicalPath else {
                throw ProjectVaultAuthorizationError.rootMismatch
            }
        }
    }

    /// Fail-closed catalog check for a previously bound catalog `ProjectID`.
    /// The folder's current claimant must be exactly the bound project; an
    /// empty claimant set (entry disappeared) or a reassignment (including an
    /// ambiguity from duplicate claims) denies rather than executing under a
    /// stale identity.
    static func validateBoundCatalogAssignment(
        _ expectedProjectID: ProjectID,
        sourceURL: URL,
        activeRootID: UUID,
        activeRootPath: String,
        catalogStore: SQLiteProjectCatalogStore
    ) throws {
        let canonicalSource = ProjectVaultArchiveAuthorization.canonicalPath(for: sourceURL)
        guard PathSafety.isPath(canonicalSource, atOrBelow: activeRootPath) else {
            throw ProjectVaultAuthorizationError.catalogMismatch
        }
        // The Active root itself has the empty relative path.
        let relativePath = PathSafety.relativePath(of: canonicalSource, below: activeRootPath) ?? ""
        let entries = try catalogStore.loadEntries()
        let claimants = entries.filter { entry in
            entry.record.locations.contains {
                $0.kind == .active && $0.rootID == activeRootID && $0.relativePath == relativePath
            }
        }
        guard claimants.count == 1, claimants[0].record.id == expectedProjectID else {
            throw ProjectVaultAuthorizationError.catalogMismatch
        }
    }

    /// Copy-only denial for the compatibility `archive(song:trigger:)` path.
    /// It never authorizes removal; destructive callers must use a bound
    /// authorization via `makeBoundRemovalAdmission`.
    func makeCopyOnlyRemovalAdmission() -> LocalVaultTransferEngine.RemovalAdmission {
        { _ in throw ProjectVaultAuthorizationError.authorizationRequired }
    }

    /// Bound removal admission for authorized execution. Validates the
    /// confirmation-time authorization against live state before the volatile
    /// probes, then revalidates everything after the final await, immediately
    /// before the engine's synchronous remove (the engine invokes this
    /// callback twice, but only this post-await recheck is adjacent to the
    /// destructive operation). Live settings may only restrict: any stable
    /// gate that now forbids removal, any Keep Local/emergency change during
    /// the probe, any root ID, path, or filesystem-object change (even with
    /// an unchanged UUID or an unchanged path), any source path or
    /// filesystem-object (device/inode) change, any song/trigger/ceiling
    /// mismatch, or any catalog reassignment of the bound project denies
    /// removal.
    func makeBoundRemovalAdmission(
        authorization: ProjectVaultArchiveAuthorization,
        song: Song,
        trigger: ProjectVaultArchiveTrigger
    ) -> LocalVaultTransferEngine.RemovalAdmission {
        let settingsStore = self.settingsStore
        let catalogStore = self.catalogStore
        let activityProbe = self.activityProbe
        let now = self.now
        let executionSongID = song.id
        return { record in
            func validateBindingAndStableGates() throws {
                let liveSettings = try settingsStore.loadSettings()
                guard authorization.trigger == trigger else {
                    throw ProjectVaultAuthorizationError.triggerMismatch
                }
                if trigger == .backupCopy || authorization.trigger == .backupCopy {
                    throw ProjectVaultAuthorizationError.backupCopyRemovalForbidden
                }
                guard authorization.permitsRemoval else {
                    throw ProjectVaultAuthorizationError.removalNotAuthorized
                }
                guard authorization.authorizedAt <= now() else {
                    throw ProjectVaultAuthorizationError.authorizationRequired
                }
                guard authorization.songID == executionSongID else {
                    throw ProjectVaultAuthorizationError.songMismatch
                }
                let canonicalRecordSource = ProjectVaultArchiveAuthorization.canonicalPath(for: record.sourceURL)
                guard authorization.sourceCanonicalPath == canonicalRecordSource else {
                    throw ProjectVaultAuthorizationError.sourcePathMismatch
                }
                let roots = try authorization.confirmedRoots(from: liveSettings)
                if let expectedProjectID = authorization.catalogProjectID {
                    guard record.projectID == expectedProjectID else {
                        throw ProjectVaultAuthorizationError.catalogMismatch
                    }
                    try Self.validateBoundCatalogAssignment(
                        expectedProjectID,
                        sourceURL: record.sourceURL,
                        activeRootID: roots.activeID,
                        activeRootPath: roots.activePath,
                        catalogStore: catalogStore
                    )
                }
                try authorization.requireSourceIdentity(at: record.sourceURL)
                guard !liveSettings.vault.automationEmergencyStop else {
                    throw ProjectVaultRuntimeError.emergencyStop
                }
                // Durable review obligation, re-read live on every check so
                // a captured token from before the repair cannot bypass it.
                // Clearing Emergency Stop never clears this; only Review
                // Keep Local in Settings does. Copy-only authorizations are
                // unaffected (they never reach this admission).
                guard !liveSettings.vault.keepLocalReviewRequired else {
                    throw ProjectVaultRuntimeError.keepLocalReviewRequired
                }
                guard liveSettings.vault.isEnabled else { throw ProjectVaultRuntimeError.disabled }
                if trigger == .manual {
                    guard liveSettings.vault.independentBackupConfirmed else {
                        throw ProjectVaultRuntimeError.independentBackupRequired
                    }
                } else {
                    // Done removal follows the user-initiated gate (explicit
                    // free-space intent plus the backup acknowledgement).
                    // Live settings may only restrict.
                    if let refusal = ProjectVaultRolloutPolicy.userInitiatedRefusal(liveSettings.vault, removing: true) {
                        throw refusal
                    }
                }
                let project = KeepLocalPins.Project(
                    projectIDs: [record.projectID],
                    songIDs: [executionSongID, authorization.songID],
                    folders: [record.sourceURL]
                )
                guard !liveSettings.vault.keepLocalPins.contains(project) else {
                    throw ProjectVaultRuntimeError.keepLocal
                }
            }
            try validateBindingAndStableGates()
            try await Self.requireProjectIdle(activityProbe, in: record.sourceURL)
            // Explicit archiving may follow a save immediately. The engine still
            // re-verifies Source and Archive bytes after the final open-file probe.
            if trigger != .manual {
                switch await activityProbe.writeActivityStatus(
                    in: record.sourceURL,
                    since: now().addingTimeInterval(-10 * 60)
                ) {
                case .clear: break
                case .busy: throw ProjectVaultRuntimeError.activityPostponed(.recentWriteActivity)
                case .uncertain(let reason): throw ProjectVaultRuntimeError.activityPostponed(.uncertainActivity(reason))
                }
            }
            // Recheck after the final await boundary: settings, Keep Local,
            // emergency, current roots (even with unchanged UUIDs), same-path
            // replacement, and the full authorization binding.
            try validateBindingAndStableGates()
        }
    }

    /// The Done archive's probes, in order: a DAW, open files, then writes in
    /// the last ten minutes. Returns the first postponement, or nil when all
    /// are clear. It reports instead of throwing, so the caller can tell a
    /// probe postponement from a refusal inside the engine's removal.
    static func doneActivityPostponement(
        _ activityProbe: any VaultAutomationActivityProbing,
        in sourceURL: URL,
        now: () -> Date
    ) async -> VaultAutomationPostponement? {
        switch await activityProbe.cubaseStatus() {
        case .clear: break
        case .busy: return .cubaseRunning
        case .uncertain(let reason): return .uncertainActivity(reason)
        }
        switch await activityProbe.openFileStatus(in: sourceURL) {
        case .clear: break
        case .busy: return .openFiles
        case .uncertain(let reason): return .uncertainActivity(reason)
        }
        switch await activityProbe.writeActivityStatus(in: sourceURL, since: now().addingTimeInterval(-10 * 60)) {
        case .clear: return nil
        case .busy: return .recentWriteActivity
        case .uncertain(let reason): return .uncertainActivity(reason)
        }
    }

    /// Refuses while a DAW or another program holds the project. An uncertain
    /// probe is reported as uncertainty, never as a confirmed DAW or open-file hit,
    /// so the user is not told to close a DAW that may not be running.
    static func requireProjectIdle(
        _ activityProbe: any VaultAutomationActivityProbing,
        in sourceURL: URL
    ) async throws {
        switch await activityProbe.cubaseStatus() {
        case .clear: break
        case .busy: throw ProjectVaultRuntimeError.activityPostponed(.cubaseRunning)
        case .uncertain(let reason): throw ProjectVaultRuntimeError.activityPostponed(.uncertainActivity(reason))
        }
        switch await activityProbe.openFileStatus(in: sourceURL) {
        case .clear: break
        case .busy: throw ProjectVaultRuntimeError.activityPostponed(.openFiles)
        case .uncertain(let reason): throw ProjectVaultRuntimeError.activityPostponed(.uncertainActivity(reason))
        }
    }
}
