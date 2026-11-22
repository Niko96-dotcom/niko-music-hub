import Foundation

public enum VaultRestorePhase: String, CaseIterable, Codable, Sendable {
    case materializingArchive
    case copyingToActiveStaging
    case verifyingActiveStaging
    case promotingActiveCopy
    case persistingActiveLocation
    case openingInCubase
    case superseded

    /// Every phase change a restore makes, each with the path that makes it.
    /// A change the table does not list throws before anything is saved.
    /// Finishing sets `completedAt` and stopping sets `stoppedAt`; neither
    /// changes the phase.
    static let allowedNextPhases: [VaultRestorePhase: Set<VaultRestorePhase>] = [
        // The restore chain (`LocalVaultRestoreEngine`). Launch reconcile retires
        // a losing duplicate in any phase before it completes (`superseded`).
        .materializingArchive: [.copyingToActiveStaging, .superseded],
        // The staging copy is gone and the Vault copy is not local: materialize again.
        .copyingToActiveStaging: [.verifyingActiveStaging, .materializingArchive, .superseded],
        .verifyingActiveStaging: [.promotingActiveCopy, .superseded],
        .promotingActiveCopy: [.persistingActiveLocation, .superseded],
        .persistingActiveLocation: [.openingInCubase, .superseded],
        .openingInCubase: [.superseded],
        .superseded: [],
    ]

    /// `next`, when the table lists the change from this phase.
    func checkedChange(to next: VaultRestorePhase) throws -> VaultRestorePhase {
        guard Self.allowedNextPhases[self, default: []].contains(next) else {
            throw VaultTransitionError.illegalRestorePhase(from: self, to: next)
        }
        return next
    }
}

public enum VaultRestoreFailureReason: String, Codable, Equatable, Sendable {
    case legacyProjectionEvidenceUnavailable
    case legacyProjectionIdentityMismatch
    case archiveTransferBindingUnavailable
    case activeDestinationIntegrityMismatch
    case archiveGenerationIntegrityMismatch
}

public struct VaultRestoreRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let projectID: ProjectID
    public let archiveGenerationURL: URL
    public var stagingURL: URL
    public let destinationURL: URL
    public let selectedProjectRelativePath: String?
    public let manifest: VaultManifest
    public let archiveTransferID: UUID?
    public let archiveTransferState: VaultTransferState?
    public let requiresArchiveMaterialization: Bool
    public var projectionSupplement: VaultProjectionSupplement?
    /// Changes only through `changePhase(to:)`, which the phase table checks.
    /// A new record starts in `materializingArchive`; a decoded one carries the
    /// phase its journal row holds.
    public private(set) var phase: VaultRestorePhase
    public var catalogLocationPersisted: Bool
    public var completedAt: Date?
    public let createdAt: Date
    public var updatedAt: Date
    public var error: String?
    public var failureReason: VaultRestoreFailureReason?
    public var supersededBy: UUID?
    /// Set when the person stopped this restore. Launch recovery leaves a
    /// stopped restore for an explicit retry instead of resuming it.
    public var stoppedAt: Date?

    /// The only change of a restore's phase. The phase table checks it; a
    /// change the table does not list throws, and the record keeps its phase.
    public mutating func changePhase(to next: VaultRestorePhase) throws {
        phase = try phase.checkedChange(to: next)
    }

    public var reviewGenerationURL: URL? {
        failureReason == .legacyProjectionEvidenceUnavailable ? archiveGenerationURL : nil
    }

    public init(
        id: UUID = UUID(),
        projectID: ProjectID,
        archiveGenerationURL: URL,
        stagingURL: URL,
        destinationURL: URL,
        manifest: VaultManifest,
        selectedProjectRelativePath: String? = nil,
        archiveTransferID: UUID? = nil,
        archiveTransferState: VaultTransferState? = nil,
        requiresArchiveMaterialization: Bool = true,
        projectionSupplement: VaultProjectionSupplement? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.projectID = projectID
        self.archiveGenerationURL = archiveGenerationURL
        self.stagingURL = stagingURL
        self.destinationURL = destinationURL
        self.selectedProjectRelativePath = selectedProjectRelativePath
        self.manifest = manifest
        self.archiveTransferID = archiveTransferID
        self.archiveTransferState = archiveTransferState
        self.requiresArchiveMaterialization = requiresArchiveMaterialization
        self.projectionSupplement = projectionSupplement
        self.phase = .materializingArchive
        self.catalogLocationPersisted = false
        self.completedAt = nil
        self.createdAt = createdAt
        self.updatedAt = createdAt
        self.error = nil
        self.failureReason = nil
        self.supersededBy = nil
        self.stoppedAt = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id, projectID, archiveGenerationURL, stagingURL, destinationURL
        case selectedProjectRelativePath
        /// Never decoded: a row of the removed linked-archive restore carries it.
        case linkedArchiveLocation
        case manifest, archiveTransferID, archiveTransferState, requiresArchiveMaterialization
        case projectionSupplement, phase, catalogLocationPersisted
        case completedAt, createdAt, updatedAt, error, failureReason, supersededBy, stoppedAt
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // A row of the removed linked-archive restore is unreadable on purpose:
        // the store reports it and never rewrites it, and restore work waits
        // while it exists, so nothing resumes, retries, supersedes or cleans up
        // its folders.
        if values.contains(.linkedArchiveLocation), try !values.decodeNil(forKey: .linkedArchiveLocation) {
            throw DecodingError.dataCorruptedError(forKey: .linkedArchiveLocation, in: values,
                debugDescription: "legacy linked-archive restore row; held for review")
        }
        id = try values.decode(UUID.self, forKey: .id)
        projectID = try values.decode(ProjectID.self, forKey: .projectID)
        archiveGenerationURL = try values.decode(URL.self, forKey: .archiveGenerationURL)
        stagingURL = try values.decode(URL.self, forKey: .stagingURL)
        destinationURL = try values.decode(URL.self, forKey: .destinationURL)
        selectedProjectRelativePath = try values.decodeIfPresent(String.self, forKey: .selectedProjectRelativePath)
        manifest = try values.decode(VaultManifest.self, forKey: .manifest)
        archiveTransferID = try values.decodeIfPresent(UUID.self, forKey: .archiveTransferID)
        archiveTransferState = try values.decodeIfPresent(
            VaultTransferState.self,
            forKey: .archiveTransferState
        )
        requiresArchiveMaterialization = try values.decodeIfPresent(
            Bool.self,
            forKey: .requiresArchiveMaterialization
        ) ?? true
        projectionSupplement = try values.decodeIfPresent(
            VaultProjectionSupplement.self,
            forKey: .projectionSupplement
        )
        phase = try values.decode(VaultRestorePhase.self, forKey: .phase)
        catalogLocationPersisted = try values.decode(Bool.self, forKey: .catalogLocationPersisted)
        completedAt = try values.decodeIfPresent(Date.self, forKey: .completedAt)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
        error = try values.decodeIfPresent(String.self, forKey: .error)
        failureReason = try values.decodeIfPresent(
            VaultRestoreFailureReason.self,
            forKey: .failureReason
        )
        supersededBy = try values.decodeIfPresent(UUID.self, forKey: .supersededBy)
        stoppedAt = try values.decodeIfPresent(Date.self, forKey: .stoppedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(projectID, forKey: .projectID)
        try values.encode(archiveGenerationURL, forKey: .archiveGenerationURL)
        try values.encode(stagingURL, forKey: .stagingURL)
        try values.encode(destinationURL, forKey: .destinationURL)
        try values.encodeIfPresent(selectedProjectRelativePath, forKey: .selectedProjectRelativePath)
        try values.encode(manifest, forKey: .manifest)
        try values.encodeIfPresent(archiveTransferID, forKey: .archiveTransferID)
        try values.encodeIfPresent(archiveTransferState, forKey: .archiveTransferState)
        try values.encode(requiresArchiveMaterialization, forKey: .requiresArchiveMaterialization)
        try values.encodeIfPresent(projectionSupplement, forKey: .projectionSupplement)
        try values.encode(phase, forKey: .phase)
        try values.encode(catalogLocationPersisted, forKey: .catalogLocationPersisted)
        try values.encodeIfPresent(completedAt, forKey: .completedAt)
        try values.encode(createdAt, forKey: .createdAt)
        try values.encode(updatedAt, forKey: .updatedAt)
        try values.encodeIfPresent(error, forKey: .error)
        try values.encodeIfPresent(failureReason, forKey: .failureReason)
        try values.encodeIfPresent(supersededBy, forKey: .supersededBy)
        try values.encodeIfPresent(stoppedAt, forKey: .stoppedAt)
    }
}

