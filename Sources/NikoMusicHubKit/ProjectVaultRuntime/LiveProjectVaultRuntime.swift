import Foundation
import NikoMusicCore

/// Project Vault runtime actor. Snapshots, archive, restore, recovery, catalog
/// identity, and write/removal admission live in `LiveProjectVaultRuntime+*.swift`
/// extensions; this file keeps configuration, stored state, and the mutation lease.
public actor LiveProjectVaultRuntime: ProjectVaultOperating {
    // MARK: - Types

    struct Configuration {
        let active: (id: UUID, url: URL)
        let archive: (id: UUID, url: URL)
    }

    // MARK: - Dependencies

    let settingsStore: any SettingsStore
    let transferStore: SQLiteVaultTransferStore
    let catalogStore: SQLiteProjectCatalogStore
    let projectOpener: any VaultProjectOpening
    let activityProbe: any VaultAutomationActivityProbing
    let capacityProbe: any ProjectVaultCapacityProbing
    private let archiveProviderFactory: @Sendable (URL) -> any ArchiveStorageProvider
    let sourceManifestBuilder: @Sendable (URL) throws -> VaultManifest
    let sourceInventory: ProjectSourceInventory
    let now: @Sendable () -> Date
    let recoveryPolicy: VaultTransferRecoveryPolicy

    // MARK: - Stored state

    private var mutationLeaseToken: UUID?
    private var mutationFileLease: ProjectVaultMutationFileLease?
    var recoveryTask: (id: UUID, task: Task<Void, Never>)?
    var pendingIdentityReview: ProjectIdentityReview?
    /// `snapshots()` runs every 750 ms while an archive operation runs. Its
    /// journal rows, each with a whole manifest, change only between phases.
    private var decodedTransfers = DecodedVaultJournalRows<VaultTransferRecord>()
    private var decodedRestores = DecodedVaultJournalRows<VaultRestoreRecord>()

    // MARK: - Init

    public init(
        settingsStore: any SettingsStore,
        transferStore: SQLiteVaultTransferStore,
        catalogStore: SQLiteProjectCatalogStore,
        projectOpener: any VaultProjectOpening,
        activityProbe: any VaultAutomationActivityProbing = SystemVaultAutomationActivityProbe(),
        capacityProbe: any ProjectVaultCapacityProbing = FoundationProjectVaultCapacityProbe(),
        archiveProviderFactory: @escaping @Sendable (URL) -> any ArchiveStorageProvider = { root in
            FileManager.default.isUbiquitousItem(at: root)
                ? FileProviderArchiveStorage(root: root)
                : LocalFolderArchiveStorage(root: root)
        },
        sourceManifestBuilder: @escaping @Sendable (URL) throws -> VaultManifest = {
            try VaultManifestBuilder().build(at: $0)
        },
        sourceInventory: ProjectSourceInventory = ProjectSourceInventory(),
        now: @escaping @Sendable () -> Date = Date.init,
        recoveryPolicy: VaultTransferRecoveryPolicy = .production
    ) {
        self.settingsStore = settingsStore
        self.transferStore = transferStore
        self.catalogStore = catalogStore
        self.projectOpener = projectOpener
        self.activityProbe = activityProbe
        self.capacityProbe = capacityProbe
        self.archiveProviderFactory = archiveProviderFactory
        self.sourceManifestBuilder = sourceManifestBuilder
        self.sourceInventory = sourceInventory
        self.now = now
        self.recoveryPolicy = recoveryPolicy
    }

    // MARK: - Engines

    /// Every transfer engine the runtime uses: the configured roots, the transfer
    /// journal, this runtime's clock and recovery policy. Only the provider and
    /// the admissions differ per operation; an admission left out refuses.
    func makeTransferEngine(
        _ configuration: Configuration,
        provider: any ArchiveStorageProvider,
        writeAdmission: @escaping LocalVaultTransferEngine.WriteAdmission = LocalVaultTransferEngine.refusesWrites,
        removalAdmission: @escaping LocalVaultTransferEngine.RemovalAdmission = LocalVaultTransferEngine.refusesRemovals
    ) throws -> LocalVaultTransferEngine {
        try LocalVaultTransferEngine(
            activeRoot: configuration.active.url,
            archiveRoot: configuration.archive.url,
            store: transferStore,
            provider: provider,
            now: now,
            recoveryPolicy: recoveryPolicy,
            writeAdmission: writeAdmission,
            removalAdmission: removalAdmission
        )
    }

    /// Every restore engine the runtime uses: the configured roots, the journal,
    /// the catalog, the project opener and this runtime's clock.
    func makeRestoreEngine(
        _ configuration: Configuration,
        provider: any ArchiveStorageProvider,
        writeAdmission: @escaping LocalVaultTransferEngine.WriteAdmission
    ) -> LocalVaultRestoreEngine {
        LocalVaultRestoreEngine(
            activeRoot: configuration.active.url,
            archiveRoot: configuration.archive.url,
            activeRootID: configuration.active.id,
            store: transferStore,
            projectionStore: transferStore,
            provider: provider,
            catalog: catalogStore,
            projectOpener: projectOpener,
            now: now,
            writeAdmission: writeAdmission
        )
    }

    // MARK: - Helpers

    func configuration() throws -> Configuration {
        let settings = try settingsStore.loadSettings()
        guard settings.vault.isEnabled,
              let activeID = settings.vault.activeRootID,
              let archiveID = settings.vault.archiveRootID,
              let active = settings.musicRoots.first(where: { $0.id == activeID && $0.role == .active && $0.isEnabled }),
              let archive = settings.musicRoots.first(where: { $0.id == archiveID && $0.role == .archive && $0.isEnabled }) else {
            throw ProjectVaultRuntimeError.unavailable
        }
        let resolver = FoundationSecurityScopedBookmarks()
        func resolve(_ root: StoredMusicRoot) throws -> URL {
            do { return try root.resolvedURL(using: resolver) }
            catch { throw ProjectVaultRuntimeError.rootUnavailable(root.role) }
        }
        return Configuration(
            active: (activeID, try resolve(active)),
            archive: (archiveID, try resolve(archive))
        )
    }

    func acquireMutationLease() throws -> UUID {
        guard mutationLeaseToken == nil else {
            throw ProjectVaultRuntimeError.mutationInProgress
        }
        let fileLease = try ProjectVaultMutationFileLease(
            url: transferStore.mutationLeaseURL
        )
        let token = UUID()
        mutationLeaseToken = token
        mutationFileLease = fileLease
        return token
    }

    func releaseMutationLease(_ token: UUID) {
        guard mutationLeaseToken == token else { return }
        mutationFileLease?.release()
        mutationFileLease = nil
        mutationLeaseToken = nil
    }

    func latestTransfer(projectID: ProjectID) throws -> VaultTransferRecord? {
        try transferStore.allTransferRecords().first {
            $0.projectID == projectID && $0.state != .superseded
        }
    }

    /// The transfer the song detail shows and Recover acts on: a removal that
    /// waits for review holds the project's other transfers, so it comes before
    /// them even when one of them was saved later; otherwise the newest.
    /// `transfers` are one project's non-superseded records, newest first.
    static func currentTransfer(among transfers: [VaultTransferRecord]) -> VaultTransferRecord? {
        transfers.first(where: LocalVaultTransferEngine.awaitsRemovalReview) ?? transfers.first
    }

    func latestTransfer(sourceURL: URL) throws -> VaultTransferRecord? {
        let canonicalSource = sourceURL.standardizedFileURL.resolvingSymlinksInPath().path
        return try transferStore.allTransferRecords().first {
            $0.state != .superseded
                && $0.sourceURL.standardizedFileURL.resolvingSymlinksInPath().path == canonicalSource
        }
    }

    func archiveProvider(root: URL) -> any ArchiveStorageProvider {
        archiveProviderFactory(root)
    }
}

