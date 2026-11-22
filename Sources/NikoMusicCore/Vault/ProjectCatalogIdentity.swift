import Foundation

public struct ProjectID: Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: UUID

    public init(rawValue: UUID = UUID()) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue.uuidString.lowercased() }
}

public enum LocationKind: String, Codable, Sendable, CaseIterable {
    case active
    case archive
    case staging
}

public enum Availability: String, Codable, Sendable, CaseIterable {
    case local
    case onlineOnly
    case materializing
    case missing
}

public struct ProjectLocation: Hashable, Codable, Sendable {
    public let rootID: UUID
    public var relativePath: String
    public var kind: LocationKind
    public var availability: Availability
    public var lastSeenAt: Date

    public init(
        rootID: UUID,
        relativePath: String,
        kind: LocationKind,
        availability: Availability = .local,
        lastSeenAt: Date = Date()
    ) {
        self.rootID = rootID
        self.relativePath = relativePath
        self.kind = kind
        self.availability = availability
        self.lastSeenAt = lastSeenAt
    }
}

public struct ProjectRecord: Hashable, Codable, Sendable, Identifiable {
    public let id: ProjectID
    public var canonicalTitle: String
    public var locations: [ProjectLocation]
    public var pinned: Bool
    public var workflowState: ProjectWorkflowStatus?
    public var lastActivityAt: Date?
    public var lastVerifiedAt: Date?
    public var latestManifestID: UUID?

    public init(
        id: ProjectID = ProjectID(),
        canonicalTitle: String,
        locations: [ProjectLocation],
        pinned: Bool = false,
        workflowState: ProjectWorkflowStatus? = nil,
        lastActivityAt: Date? = nil,
        lastVerifiedAt: Date? = nil,
        latestManifestID: UUID? = nil
    ) {
        self.id = id
        self.canonicalTitle = canonicalTitle
        self.locations = locations
        self.pinned = pinned
        self.workflowState = workflowState
        self.lastActivityAt = lastActivityAt
        self.lastVerifiedAt = lastVerifiedAt
        self.latestManifestID = latestManifestID
    }
}

public struct ProjectFileIdentity: Hashable, Codable, Sendable {
    public var normalizedName: String
    public var byteCount: Int64
    public var modifiedAt: Date