public protocol VaultRestoreStoring: Sendable {
    /// The verified Vault generation a restore of this project copies from, or nil.
    func verifiedArchiveGeneration(projectID: ProjectID) throws -> VaultTransferRecord?
    func saveRestore(_ record: VaultRestoreRecord) throws
    func claimRestore(_ record: VaultRestoreRecord) throws -> VaultRestoreClaimResult
    func restoreRecord(id: UUID) throws -> VaultRestoreRecord?
    /// Every restore that is neither complete nor superseded. Throws while any
    /// restore row is unreadable.
    func recoverableRestoreRecords() throws -> [VaultRestoreRecord]
    func reconcileRestoreRecordsForRecovery() throws -> [VaultRestoreRecord]
    /// Launch-recovery twin of `reconcileRestoreRecordsForRecovery()`: a row
    /// whose blob cannot be decoded is reported instead of failing the read,
    /// and while one exists every restore is held (neither retired nor
    /// returned). A failed statement or transaction still throws.
    func reconcileRestoreRecordsForRecoveryReport() throws -> VaultJournalReadReport<VaultRestoreRecord>
}

public enum VaultRestoreClaimResult: Equatable, Sendable {
    case claimed(VaultRestoreRecord)
    case existing(VaultRestoreRecord)
}

public extension VaultRestoreStoring {
    func claimRestore(_ record: VaultRestoreRecord) throws -> VaultRestoreClaimResult {
        try saveRestore(record)
        return .claimed(record)
    }

    func reconcileRestoreRecordsForRecovery() throws -> [VaultRestoreRecord] {
        try recoverableRestoreRecords()
    }

    func reconcileRestoreRecordsForRecoveryReport() throws -> VaultJournalReadReport<VaultRestoreRecord> {
        VaultJournalReadReport(records: try reconcileRestoreRecordsForRecovery())
    }
}

public protocol ActiveProjectLocationPersisting: Sendable {
    func persistActiveLocation(projectID: ProjectID, location: ProjectLocation) throws
}

public protocol VaultProjectOpening: Sendable {
    func openProject(at projectURL: URL, allowedRoot: URL, selectedRelativePath: String?) throws -> MusicItemOpener.OpenResult?
    @discardableResult
    func openProject(at projectURL: URL, allowedRoot: URL) throws -> MusicItemOpener.OpenResult?
}

public extension VaultProjectOpening {
    func openProject(at projectURL: URL, allowedRoot: URL, selectedRelativePath: String?) throws -> MusicItemOpener.OpenResult? {
        guard selectedRelativePath == nil else { throw LocalVaultRestoreError.noSupportedProject }
        return try openProject(at: projectURL, allowedRoot: allowedRoot)
    }
}