// MARK: - Catalog

extension LiveProjectVaultRuntime {
    public func consumePendingIdentityReview() async -> ProjectIdentityReview? {
        let review = pendingIdentityReview
        pendingIdentityReview = nil
        return review
    }

    func ensureCatalogEntry(for song: Song, configuration: Configuration) throws -> ProjectCatalogEntry {
        let existing = try catalogStore.loadEntries()
        let canonicalSource = song.folderPath.standardizedFileURL.resolvingSymlinksInPath()
        if let transfer = try transferStore.allTransferRecords().first(where: {
            $0.state != .superseded
                && $0.sourceURL.standardizedFileURL.resolvingSymlinksInPath().path == canonicalSource.path
        }),
           let index = existing.firstIndex(where: { $0.record.id == transfer.projectID }) {
            var entries = existing
            entries[index].record.canonicalTitle = song.effectiveDisplayTitle
            entries[index].record.workflowState = song.workflowStatus
            entries[index].record.lastActivityAt = song.effectiveLatestCPR?.modifiedAt
            try catalogStore.apply(ProjectCatalogReconciliation(
                entries: entries,
                reviews: try catalogStore.loadReviews(),
                metadataMigrations: [:]
            ))
            return entries[index]
        }
        let canonicalActive = configuration.active.url.standardizedFileURL.resolvingSymlinksInPath()
        guard PathSafety().isResolvedContainedWithoutNestedSymlinks(canonicalSource, in: canonicalActive),
              canonicalSource.path != canonicalActive.path else {
            throw LocalVaultTransferError.sourceOutsideActiveRoot
        }
        // Identity evidence is read from the files as they are now, never from the observed
        // `Song`: a cached song carries whole-second timestamps and may list files that are
        // gone, and either would fork the project's identity. An incomplete view records nothing.
        let evidence: ProjectIdentityEvidence
        switch try sourceInventory.collect(in: canonicalSource, for: song) {
        case .unavailable:
            throw ProjectVaultRuntimeError.sourceUnavailable(title: song.effectiveDisplayTitle)
        case .incomplete(let failure):
            throw ProjectVaultRuntimeError.sourceInventoryIncomplete(
                title: song.effectiveDisplayTitle,
                reason: failure.description
            )
        case .complete(let freshEvidence, _):
            evidence = freshEvidence
        }
        let location = ProjectLocation(
            rootID: configuration.active.id,
            relativePath: String(canonicalSource.path.dropFirst(canonicalActive.path.count + 1)),
            kind: .active
        )
        // Identical files can be separate songs. Do not adopt another folder's
        // identity while that Active folder still exists beside this one. An entry
        // that already claims this exact folder is never set aside, though: it must
        // reach the reconciler, which either reuses it or refuses as ambiguous.
        let separateActiveEntries = existing.filter { entry in
            let claimsObservedFolder = entry.record.locations.contains {
                $0.rootID == location.rootID && $0.relativePath == location.relativePath
            }
            guard !claimsObservedFolder else { return false }
            return entry.record.locations.contains { location in
                guard location.kind == .active, location.rootID == configuration.active.id else { return false }
                let other = configuration.active.url.appendingPathComponent(location.relativePath)
                    .standardizedFileURL.resolvingSymlinksInPath()
                return other.path != canonicalSource.path && FileManager.default.fileExists(atPath: other.path)
            }
        }
        let separateIDs = Set(separateActiveEntries.map { $0.record.id })
        let reviews = try catalogStore.loadReviews()
        let reconciliation: ProjectCatalogReconciliation
        do {
            // On the whole catalog: the filter below sets entries aside by ID, so it would
            // hide two entries that share one from the reconciler's own check.
            try ProjectCatalogReconciler.requireUniqueProjectIDs(existing)
            reconciliation = try ProjectCatalogReconciler().reconcile(
                existing: existing.filter { !separateIDs.contains($0.record.id) },
                existingReviews: reviews,
                observation: ProjectCatalogObservation(canonicalTitle: song.effectiveDisplayTitle, location: location, evidence: evidence)
            )
        } catch let ambiguity as ProjectCatalogReconciler.Ambiguity {
            pendingIdentityReview = identityReview(for: ambiguity, reviews: reviews)
            throw ProjectVaultRuntimeError.identityAmbiguous(
                title: song.effectiveDisplayTitle,
                reason: ambiguity.description
            )
        }
        var updated = reconciliation
        updated.entries.append(contentsOf: separateActiveEntries)
        // Reconciliation refreshes lastSeenAt on an existing location. Resolve
        // the observation's returned identity instead of comparing the entire
        // location value (including its now-stale timestamp).
        let observationKey = "root://\(location.rootID.uuidString.lowercased())/\(location.relativePath)"
        guard let projectID = updated.metadataMigrations[observationKey],
              let index = updated.entries.firstIndex(where: { $0.record.id == projectID }) else {
            throw ProjectVaultRuntimeError.unavailable
        }
        updated.entries[index].record.workflowState = song.workflowStatus
        updated.entries[index].record.lastActivityAt = song.effectiveLatestCPR?.modifiedAt
        try catalogStore.apply(updated)
        return updated.entries[index]
    }