    public init(name: String, byteCount: Int64, modifiedAt: Date) {
        self.normalizedName = Self.normalize(name)
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Identity evidence is deliberately separate from user-visible titles. A normalized name
/// can nominate a review candidate, but is never sufficient to merge two physical folders.
public struct ProjectIdentityEvidence: Hashable, Codable, Sendable {
    public var normalizedFolderName: String
    public var cubaseFiles: Set<ProjectFileIdentity>
    public var selectedContentHashes: Set<String>
    /// Present only for a complete live inventory with directly read file attributes.
    /// Older evidence has no marker and retains the stricter legacy precision checks.
    public var inventoryVersion: Int?

    public init(folderName: String, cubaseFiles: Set<ProjectFileIdentity>, selectedContentHashes: Set<String> = [], inventoryVersion: Int? = nil) {
        self.normalizedFolderName = Self.normalize(folderName)
        self.cubaseFiles = cubaseFiles
        self.selectedContentHashes = Set(selectedContentHashes.map { $0.lowercased() })
        self.inventoryVersion = inventoryVersion
    }

    public func isHighConfidenceMatch(with other: Self) -> Bool {
        if !selectedContentHashes.isDisjoint(with: other.selectedContentHashes) { return true }
        return !cubaseFiles.isEmpty && cubaseFiles == other.cubaseFiles
    }

    /// Continuity at one uniquely claimed Active location, never identity across locations.
    /// Existing files must remain, with positive sizes and no backward modification dates.
    /// A legacy same-size subsecond difference can be timestamp truncation, not a save.
    func isSaveEvolution(of stored: Self) -> Bool {
        guard !stored.cubaseFiles.isEmpty, !cubaseFiles.isEmpty,
              stored.cubaseFiles.allSatisfy({ $0.byteCount > 0 }),
              cubaseFiles.allSatisfy({ $0.byteCount > 0 }),
              stored.selectedContentHashes.isEmpty || selectedContentHashes.isEmpty
                || !stored.selectedContentHashes.isDisjoint(with: selectedContentHashes) else { return false }
        let oldFiles = Dictionary(grouping: stored.cubaseFiles, by: \.normalizedName)
        let newFiles = Dictionary(grouping: cubaseFiles, by: \.normalizedName)
        guard oldFiles.values.allSatisfy({ $0.count == 1 }), newFiles.values.allSatisfy({ $0.count == 1 }) else { return false }
        let complete = stored.inventoryVersion == 1 && inventoryVersion == 1
        for (name, previous) in oldFiles {
            guard let old = previous.first, let fresh = newFiles[name]?.first else { return false }
            if fresh == old { continue }
            let elapsed = fresh.modifiedAt.timeIntervalSince(old.modifiedAt)
            guard elapsed >= 0,
                  complete || (elapsed > 0 && (fresh.byteCount != old.byteCount || elapsed >= 1)) else { return false }
        }
        return true
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

public struct ProjectCatalogObservation: Hashable, Sendable {
    public var canonicalTitle: String
    public var location: ProjectLocation
    public var evidence: ProjectIdentityEvidence

    public init(canonicalTitle: String, location: ProjectLocation, evidence: ProjectIdentityEvidence) {
        self.canonicalTitle = canonicalTitle
        self.location = location
        self.evidence = evidence
    }
}

public struct ProjectCatalogEntry: Hashable, Codable, Sendable {
    public var record: ProjectRecord
    public var evidence: ProjectIdentityEvidence

    public init(record: ProjectRecord, evidence: ProjectIdentityEvidence) {
        self.record = record
        self.evidence = evidence
    }
}

public enum ProjectIdentityReviewResolution: String, Codable, Sendable {
    case pending
    case link
    case keepSeparate
}

public struct ProjectIdentityReview: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let existingProjectID: ProjectID
    public let candidateProjectID: ProjectID
    public let reason: String
    public var resolution: ProjectIdentityReviewResolution

    public init(
        id: UUID = UUID(),
        existingProjectID: ProjectID,
        candidateProjectID: ProjectID,
        reason: String,
        resolution: ProjectIdentityReviewResolution = .pending
    ) {
        self.id = id
        self.existingProjectID = existingProjectID
        self.candidateProjectID = candidateProjectID
        self.reason = reason
        self.resolution = resolution
    }
}

public struct ProjectCatalogReconciliation: Sendable {
    public var entries: [ProjectCatalogEntry]
    public var reviews: [ProjectIdentityReview]
    /// Legacy absolute path identifiers mapped to their stable project IDs.
    public var metadataMigrations: [String: ProjectID]

    public init(entries: [ProjectCatalogEntry], reviews: [ProjectIdentityReview], metadataMigrations: [String: ProjectID]) {
        self.entries = entries
        self.reviews = reviews
        self.metadataMigrations = metadataMigrations
    }
}

public struct ProjectCatalogReconciler: Sendable {
    /// Identity that cannot be decided from the catalog and the observation alone. Nothing is
    /// written for the observation; a person or a later repair has to decide.
    public enum Ambiguity: Error, Equatable, Sendable, CustomStringConvertible {
        /// More than one catalog entry claims the observed location.
        case duplicateLocation([ProjectID])
        /// Exactly one entry claims the observed location, but its evidence does not match
        /// the fresh evidence: legacy, partial, or a different project in the same folder.
        case locationEvidenceMismatch(ProjectID)
        /// The evidence matches more than one entry.
        case multipleStrongMatches([ProjectID])
        /// More than one catalog entry carries this project ID: a malformed catalog. No
        /// review can decide it, because a review names its two projects by their IDs.
        case duplicateProjectID(ProjectID)

        public var description: String {
            switch self {
            case .duplicateLocation(let ids):
                "\(ids.count) library entries point to this folder."
            case .locationEvidenceMismatch:
                "The library’s record of this folder doesn’t match its current project files."
            case .multipleStrongMatches(let ids):
                "\(ids.count) library entries match these project files."
            case .duplicateProjectID:
                "The library lists one project more than once."
            }
        }
    }

    public init() {}

    /// Binds one observed folder to a catalog entry. Location means the same root and the
    /// identical relative path string; evidence means the high-confidence rule (a shared
    /// content hash, or the exact same set of file identities). A folder name never binds.
    /// 0. Two entries with one project ID, at any location: ambiguous, whatever was observed.
    ///    Every step below finds an entry by its ID, so a Link would fold one such entry and
    ///    remove both.
    /// 1. Two or more entries at the location: ambiguous.
    /// 2. One entry at the location: reuse its single strong match, or a forward save
    ///    evolution at that Active location when no other entry strongly matches.
    /// 3. No entry at the location: one strong match merges (a moved folder); several are
    ///    ambiguous; none creates a new entry and, for matching names, a review.
    /// A resolved review decides the ambiguity it names. Any other ambiguity throws, so a
    /// caller cannot persist a half-decided result. `metadataMigrations` maps the observed
    /// location, and every entry a Link folded away, to its project.
    public func reconcile(
        existing: [ProjectCatalogEntry],
        existingReviews: [ProjectIdentityReview] = [],
        observation: ProjectCatalogObservation,
        observedAt: Date = Date()
    ) throws -> ProjectCatalogReconciliation {
        try Self.requireUniqueProjectIDs(existing)
        var pass = Pass(
            existing: existing,
            entries: existing,
            reviews: existingReviews,
            observation: observation,
            observedAt: observedAt
        )
        try pass.run()
        return ProjectCatalogReconciliation(entries: pass.entries, reviews: pass.reviews, metadataMigrations: pass.migrations)
    }

    /// Step 0 of `reconcile`. A caller that hands `reconcile` only a part of the catalog runs
    /// this on the whole catalog first: the part can leave out the entries that share an ID.
    public static func requireUniqueProjectIDs(_ entries: [ProjectCatalogEntry]) throws {
        var seenIDs: Set<ProjectID> = []
        if let repeated = entries.first(where: { !seenIDs.insert($0.record.id).inserted }) {
            throw Ambiguity.duplicateProjectID(repeated.record.id)
        }
    }

    /// One observation against the catalog. Every lookup scans `entries` in order, so an
    /// ambiguity names its entries, and a Link folds them, in catalog order.
    private struct Pass {
        /// The catalog as it was handed in, before a confirmed Link folded entries.
        let existing: [ProjectCatalogEntry]
        var entries: [ProjectCatalogEntry]
        var reviews: [ProjectIdentityReview]
        let observation: ProjectCatalogObservation
        let observedAt: Date
        var migrations: [String: ProjectID] = [:]

        private var location: ProjectLocation { observation.location }

        private var legacyPath: String {
            "root://\(location.rootID.uuidString.lowercased())/\(location.relativePath)"
        }

        mutating func run() throws {
            var sameLocation: [Int]
            var strongMatches: [Int]
            // A review names two projects. In a conflict of three or more, the pairs a
            // person already linked are merged first; the rest is decided only by reviews
            // that cover it (see `duplicateDecision`), never by a decision about two of them.
            var mergedLinks: Bool
            repeat {
                sameLocation = entries.indices.filter { entries[$0].locationIndex(of: location) != nil }
                strongMatches = entries.indices.filter {
                    entries[$0].evidence.isHighConfidenceMatch(with: observation.evidence)
                }
                let conflicting = conflictingIndexes(sameLocation: sameLocation, strongMatches: strongMatches)
                mergedLinks = conflicting.count > 2
                    && mergeConfirmedLinks(among: conflicting.map { entries[$0].record.id })
            } while mergedLinks

            if sameLocation.count > 1 {
                let ids = sameLocation.map { entries[$0].record.id }
                guard let decision = duplicateDecision(for: ids) else { throw Ambiguity.duplicateLocation(ids) }
                applyDuplicateDecision(decision, claimingIDs: ids)
                return
            }
            let locationIndex = sameLocation.first
            if let index = locationIndex, !strongMatches.contains(index) {
                let id = entries[index].record.id
                if let decision = mismatchDecision(for: id) {
                    applyMismatchDecision(decision, existingIndex: index)
                } else if strongMatches.isEmpty, isSaveEvolution(at: index) {
                    accept(at: index)
                } else {
                    throw Ambiguity.locationEvidenceMismatch(id)
                }
                return
            }
            if strongMatches.count > 1 {
                let ids = strongMatches.map { entries[$0].record.id }
                guard let decision = duplicateDecision(for: ids) else { throw Ambiguity.multipleStrongMatches(ids) }
                applyMultipleMatchDecision(decision, locationIndex: locationIndex, matchIDs: ids)
                return
            }
            if let index = locationIndex ?? strongMatches.first {
                accept(at: index)
                return
            }
            createEntry()
        }

        // MARK: Questions

        /// The entries an observation cannot be assigned between: several at its
        /// location, else several strong matches (when the claimed location, if any,
        /// is one of them). Mirrors the order of checks in `run`.
        private func conflictingIndexes(sameLocation: [Int], strongMatches: [Int]) -> [Int] {
            if sameLocation.count > 1 { return sameLocation }
            if let index = sameLocation.first, !strongMatches.contains(index) { return [] }
            return strongMatches.count > 1 ? strongMatches : []
        }

        /// Save continuity never crosses folders: the entry already held the observed folder
        /// as a present Active location in the catalog as handed in, and the fresh files
        /// continue its stored ones.
        private func isSaveEvolution(at index: Int) -> Bool {
            let entry = entries[index]
            guard location.kind == .active,
                  let stored = existing.first(where: { $0.record.id == entry.record.id }),
                  stored.record.locations.contains(where: {
                      $0.rootID == location.rootID && $0.relativePath == location.relativePath
                          && $0.kind == .active && $0.availability != .missing
                  })
            else { return false }
            return observation.evidence.isSaveEvolution(of: entry.evidence)
        }

        /// A Keep Separate / Link row about two already-cataloged projects must not
        /// silently resolve a later evidence mismatch at one of those folders.
        private func mismatchDecision(for existingID: ProjectID) -> ProjectIdentityReview? {
            let catalogIDs = Set(entries.map(\.record.id))
            let mismatchReason = Ambiguity.locationEvidenceMismatch(existingID).description
            return reviews.first { review in
                review.resolution != .pending
                    && review.existingProjectID == existingID
                    && !catalogIDs.contains(review.candidateProjectID)
                    && review.reason == mismatchReason
            }
        }

        /// A review decides exactly the two projects it names. A conflict of two is
        /// decided by their review. A conflict of three or more (confirmed links are
        /// already merged) is decided only once every pair in it was kept separate;
        /// a decision about two of them never merges or unclaims the others, which
        /// the person has not seen.
        private func duplicateDecision(for conflictingIDs: [ProjectID]) -> ProjectIdentityReview? {
            let conflicting = Set(conflictingIDs)
            if let exact = reviews.first(where: { review in
                review.resolution != .pending
                    && Set([review.existingProjectID, review.candidateProjectID]) == conflicting
            }) {
                return exact
            }
            guard conflicting.count > 2 else { return nil }
            let separate = reviews.filter { review in
                review.resolution == .keepSeparate
                    && conflicting.isSuperset(of: [review.existingProjectID, review.candidateProjectID])
            }
            let decidedPairs = Set(separate.map { Set([$0.existingProjectID, $0.candidateProjectID]) })
            for (offset, first) in conflictingIDs.enumerated() {
                for second in conflictingIDs[(offset + 1)...] where !decidedPairs.contains([first, second]) {
                    return nil
                }
            }
            // Keep Separate hands the folder to the candidate; prefer the one no
            // review turned down as the existing side.
            let turnedDown = Set(separate.map(\.existingProjectID))
            return separate.first { !turnedDown.contains($0.candidateProjectID) } ?? separate.first
        }

        /// Follows merges made earlier in this pass: an ID whose entry was folded
        /// into another resolves to that entry's ID; an unknown ID resolves to nil.
        private func currentID(for id: ProjectID) -> ProjectID? {
            var current = id
            var seen: Set<ProjectID> = []
            while !entries.contains(where: { $0.record.id == current }) {
                guard seen.insert(current).inserted, let next = migrations[current.description] else { return nil }
                current = next
            }
            return current
        }

        // MARK: Decisions a person made

        /// Several entries claim the observed folder.
        private mutating func applyDuplicateDecision(_ review: ProjectIdentityReview, claimingIDs: [ProjectID]) {
            switch review.resolution {
            case .pending:
                return
            case .keepSeparate:
                for index in entries.indices where entries[index].record.id != review.candidateProjectID {
                    unclaim(at: index)
                }
                adopt(review.candidateProjectID)
            case .link:
                link(claimingIDs, into: review.existingProjectID)
            }
        }

        /// One entry claims the observed folder, and its evidence does not match.
        private mutating func applyMismatchDecision(_ review: ProjectIdentityReview, existingIndex: Int) {
            switch review.resolution {
            case .pending:
                return
            case .link:
                accept(at: existingIndex)
            case .keepSeparate:
                unclaim(at: existingIndex)
                adopt(review.candidateProjectID)
            }
        }

        /// The evidence matches several entries; `locationIndex` is the one at the observed folder.
        private mutating func applyMultipleMatchDecision(
            _ review: ProjectIdentityReview,
            locationIndex: Int?,
            matchIDs: [ProjectID]
        ) {
            switch review.resolution {
            case .pending:
                return
            case .keepSeparate:
                if let locationIndex {
                    accept(at: locationIndex)
                } else {
                    adopt(ProjectID())
                }
            case .link:
                link(matchIDs, into: review.existingProjectID)
            }
        }

        /// Merges the pairs among `ids` that a person resolved as Link, each candidate
        /// into its existing entry (or into whatever that entry was merged into
        /// earlier in this pass). Returns whether anything was merged.
        private mutating func mergeConfirmedLinks(among ids: [ProjectID]) -> Bool {
            let conflicting = Set(ids)
            var merged = false
            for review in reviews where review.resolution == .link
                && conflicting.isSuperset(of: [review.existingProjectID, review.candidateProjectID]) {
                guard let keeper = currentID(for: review.existingProjectID),
                      let source = currentID(for: review.candidateProjectID),
                      keeper != source
                else { continue }
                fold([source], into: keeper)
                merged = true
            }
            return merged
        }

        // MARK: Changes

        /// Binds the observation to `entries[index]`.
        private mutating func accept(at index: Int) {
            var entry = entries[index]
            // Display identity may evolve with the current full-song delivery.
            // File evidence owns the ProjectID; older archive labels cannot undo
            // the title learned from the active project.
            if location.kind == .active,
               !observation.canonicalTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entry.record.canonicalTitle = observation.canonicalTitle
            }
            var seen = location
            seen.lastSeenAt = observedAt
            if let held = entry.locationIndex(of: location) {
                entry.record.locations[held] = seen
            } else {
                entry.record.locations.append(seen)
            }
            entry.record.lastVerifiedAt = observedAt
            // This is a current snapshot. Unioning old and new sizes/times makes no later
            // observation match it, so moving the project would silently fork its identity.
            entry.evidence.cubaseFiles = observation.evidence.cubaseFiles
            entry.evidence.inventoryVersion = observation.evidence.inventoryVersion
            entry.evidence.selectedContentHashes.formUnion(observation.evidence.selectedContentHashes)
            entries[index] = entry
            migrations[legacyPath] = entry.record.id
        }

        /// Binds the observation to the entry with `id`, which is created when the catalog has none.
        private mutating func adopt(_ id: ProjectID) {
            if let index = entries.firstIndex(where: { $0.record.id == id }) {
                accept(at: index)
            } else {
                entries.append(ProjectCatalogEntry(
                    record: ProjectRecord(id: id, canonicalTitle: observation.canonicalTitle, locations: [location]),
                    evidence: observation.evidence
                ))
                accept(at: entries.count - 1)
            }
        }

        /// No entry holds the folder or matches its files: a new project. A matching folder
        /// name only nominates a review; the ID is new, so no stored review names the pair yet.
        private mutating func createEntry() {
            let created = ProjectCatalogEntry(
                record: ProjectRecord(canonicalTitle: observation.canonicalTitle, locations: [location]),
                evidence: observation.evidence
            )
            migrations[legacyPath] = created.record.id
            let name = observation.evidence.normalizedFolderName
            for entry in entries where !name.isEmpty && entry.evidence.normalizedFolderName == name {
                reviews.append(ProjectIdentityReview(
                    existingProjectID: entry.record.id,
                    candidateProjectID: created.record.id,
                    reason: "The names match, but the files don’t clearly show it’s the same project."
                ))
            }
            entries.append(created)
        }

        /// Folds `ids` into `keeperID`, then binds the observation to the keeper.
        private mutating func link(_ ids: [ProjectID], into keeperID: ProjectID) {
            fold(ids, into: keeperID)
            if let index = entries.firstIndex(where: { $0.record.id == keeperID }) {
                accept(at: index)
            }
        }

        /// Moves the locations and evidence of `ids` into the keeper, removes their entries
        /// and records where each went.
        private mutating func fold(_ ids: [ProjectID], into keeperID: ProjectID) {
            guard let keeperIndex = entries.firstIndex(where: { $0.record.id == keeperID }) else { return }
            var keeper = entries[keeperIndex]
            for sourceID in ids where sourceID != keeperID {
                guard let source = entries.first(where: { $0.record.id == sourceID }) else { continue }
                for location in source.record.locations {
                    if let held = keeper.locationIndex(of: location) {
                        if keeper.record.locations[held].availability == .missing, location.availability != .missing {
                            keeper.record.locations[held] = location
                        }
                    } else {
                        keeper.record.locations.append(location)
                    }
                }
                keeper.evidence.cubaseFiles.formUnion(source.evidence.cubaseFiles)
                keeper.evidence.selectedContentHashes.formUnion(source.evidence.selectedContentHashes)
                migrations[sourceID.description] = keeperID
            }
            entries[keeperIndex] = keeper
            entries.removeAll { ids.contains($0.record.id) && $0.record.id != keeperID }
        }

        private mutating func unclaim(at index: Int) {
            guard let held = entries[index].locationIndex(of: location) else { return }
            entries[index].record.locations[held].availability = .missing
        }
    }
}

private extension ProjectCatalogEntry {
    /// The entry's location at the same root and the identical relative path string.
    func locationIndex(of place: ProjectLocation) -> Int? {
        record.locations.firstIndex { $0.rootID == place.rootID && $0.relativePath == place.relativePath }
    }
}