    private func identityReview(
        for ambiguity: ProjectCatalogReconciler.Ambiguity,
        reviews: [ProjectIdentityReview]
    ) -> ProjectIdentityReview? {
        switch ambiguity {
        case .duplicateLocation(let ids), .multipleStrongMatches(let ids):
            let pair = Self.undecidedPair(in: ids, reviews: reviews)
            return ProjectIdentityReview(
                existingProjectID: pair.existing,
                candidateProjectID: pair.candidate,
                reason: ambiguity.description
            )
        case .locationEvidenceMismatch(let id):
            return ProjectIdentityReview(
                existingProjectID: id,
                candidateProjectID: ProjectID(),
                reason: ambiguity.description
            )
        case .duplicateProjectID:
            // A malformed catalog: there are no two projects for a person to choose between.
            return nil
        }
    }

    /// A review names two projects, so a conflict of three or more is reviewed
    /// pair by pair: the first two of `ids` without a resolved review between
    /// them. Falls back to the first two when every pair was already decided.
    static func undecidedPair(
        in ids: [ProjectID],
        reviews: [ProjectIdentityReview]
    ) -> (existing: ProjectID, candidate: ProjectID) {
        let decided = Set(reviews.filter { $0.resolution != .pending }.map {
            Set([$0.existingProjectID, $0.candidateProjectID])
        })
        for (offset, existing) in ids.enumerated() {
            for candidate in ids[(offset + 1)...] where !decided.contains([existing, candidate]) {
                return (existing, candidate)
            }
        }
        return (ids[0], ids.count > 1 ? ids[1] : ProjectID())
    }
}

// MARK: - Snapshots

extension LiveProjectVaultRuntime {
    public func snapshots() throws -> [ProjectVaultRuntimeSnapshot] {
        let configuration = try configuration()
        let keepLocalPins = try settingsStore.loadSettings().vault.keepLocalPins
        var entries = try catalogStore.loadEntries()
        _ = reconcileActiveLocationAvailability(in: &entries, configuration: configuration)
        let transfers: [VaultTransferRecord]
        let restores: [VaultRestoreRecord]
        do {
            transfers = try transferStore.allTransferRecords(reusing: &decodedTransfers)
            restores = try transferStore.recoverableRestoreRecords(reusing: &decodedRestores)
        } catch SQLiteArchiveDatabase.StoreError.decode {
            // Still fail closed: a snapshot without that row would let a Done
            // song whose transfer is unreadable look unarchived.
            throw ProjectVaultRuntimeError.journalRecordsUnreadable
        }
        let generationResolver = ProjectVaultGenerationReviewResolver(
            archiveRootURL: configuration.archive.url
        )
        let transfersByProject = Dictionary(
            grouping: transfers.filter { $0.state != .superseded }, by: \.projectID
        )
        return entries.map { entry in
            let transfer = Self.currentTransfer(among: transfersByProject[entry.record.id] ?? [])
            let persistedRestore = restores
                .filter { $0.projectID == entry.record.id }
                .max { $0.updatedAt < $1.updatedAt }
            let restore = persistedRestore.flatMap { candidate in
                if candidate.failureReason == .activeDestinationIntegrityMismatch {
                    return candidate
                }
                return generationResolver?.resolveGeneration(candidate.archiveGenerationURL) == nil
                    ? nil
                    : candidate
            }
            return snapshot(
                entry: entry,
                transfer: transfer,
                restore: restore,
                configuration: configuration,
                keepLocalPins: keepLocalPins
            )
        }
    }

    /// Reads Keep Local with `try`: unreadable settings must not show a pinned
    /// song as removable.
    func snapshot(
        entry: ProjectCatalogEntry,
        transfer: VaultTransferRecord?,
        restore: VaultRestoreRecord? = nil,
        configuration: Configuration
    ) throws -> ProjectVaultRuntimeSnapshot {
        snapshot(
            entry: entry,
            transfer: transfer,
            restore: restore,
            configuration: configuration,
            keepLocalPins: try settingsStore.loadSettings().vault.keepLocalPins
        )
    }

    private func snapshot(
        entry: ProjectCatalogEntry,
        transfer: VaultTransferRecord?,
        restore: VaultRestoreRecord?,
        configuration: Configuration,
        keepLocalPins: KeepLocalPins
    ) -> ProjectVaultRuntimeSnapshot {
        var record = entry.record
        record.pinned = isKeepLocal(
            record: record,
            transfer: transfer,
            configuration: configuration,
            keepLocalPins: keepLocalPins
        )
        if let transfer {
            record.latestManifestID = transfer.manifestID
            record.lastVerifiedAt = transfer.updatedAt
            let activeExists = FileManager.default.fileExists(atPath: transfer.sourceURL.path)
            record.locations.removeAll { $0.kind == .active || $0.kind == .archive }
            if activeExists {
                record.locations.append(ProjectLocation(rootID: configuration.active.id, relativePath: transfer.sourceURL.lastPathComponent, kind: .active))
            }
            let generationResolver = ProjectVaultGenerationReviewResolver(
                archiveRootURL: configuration.archive.url
            )
            if [.archiveVerified, .archivedLocal, .archivedOnlineOnly].contains(transfer.state),
               generationResolver?.resolveGeneration(transfer.destinationURL) != nil {
                record.locations.append(ProjectLocation(rootID: configuration.archive.id, relativePath: transfer.destinationURL.path, kind: .archive, availability: transfer.state == .archivedOnlineOnly ? .onlineOnly : .local))
            }
        }
        return ProjectVaultRuntimeSnapshot(record: record, transfer: transfer, restore: restore)
    }

    /// The project as the runtime knows it: its catalog ID, the transfer's
    /// source folder and its Active locations. `pinned` must agree with what the
    /// runtime would refuse to remove.
    private func isKeepLocal(
        record: ProjectRecord,
        transfer: VaultTransferRecord?,
        configuration: Configuration,
        keepLocalPins: KeepLocalPins
    ) -> Bool {
        var folders: [URL] = []
        if let transfer { folders.append(transfer.sourceURL) }
        for location in record.locations
        where location.kind == .active && location.rootID == configuration.active.id {
            folders.append(configuration.active.url.appendingPathComponent(location.relativePath, isDirectory: true))
        }
        return keepLocalPins.contains(KeepLocalPins.Project(projectIDs: [record.id], folders: folders))
    }

    /// Repairs availability flags written by older incremental reconciliation.
    /// This is metadata-only: it checks configured Active paths and never creates,
    /// moves, removes, or rewrites anything in a music root.
    private func reconcileActiveLocationAvailability(
        in entries: inout [ProjectCatalogEntry],
        configuration: Configuration
    ) -> Bool {
        var changed = false
        for entryIndex in entries.indices {
            for locationIndex in entries[entryIndex].record.locations.indices {
                let location = entries[entryIndex].record.locations[locationIndex]
                guard location.rootID == configuration.active.id,
                      location.kind == .active,
                      let url = safeActiveLocationURL(
                        relativePath: location.relativePath,
                        activeRoot: configuration.active.url
                      ) else { continue }
                var isDirectory: ObjCBool = false
                let availability: Availability = FileManager.default.fileExists(
                    atPath: url.path,
                    isDirectory: &isDirectory
                ) && isDirectory.boolValue ? .local : .missing
                if location.availability != availability {
                    entries[entryIndex].record.locations[locationIndex].availability = availability
                    changed = true
                }
            }
        }
        return changed
    }

    private func safeActiveLocationURL(relativePath: String, activeRoot: URL) -> URL? {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            return nil
        }
        let root = activeRoot.standardizedFileURL.resolvingSymlinksInPath()
        let candidate = root.appendingPathComponent(relativePath, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = root.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count > rootComponents.count,
              Array(candidateComponents.prefix(rootComponents.count)) == rootComponents else {
            return nil
        }
        return candidate
    }
}

// MARK: - Restore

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
        guard let archive = try transferStore.verifiedArchiveGeneration(projectID: snapshot.record.id) else {
            throw ProjectVaultRuntimeError.noVerifiedArchive
        }
        let engine = makeRestoreEngine(
            configuration,
            provider: archiveProvider(root: configuration.archive.url),
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        let relativePath = destinationRelativePath ?? snapshot.transfer?.sourceURL.lastPathComponent
            ?? snapshot.record.canonicalTitle
        // Before the pin, so a restore the journal refuses leaves no pin behind.
        // The engine's own refusals win, as before the journal was asked up
        // front: a folder that exists says "choose a different folder name", also
        // when another project's restore owns it. So the owner is asked only for
        // a restore the engine would claim. One the engine refuses (an unsafe or
        // occupied destination, …) never reaches the claim; it still waits for a
        // readable journal, and then the engine refuses it below as it always did.
        let engineWouldClaim = (try? await engine.validateNewRestore(
            projectID: snapshot.record.id, destinationRelativePath: relativePath,
            selectedProjectRelativePath: selectedProjectRelativePath
        )) != nil
        if engineWouldClaim,
           let destination = safeRestoreDestinationURL(relativePath: relativePath, activeRoot: configuration.active.url) {
            try requireRestoreJournalAdmits(
                projectID: snapshot.record.id,
                archiveGenerationURL: archive.destinationURL,
                destinationURL: destination
            )
        } else {
            try requireReadableRestoreJournal()
        }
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
            throw Self.reportingJournalHold(error)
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
        // The journal is read first, so a retry it refuses writes no pin.
        try requireReadableRestoreJournal()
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
            throw Self.reportingJournalHold(error)
        }
    }

    /// Restore work waits while the restore journal has an unreadable row: that
    /// row's project, Vault copy and destination are unknown, so any restore
    /// could promote into a folder it owns. Called under the mutation lease,
    /// before a pin is written, and again by the engines, synchronously, right
    /// before a folder is set aside, a transfer advances or a staging copy is
    /// promoted: a row can become unreadable during the awaits in between.
    nonisolated func requireReadableRestoreJournal() throws {
        do {
            _ = try transferStore.recoverableRestoreRecords()
        } catch SQLiteArchiveDatabase.StoreError.decode {
            throw ProjectVaultRuntimeError.journalRecordsUnreadable
        }
    }

    /// The restore engine asks the journal again right before it promotes; its
    /// refusal is reported like the runtime's own.
    private static func reportingJournalHold(_ error: any Error) -> any Error {
        error as? LocalVaultRestoreError == .journalRecordsUnreadable
            ? ProjectVaultRuntimeError.journalRecordsUnreadable
            : error
    }

    /// `requireReadableRestoreJournal()` for a restore that still has to claim:
    /// also refuses, as the claim would, while an open restore owns the project,
    /// the Vault copy or the destination.
    func requireRestoreJournalAdmits(projectID: ProjectID, archiveGenerationURL: URL, destinationURL: URL) throws {
        do {
            guard try transferStore.restoreClaimOwner(
                projectID: projectID,
                archiveGenerationURL: archiveGenerationURL,
                destinationURL: destinationURL
            ) == nil else {
                throw LocalVaultRestoreError.restoreAlreadyInProgress
            }
        } catch SQLiteArchiveDatabase.StoreError.decode {
            throw ProjectVaultRuntimeError.journalRecordsUnreadable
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

// MARK: - Recovery

extension LiveProjectVaultRuntime {
    public func recoverInterruptedArchive(snapshot: ProjectVaultRuntimeSnapshot) async throws -> VaultRestoreRecord {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard !settings.vault.automationEmergencyStop else { throw ProjectVaultRuntimeError.emergencyStop }
        let projectTransfers = try transferStore.allTransferRecords().filter {
            $0.projectID == snapshot.record.id && $0.state != .superseded
        }
        guard let requested = snapshot.transfer,
              let transfer = Self.currentTransfer(among: projectTransfers),
              transfer.id == requested.id, transfer.state == .recoveryRequired else {
            throw ProjectVaultRuntimeError.unavailable
        }
        // Recovery sets the Active folder aside and advances the transfer before
        // the restore claims, and the claim is refused while a restore row is
        // unreadable. So that hold is asked first: it stops here with the folder
        // in place, the transfer as saved and no pin written. It is the only
        // refusal added in front. A readable journal changes nothing: the
        // transfer is verified first, and a restore the claim or the engine then
        // refuses (an open restore, an unsafe folder name) leaves the verified
        // copy free for Restore & Open into another folder.
        try requireReadableRestoreJournal()
        // Fail closed Keep Local pin before any materialization or before
        // recovery sets the partial Active folder aside. Reuses the shared
        // restore helper so ordinary, retry, and recovery paths pin
        // the same validated destination; a settings-write failure aborts
        // before any bytes move and never reports an unpinned restore.
        try prePersistRestoreProtection(projectID: transfer.projectID, relativePath: transfer.sourceURL.lastPathComponent, activeRoot: configuration.active.url)
        let activity = activityProbe
        let store = settingsStore
        let provider = archiveProvider(root: configuration.archive.url)
        let recovery = try makeTransferEngine(
            configuration,
            provider: provider,
            writeAdmission: makeWriteAdmission(settings: settings),
            removalAdmission: { record in
                let current = try store.loadSettings()
                guard current.vault.isEnabled else { throw ProjectVaultRuntimeError.disabled }
                guard !current.vault.automationEmergencyStop else { throw ProjectVaultRuntimeError.emergencyStop }
                guard current.vault.activeRootID == configuration.active.id,
                      current.vault.archiveRootID == configuration.archive.id else { throw ProjectVaultRuntimeError.unavailable }
                // Recovery only sets the partial Active folder aside before
                // restoring, so Keep Local and backup confirmation do not apply;
                // an open DAW or open files still do.
                try await Self.requireProjectIdle(activity, in: record.sourceURL)
            }
        )
        // The engine asks again, with no suspension after it, right before it
        // sets the Active folder aside and before it saves the transfer verified.
        let verified = try await recovery.recoverInterruptedRemoval(id: transfer.id) {
            try self.requireReadableRestoreJournal()
        }
        let restore = makeRestoreEngine(
            configuration,
            provider: provider,
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        do {
            let record = try await restore.restoreAndOpen(
                projectID: verified.projectID, destinationRelativePath: verified.sourceURL.lastPathComponent
            )
            persistRestoredKeepLocal(projectID: record.projectID, destinationURL: record.destinationURL)
            return record
        } catch {
            persistKeepLocalForVerifiedDestination(projectID: verified.projectID)
            throw Self.reportingJournalHold(error)
        }
    }

    public func retry(snapshot: ProjectVaultRuntimeSnapshot) async throws -> ProjectVaultRuntimeSnapshot {
        let lease = try acquireMutationLease()
        defer { releaseMutationLease(lease) }
        let configuration = try configuration()
        let settings = try settingsStore.loadSettings()
        guard !settings.vault.automationEmergencyStop else {
            throw ProjectVaultRuntimeError.emergencyStop
        }
        guard let failed = snapshot.transfer, failed.state == .failedRecoverable else {
            throw ProjectVaultRuntimeError.unavailable
        }
        guard let origin = failed.error?.origin,
              VaultTransferRetryPolicy.permitsNondestructiveArchiveOrigin(origin) else {
            throw ProjectVaultRuntimeError.unavailable
        }
        let engine = try makeTransferEngine(
            configuration,
            provider: archiveProvider(root: configuration.archive.url),
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        guard let retried = await engine.retryRecoverableTransfer(id: failed.id) else {
            throw ProjectVaultRuntimeError.unavailable
        }
        guard retried.id == failed.id, (retried.state == .archiveVerified || retried.isWaitingForProviderUpload) else {
            throw ProjectVaultRuntimeError.archiveFailed(
                retried.error?.message
                    ?? "The recoverable transfer stopped in \(retried.state.rawValue) before verification."
            )
        }
        if retried.state == .archiveVerified {
            try settingsStore.updateSettings { $0.vault.lastSuccessfulVerificationAt = now() }
        }
        // Project the verified transfer onto the current catalog entry, as
        // `snapshots()` would, so the caller does not cache the stale input record.
        guard let entry = try catalogStore.loadEntries().first(where: { $0.record.id == snapshot.record.id }) else {
            return ProjectVaultRuntimeSnapshot(record: snapshot.record, transfer: retried)
        }
        return try self.snapshot(entry: entry, transfer: retried, configuration: configuration)
    }

    /// The persisted backoff is also used by the mounted browser to wake recovery.
    /// Keep eligibility here so UI timers cannot bypass the engine's retry budget.
    /// A held project sets no deadline: recovery would keep its transfers as saved.
    public func nextAutomaticRecoveryDate() async throws -> Date? {
        _ = try configuration()
        guard !(try settingsStore.loadSettings()).vault.automationEmergencyStop else { return nil }
        let heldProjects = LocalVaultTransferEngine.projectsAwaitingRemovalReview(
            in: try transferStore.allTransferRecordsReport().records
        )
        let candidates = VaultTransferRecoveryPolicy.candidates(from: try transferStore.recoverableRecords())
        return candidates.compactMap { record -> Date? in
            guard !heldProjects.contains(record.projectID) else { return nil }
            if record.isWaitingForProviderUpload { return record.nextRetryAt }
            guard record.state == .failedRecoverable,
                  record.retryCount < recoveryPolicy.maximumAutomaticAttempts,
                  let origin = record.error?.origin,
                  VaultTransferRetryPolicy.permitsNondestructiveArchiveOrigin(origin) else { return nil }
            return record.nextRetryAt ?? now()
        }.min()
    }

    public func recoverAtLaunch() async {
        if let recoveryTask {
            await recoveryTask.task.value
            return
        }
        let id = UUID()
        let task = Task { await self.performRecoveryAtLaunch() }
        recoveryTask = (id, task)
        await task.value
        if recoveryTask?.id == id { recoveryTask = nil }
    }

    private func performRecoveryAtLaunch() async {
        guard let lease = try? acquireMutationLease() else { return }
        defer { releaseMutationLease(lease) }
        guard let configuration = try? configuration() else { return }
        // Fails closed: unreadable settings skip recovery; the browser's next snapshot read reports them.
        guard let settings = try? settingsStore.loadSettings(),
              !settings.vault.automationEmergencyStop else { return }
        let provider = archiveProvider(root: configuration.archive.url)
        if let transferEngine = try? makeTransferEngine(
            configuration,
            provider: provider,
            writeAdmission: makeWriteAdmission(settings: settings)
        ) { _ = await transferEngine.recoverAtLaunch() }
        let restoreEngine = makeRestoreEngine(
            configuration,
            provider: provider,
            writeAdmission: makeWriteAdmission(settings: settings)
        )
        _ = await restoreEngine.recoverAtLaunch()
    }
}
