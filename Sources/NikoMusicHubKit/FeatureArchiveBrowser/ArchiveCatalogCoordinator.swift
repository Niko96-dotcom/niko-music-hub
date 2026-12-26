import Foundation
import NikoMusicCore

/// Fail-closed song-metadata integrity state (M1). Tracks per-row corruption
/// from the last tolerant load plus whole-load failure, so explicit edits can
/// be refused without a fresh full-table read. Reference type so the
/// value-type coordinator can update it from non-mutating methods.
///
/// `@unchecked`: every `var` is read and written only under `lock`.
final class SongMetadataIntegrityState: @unchecked Sendable {
    private let lock = NSLock()
    private var corruptIDs: Set<String> = []
    /// Songs added without a successful metadata read (new-song merge failed):
    /// their stored details are unknown, so only they wait for the next load.
    private var unverifiedIDs: Set<String> = []
    private var loadFailed = false
    /// User-facing names (display title, else folder name) for warning copy.
    private var names: [String: String] = [:]
    private var detailsRevision: UInt64 = 0

    /// Grows with every write of song details and every change of the edit gate. Details read off the main
    /// actor are current only while it stands where it stood before the read.
    var revision: UInt64 { lock.withLock { detailsRevision } }

    func recordWrite() {
        lock.withLock { detailsRevision &+= 1 }
    }

    func recordLoadSuccess(corruptSongIDs: [String], names newNames: [String: String] = [:]) {
        lock.withLock {
            detailsRevision &+= 1
            corruptIDs = Set(corruptSongIDs)
            unverifiedIDs.removeAll()
            loadFailed = false
            names.merge(newNames) { _, latest in latest }
        }
    }

    func recordLoadFailure() {
        lock.withLock {
            detailsRevision &+= 1
            loadFailed = true
        }
    }

    func record(_ outcome: SongMetadataLoadOutcome) {
        switch outcome {
        case .loaded(let corruptSongIDs, let names):
            recordLoadSuccess(corruptSongIDs: corruptSongIDs, names: names)
        case .failed:
            recordLoadFailure()
        }
    }

    func recordCorrupt(songIDs: [String], names newNames: [String: String] = [:]) {
        lock.withLock {
            detailsRevision &+= 1
            corruptIDs.formUnion(songIDs)
            names.merge(newNames) { _, latest in latest }
        }
    }

    func clearCorrupt(songIDs: some Sequence<String>) {
        lock.withLock {
            detailsRevision &+= 1
            corruptIDs.subtract(songIDs)
        }
    }

    func recordUnverified(songID: String, name: String) {
        lock.withLock {
            detailsRevision &+= 1
            unverifiedIDs.insert(songID)
            names[songID] = name
        }
    }

    func corruptSnapshot() -> Set<String> {
        lock.withLock { corruptIDs }
    }

    func isUnverified(_ songID: String) -> Bool {
        lock.withLock { unverifiedIDs.contains(songID) }
    }

    func didFailLoad() -> Bool {
        lock.withLock { loadFailed }
    }

    /// Display title if known, otherwise the song folder's name. Never the raw ID.
    func name(for songID: String) -> String {
        lock.withLock { names[songID] } ?? SongMetadataIntegrityCopy.folderName(for: songID)
    }
}

/// What one full metadata load learned for the edit gate. Work the scan
/// orchestrator can still discard (incremental rescans) carries this back and
/// records it only once the batch is accepted (ENG-03).
enum SongMetadataLoadOutcome: Sendable, Equatable {
    case loaded(corruptSongIDs: [String], names: [String: String])
    case failed
}

/// Plain-language copy for song-detail integrity. Songs are named by display
/// title (or folder name); raw song IDs (paths) never reach the user.
enum SongMetadataIntegrityCopy {
    static let loadFailedEditsBlocked =
        "Song details could not be read; edits are blocked until song details reload — nothing was overwritten."
    static let loadFailedScan = "Song details could not be read; nothing was overwritten."
    /// The production metadata store failed to open, so nothing an edit changes could be kept.
    static let storageUnavailable =
        "Song details can't be saved right now; edits are blocked — nothing was changed."

    static func name(of song: Song) -> String {
        let title = song.effectiveDisplayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? song.originalFolderName : title
    }

    static func folderName(for songID: String) -> String {
        URL(fileURLWithPath: songID).lastPathComponent
    }

    static func corrupt(_ names: [String]) -> String {
        let sorted = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if sorted.count == 1 {
            return "Details for “\(sorted[0])” couldn't be read, so edits to it are paused; nothing was overwritten."
        }
        let shown = sorted.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
        let remainder = sorted.count > 3 ? ", …" : ""
        return "Details for \(CountCopy.count(sorted.count, "song")) couldn't be read (\(shown)\(remainder)), so edits to them are paused; nothing was overwritten."
    }

    static func unverified(_ name: String) -> String {
        "Details for “\(name)” couldn't be read yet, so edits to it are paused until the archive refreshes; nothing was overwritten."
    }

    static func repaired(names: [String], cleared: [SongUserMetadataListColumn]) -> String {
        let head = names.count == 1 ? "Repaired “\(names[0])”." : "Repaired \(CountCopy.count(names.count, "song"))."
        let order = SongUserMetadataListColumn.allCases
        let labels = order.filter(cleared.contains).map(\.label)
        guard !labels.isEmpty else { return head }
        return "\(head) Cleared: \(labels.joined(separator: ", "))."
    }

    static func repairFailed(names: [String]) -> String {
        names.count == 1
            ? "Couldn't repair “\(names[0])”; nothing was changed."
            : "Couldn't repair \(CountCopy.count(names.count, "song")); nothing was changed."
    }

    /// True for any song-detail integrity warning this module writes.
    static func isIntegrityWarning(_ message: String) -> Bool {
        message.hasPrefix("Details for ") || message.hasPrefix("Song details could not be read")
    }
}

/// Outcome of an explicit song-detail repair (D2).
struct SongMetadataRepairResult {
    /// Freshly reloaded metadata for every repaired song that now decodes.
    var reloaded: [String: SongUserMetadata] = [:]
    /// Lists that were reset across all repaired songs.
    var clearedLists: [SongUserMetadataListColumn] = []
    /// Songs that could not be repaired (store refused or still unreadable).
    var failedSongIDs: [String] = []
}

/// Scan, cache, and metadata merge/persist for the archive catalog. Owned by ``ArchiveLibraryStore``;
/// browse/UI orchestration stays in the view model.
@MainActor
struct ArchiveCatalogCoordinator {
    let archiveIndexStore: (any ArchiveIndexStoring)?
    /// Lets the rescan after launch reuse unchanged songs. Nil: every scan is a full scan.
    let folderFingerprintStore: SQLiteFolderFingerprintStore?
    let songMetadataStore: (any SongUserMetadataStoring)?
    /// True only when the production metadata store failed to open. A nil
    /// store with this false is the deliberate in-memory mode (tests, smoke
    /// runs): edits stay visible for the session only, by design. With this
    /// true every explicit edit is refused, because a visible edit would be
    /// lost on the next rescan or launch.
    let songMetadataStorageUnavailable: Bool
    let collaboratorStore: (any CollaboratorStoring)?
    let diagnostics: Diagnostics
    private let settingsStore: SettingsStore?
    private let integrity: SongMetadataIntegrityState
    /// Awaited at the start of the actual filesystem operation of an incremental update (after the
    /// orchestrator's pre-scan hold), so a test can park a batch while its I/O is in flight.
    /// Production leaves it nil.
    private let beforeIncrementalScan: (() async -> Void)?

    init(
        archiveIndexStore: (any ArchiveIndexStoring)?,
        folderFingerprintStore: SQLiteFolderFingerprintStore? = nil,
        songMetadataStore: (any SongUserMetadataStoring)?,
        songMetadataStorageUnavailable: Bool = false,
        collaboratorStore: (any CollaboratorStoring)?,
        diagnostics: Diagnostics,
        settingsStore: SettingsStore? = nil,
        integrity: SongMetadataIntegrityState = SongMetadataIntegrityState(),
        beforeIncrementalScan: (() async -> Void)? = nil
    ) {
        self.beforeIncrementalScan = beforeIncrementalScan
        self.archiveIndexStore = archiveIndexStore
        self.folderFingerprintStore = folderFingerprintStore
        self.songMetadataStore = songMetadataStore
        self.songMetadataStorageUnavailable = songMetadataStorageUnavailable
        self.collaboratorStore = collaboratorStore
        self.diagnostics = diagnostics
        self.settingsStore = settingsStore
        self.integrity = integrity
    }

    private static func loadExclusionTerms(settingsStore: SettingsStore?) -> [String] {
        // Exclusions only hide folders from a read-only scan; refusing it would hide the whole library.
        guard let settingsStore,
              let settings = try? settingsStore.loadSettings() else { return [] }
        return ScanExclusionPolicy.terms(from: settings.scanExclusionTerms)
    }

    func performScanSynchronously(roots: [URL]) throws -> ScanResult {
        let scanner = MusicArchiveScanner(
            exclusionTerms: Self.loadExclusionTerms(settingsStore: settingsStore)
        )
        return try scanner.scan(roots: roots)
    }

    /// A rescan behind cached songs takes the background worker budget, so it leaves cores and battery to
    /// the live UI. Both budgets keep user-initiated priority: utility moves the walk onto the efficiency
    /// cores and made the rescan after a cached launch about 50 % slower in the referee (2026-10-20).
    ///
    /// `cachedSongs` is for the rescan after launch only: a song folder that is proven unchanged keeps its cached
    /// song (`RescanBaseline`). Without cached songs or a fingerprint store every folder is read.
    func performScanDetached(
        roots: [URL],
        budget: ScanWorkerBudget = .interactive,
        reusing cachedSongs: [Song] = []
    ) async throws -> ScanResult {
        try Task.checkCancellation()
        let exclusionTerms = Self.loadExclusionTerms(settingsStore: settingsStore)
        let store = cachedSongs.isEmpty ? nil : folderFingerprintStore
        let scanTask = Task.detached(priority: .userInitiated) { [diagnostics] in
            let scanner = MusicArchiveScanner(exclusionTerms: exclusionTerms, workerBudget: budget)
            guard let store else { return try scanner.scan(roots: roots) }
            let baseline: RescanBaseline
            do {
                baseline = try store.baseline(for: cachedSongs)
            } catch {
                diagnostics.log(.warning, "Song folder fingerprints could not be read; every folder is scanned: \(error)")
                return try scanner.scan(roots: roots)
            }
            let rescan = try scanner.scan(roots: roots, reusing: baseline)
            diagnostics.log(.info, "Rescan after launch: \(CountCopy.count(rescan.reusedSongCount, "song folder")) unchanged, "
                + "\(CountCopy.count(rescan.result.songs.count, "song")) in all")
            do {
                try store.save(rescan.fingerprints, replacing: baseline)
            } catch {
                diagnostics.log(.warning, "Song folder fingerprints could not be saved: \(error)")
            }
            return rescan.result
        }
        return try await withTaskCancellationHandler(operation: {
            let result = try await scanTask.value
            try Task.checkCancellation()
            return result
        }, onCancel: {
            scanTask.cancel()
        })
    }

    struct IncrementalFilesystemApplyResult: Sendable {
        var songs: [Song]
        let diagnostics: ArchiveScanDiagnostics
        let incrementalSongCount: Int
        let firstUpdatedTitle: String?
        let scannedAt: Date
        /// Metadata-load degradation observed while merging (never a persist request).
        var persistenceWarning: String?
        /// Not yet recorded: `accept` records it once the orchestrator's discard
        /// and root-generation guards let the batch through.
        var metadataLoad: SongMetadataLoadOutcome?
        let detailsSource: DetailsSource

        /// What the song details in `songs` were merged from, so `accept` can tell that they are still
        /// current and merge them again when they are not.
        struct DetailsSource: Sendable {
            let scannedSongs: [Song]
            /// The songs this batch read again; the others are as they were when it began, also a song it was
            /// to read and could not (a root whose listing failed keeps its loose projects).
            let rescannedSongIDs: Set<String>
            let revision: UInt64
        }

        var statusMessage: String {
            if incrementalSongCount == 1, let firstUpdatedTitle {
                return "Updated \(firstUpdatedTitle) from filesystem change (\(CountCopy.count(songs.count, "song")))."
            }
            return "Updated \(CountCopy.count(incrementalSongCount, "song")) from filesystem change (\(songs.count) total)."
        }

        var catalogApplyResult: CatalogScanApplyResult {
            CatalogScanApplyResult(
                songs: songs,
                diagnostics: diagnostics,
                statusMessage: statusMessage,
                scannedAt: scannedAt,
                persistenceWarning: persistenceWarning,
                announceCompletion: false
            )
        }
    }

    struct CatalogScanApplyResult: Sendable {
        let songs: [Song]
        let diagnostics: ArchiveScanDiagnostics
        let statusMessage: String
        let scannedAt: Date
        /// Non-nil when the metadata load behind this scan was degraded
        /// (unreadable store or corrupt rows). Nothing was overwritten.
        let persistenceWarning: String?
        /// Full scans announce completion; incremental applies stay quiet (NMH-042).
        let announceCompletion: Bool

        init(
            songs: [Song],
            diagnostics: ArchiveScanDiagnostics,
            statusMessage: String,
            scannedAt: Date,
            persistenceWarning: String? = nil,
            announceCompletion: Bool = false
        ) {
            self.songs = songs
            self.diagnostics = diagnostics
            self.statusMessage = statusMessage
            self.scannedAt = scannedAt
            self.persistenceWarning = persistenceWarning
            self.announceCompletion = announceCompletion
        }
    }

    func applyFullScanResult(
        result: ScanResult,
        roots: [URL],
        collaborators: [Collaborator],
        scannedAt: Date
    ) -> CatalogScanApplyResult {
        let uniqueSongs = SongCatalogDeduplicator.uniqueByID(result.songs)
        let merged = mergeUserMetadataWithReport(into: uniqueSongs, collaborators: collaborators)
        let mergedResult = ScanResult(
            songs: merged.songs,
            globalWarnings: result.globalWarnings,
            skippedEntries: result.skippedEntries
        )
        let built = ArchiveScanDiagnosticsBuilder.build(result: mergedResult, roots: roots, scannedAt: scannedAt)
        return CatalogScanApplyResult(
            songs: merged.songs,
            diagnostics: built,
            statusMessage: built.compactSummaryLine,
            scannedAt: scannedAt,
            persistenceWarning: merged.persistenceWarning,
            announceCompletion: true
        )
    }

    /// Take it together with the songs handed to `applyIncrementalFilesystemUpdate`: an edit after that moment,
    /// also one during the folder scan, moves it, and `accept` then merges the batch again.
    var detailsRevision: UInt64 { integrity.revision }

    /// `existingDetailsRevision` is the `detailsRevision` from the moment `existingSongs` were taken.
    func applyIncrementalFilesystemUpdate(
        changedPaths: [URL],
        roots: [URL],
        existingSongs: [Song],
        existingDetailsRevision: UInt64,
        collaborators: [Collaborator],
        priorDiagnostics: ArchiveScanDiagnostics?
    ) async throws -> IncrementalFilesystemApplyResult? {
        let scannedAt = Date()
        if let hold = beforeIncrementalScan {
            await hold()
        }
        let incremental = try await performIncrementalScanDetached(
            changedPaths: changedPaths,
            roots: roots,
            existingSongs: existingSongs
        )
        guard !incremental.affectedSongIDs.isEmpty || !incremental.result.songs.isEmpty else {
            return nil
        }

        // Everything here grows with the catalog, not with the batch, so it stays off the main actor: the
        // stats of a batch that touches root entries (slow on external volumes), the read and merge of all
        // song details, and the diagnostics. An edit can land meanwhile; `accept` notices it by the revision.
        let unaffectedSongFoldersMayHaveMoved = ArchiveSongFolderResolver.mayMoveSongFolders(
            changedPaths: changedPaths,
            roots: roots
        )
        return await Task.detached(priority: .userInitiated) {
            let scannedSongs = SongCatalogDeduplicator.uniqueByID(Self.mergeIncrementalScan(
                existing: existingSongs,
                incremental: incremental.result,
                affectedSongIDs: incremental.affectedSongIDs,
                unaffectedSongFoldersMayHaveMoved: unaffectedSongFoldersMayHaveMoved
            ))
            // The orchestrator can still discard this batch, so the load outcome
            // goes back to it instead of reopening edits here (ENG-03).
            let withMetadata = mergeUserMetadataDeferringIntegrity(into: scannedSongs, collaborators: collaborators)
            let mergedResult = ScanResult(
                songs: withMetadata.songs,
                globalWarnings: incremental.result.globalWarnings,
                skippedEntries: incremental.result.skippedEntries
            )
            let built = ArchiveScanDiagnosticsBuilder.build(result: mergedResult, roots: roots, scannedAt: scannedAt)
            return IncrementalFilesystemApplyResult(
                songs: withMetadata.songs,
                diagnostics: ArchiveScanDiagnosticsBuilder.mergeIncremental(
                    prior: priorDiagnostics,
                    built: built,
                    rescanned: incremental.resolution
                ),
                incrementalSongCount: incremental.result.songs.count,
                firstUpdatedTitle: incremental.result.songs.first?.displayTitle,
                scannedAt: scannedAt,
                persistenceWarning: withMetadata.persistenceWarning,
                metadataLoad: withMetadata.metadataLoad,
                detailsSource: .init(
                    scannedSongs: scannedSongs, rescannedSongIDs: Set(incremental.result.songs.map(\.id)),
                    revision: existingDetailsRevision
                )
            )
        }.value
    }

    /// Takes a batch the orchestrator lets through: records its metadata load in the edit gate and returns
    /// what to apply, in one step on the main actor.
    ///
    /// A batch whose song details were read before an edit would show the old values, and the next edit of
    /// that song writes every field and so would overwrite the first edit in the store. When anything was
    /// written since the batch began, the details are read and merged again here, where no edit can come between.
    /// `current` are the songs on screen: one the batch did not read again keeps what an edit did to it, such
    /// as the version chosen anew after a manual choice was taken back, which its stored details do not name.
    func accept(
        _ update: IncrementalFilesystemApplyResult,
        current: [Song],
        collaborators: [Collaborator]
    ) -> CatalogScanApplyResult {
        var update = update
        if update.detailsSource.revision != integrity.revision {
            let source = update.detailsSource
            let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let songs = source.scannedSongs.map { song in
                source.rescannedSongIDs.contains(song.id) ? song : currentByID[song.id] ?? song
            }
            let merged = mergeUserMetadataDeferringIntegrity(into: songs, collaborators: collaborators)
            update.songs = merged.songs
            update.persistenceWarning = merged.persistenceWarning
            update.metadataLoad = merged.metadataLoad
        }
        recordMetadataLoad(update.metadataLoad)
        return update.catalogApplyResult
    }

    func performIncrementalScanDetached(
        changedPaths: [URL],
        roots: [URL],
        existingSongs: [Song]
    ) async throws -> (result: ScanResult, affectedSongIDs: Set<String>, resolution: ArchiveSongFolderResolver.Resolution) {
        try Task.checkCancellation()
        let resolution = ArchiveSongFolderResolver.resolve(changedPaths: changedPaths, roots: roots)
        guard !resolution.isEmpty else {
            return (ScanResult(), [], resolution)
        }
        let exclusionTerms = Self.loadExclusionTerms(settingsStore: settingsStore)
        let scanTask = Task.detached(priority: .userInitiated) {
            try MusicArchiveScanner(exclusionTerms: exclusionTerms)
                .scanIncremental(resolution: resolution, roots: roots)
        }
        let result = try await withTaskCancellationHandler(operation: {
            let result = try await scanTask.value
            try Task.checkCancellation()
            return result
        }, onCancel: {
            scanTask.cancel()
        })
        let affectedSongIDs = Self.affectedSongIDs(
            resolution: resolution,
            existing: existingSongs
        )
        return (result, affectedSongIDs, resolution)
    }

    nonisolated static func mergeIncrementalScan(
        existing: [Song],
        incremental: ScanResult,
        affectedSongIDs: Set<String>,
        fileManager: FileManager = .default,
        unaffectedSongFoldersMayHaveMoved: Bool = true
    ) -> [Song] {
        let uniqueExisting = SongCatalogDeduplicator.uniqueByID(existing)
        let uniqueIncoming = SongCatalogDeduplicator.uniqueByID(incremental.songs)
        let incomingByID = uniqueIncoming.reduce(into: [String: Song]()) { $0[$1.id] = $1 }
        var merged: [Song] = []
        merged.reserveCapacity(uniqueExisting.count + uniqueIncoming.count)

        for song in uniqueExisting {
            // Drop ghosts even when FSEvents did not mark the old path as affected
            // (common for Finder renames that only emit create events on the new name).
            // Only a batch touching root entries can do that; a batch confined to song
            // folders (a Cubase save) leaves every other song as it was, unstat'ed.
            if !affectedSongIDs.contains(song.id) {
                if !unaffectedSongFoldersMayHaveMoved || fileManager.fileExists(atPath: song.folderPath.path) {
                    merged.append(song)
                }
                continue
            }
            if let updated = incomingByID[song.id] {
                merged.append(updated)
            } else if incremental.unusableSongFolderIDs.contains(song.id) {
                // ENG-13: the scan recorded this folder as unusable; follow it, never re-list.
                continue
            } else if fileManager.fileExists(atPath: song.folderPath.path),
                      (try? fileManager.attributesOfItem(atPath: song.folderPath.path)[.type]) as? FileAttributeType
                        != .typeSymbolicLink {
                // Anything the recorded set does not cover (e.g. root-level CPR songs) keeps
                // the existing fallback: present and not a symlink stays.
                merged.append(song)
            }
        }

        let mergedIDs = Set(merged.map(\.id))
        for song in uniqueIncoming where !mergedIDs.contains(song.id) {
            merged.append(song)
        }

        merged.sort { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        return merged
    }

    private static func affectedSongIDs(
        resolution: ArchiveSongFolderResolver.Resolution,
        existing: [Song]
    ) -> Set<String> {
        // Folder song IDs are standardized paths; loose-project IDs are grouped below.
        var ids = Set(resolution.songFolders.map { $0.standardizedFileURL.path })

        // `standardizedFileURL` only strips the `/private` alias while the path exists, so a
        // folder that was just removed or renamed away standardizes to `/private/tmp/...`
        // while the song scanned before it vanished carries the `/tmp/...` id. Match on the
        // alias-stable spelling and report the song's own id, which is what the merge compares.
        let folderKeys = Set(ids.map(Self.aliasStablePath))
        for song in existing where folderKeys.contains(Self.aliasStablePath(song.id)) {
            ids.insert(song.id)
        }

        guard !resolution.rootsForRootLevelScan.isEmpty else { return ids }

        let rootPaths = Set(resolution.rootsForRootLevelScan.map { Self.aliasStablePath($0.standardizedFileURL.path) })
        for song in existing {
            let songPath = Self.aliasStablePath(song.folderPath.standardizedFileURL.path)
            for rootPath in rootPaths where isRootLevelCPRPath(songPath, ofRoot: rootPath) {
                ids.insert(song.id)
            }
        }
        return ids
    }

    /// Path spelling that does not depend on whether the file still exists: drops the
    /// `/private` prefix of the `/tmp`, `/var` and `/etc` aliases.
    private static func aliasStablePath(_ path: String) -> String {
        for alias in ["/private/tmp", "/private/var", "/private/etc"]
        where path == alias || path.hasPrefix(alias + "/") {
            return String(path.dropFirst("/private".count))
        }
        return path
    }

    private static func isRootLevelCPRPath(_ path: String, ofRoot rootPath: String) -> Bool {
        guard path.hasPrefix(rootPath + "/") else { return false }
        let relative = String(path.dropFirst(rootPath.count + 1))
        return !relative.contains("/") && ProjectFileFormat(url: URL(fileURLWithPath: path)) != nil
    }

    /// Fail-closed edit gate (M1). Non-nil when an explicit edit for `songID`
    /// must be refused without touching SQLite: either the last metadata load
    /// failed (all in-memory values are incomplete) or this row is known
    /// corrupt (in-memory values are defaulted). No full-table read here; uses
    /// only the last load's integrity snapshot plus the store's single-row
    /// backstop. Cleared only by a later successful load with correct data.
    func metadataEditBlockWarning(for songID: String) -> String? {
        if songMetadataStorageUnavailable {
            return SongMetadataIntegrityCopy.storageUnavailable
        }
        if integrity.didFailLoad() {
            return SongMetadataIntegrityCopy.loadFailedEditsBlocked
        }
        if integrity.corruptSnapshot().contains(songID) {
            return SongMetadataIntegrityCopy.corrupt([integrity.name(for: songID)])
        }
        if integrity.isUnverified(songID) {
            return SongMetadataIntegrityCopy.unverified(integrity.name(for: songID))
        }
        return nil
    }

    /// Song IDs whose stored rows are known corrupt (repairable).
    func corruptSongIDs() -> Set<String> {
        integrity.corruptSnapshot()
    }

    /// Current degraded-load warning for surfaces (like cache bootstrap) that
    /// do not already return a per-scan warning. Nil when integrity is clean.
    func metadataIntegrityWarning() -> String? {
        if integrity.didFailLoad() {
            return SongMetadataIntegrityCopy.loadFailedEditsBlocked
        }
        let corrupt = integrity.corruptSnapshot()
        guard !corrupt.isEmpty else { return nil }
        return SongMetadataIntegrityCopy.corrupt(corrupt.map { integrity.name(for: $0) })
    }

    /// Merge with integrity reporting. A throwing store yields an empty merge
    /// plus "Song details could not be read; nothing was overwritten." A store
    /// reporting corrupt rows merges the good rows and names the corrupt ones.
    /// Either way nothing is written back: scans never persist metadata, so a
    /// degraded load can never clobber stored titles/notes/status.
    func mergeUserMetadataWithReport(
        into scanned: [Song],
        collaborators: [Collaborator]
    ) -> (songs: [Song], persistenceWarning: String?) {
        let merged = mergeUserMetadataDeferringIntegrity(into: scanned, collaborators: collaborators)
        recordMetadataLoad(merged.metadataLoad)
        return (merged.songs, merged.persistenceWarning)
    }

    /// Records a load outcome in the edit gate. Nil (no metadata store) is a no-op.
    func recordMetadataLoad(_ outcome: SongMetadataLoadOutcome?) {
        guard let outcome else { return }
        integrity.record(outcome)
    }

    /// Merge without touching the edit gate; the caller records `metadataLoad`
    /// once the result is known to be applied.
    nonisolated func mergeUserMetadataDeferringIntegrity(
        into scanned: [Song],
        collaborators: [Collaborator]
    ) -> (songs: [Song], persistenceWarning: String?, metadataLoad: SongMetadataLoadOutcome?) {
        guard songMetadataStore != nil || collaboratorStore != nil else { return (scanned, nil, nil) }
        var metadata: [String: SongUserMetadata] = [:]
        var warning: String? = nil
        var outcome: SongMetadataLoadOutcome?
        if let songMetadataStore {
            switch loadMetadataReport(songMetadataStore, songs: scanned) {
            case .success(let report):
                metadata = report.metadata
                let names = Self.names(for: scanned, ids: report.corruptSongIDs)
                outcome = .loaded(corruptSongIDs: report.corruptSongIDs, names: names)
                if !report.corruptSongIDs.isEmpty {
                    warning = SongMetadataIntegrityCopy.corrupt(
                        report.corruptSongIDs.map { names[$0] ?? integrity.name(for: $0) }
                    )
                    diagnostics.log(.error, "Song metadata skipped corrupt rows for: \(report.corruptSongIDs.sorted().joined(separator: ", "))")
                }
            case .failure(let error):
                diagnostics.log(.error, "Song metadata load failed: \(error)")
                metadata = [:]
                outcome = .failed
                warning = SongMetadataIntegrityCopy.loadFailedScan
            }
        }
        let map = Dictionary(uniqueKeysWithValues: collaborators.map { ($0.id, $0) })
        let songs = ArchiveMetadataMerger.merge(
            scanned: scanned,
            metadataByID: metadata,
            collaboratorsByID: map
        )
        return (songs, warning, outcome)
    }

    /// Tolerant full read, shared by every metadata merge.
    private nonisolated func loadMetadataReport(
        _ store: any SongUserMetadataStoring,
        songs: [Song] = []
    ) -> Result<SongUserMetadataLoadReport, any Error> {
        Result {
            try store.migrateRootLevelSongIdentities(for: songs)
            return try store.loadAllWithReport()
        }
    }

    /// `scannedTitleOnly` ignores in-memory title edits (an edit the store
    /// just refused must not become the song's name in the warning).
    private nonisolated static func names(for songs: [Song], ids: [String], scannedTitleOnly: Bool = false) -> [String: String] {
        guard !ids.isEmpty else { return [:] }
        let wanted = Set(ids)
        var names: [String: String] = [:]
        for song in songs where wanted.contains(song.id) {
            if scannedTitleOnly {
                let title = song.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                names[song.id] = title.isEmpty ? song.originalFolderName : title
            } else {
                names[song.id] = SongMetadataIntegrityCopy.name(of: song)
            }
        }
        return names
    }

    /// Merge for a single song that is being ADDED to the live catalog (new
    /// song creation). The rest of the catalog is not replaced, so this never
    /// raises or clears the global edit gate (D3): a failed read only pauses
    /// edits to the new song, whose stored details are unknown, and returns a
    /// one-off warning. Corrupt rows found on the way are added to the per-song
    /// gate (that only ever blocks more, never less).
    func mergeUserMetadataForNewSong(
        _ song: Song,
        collaborators: [Collaborator]
    ) -> (song: Song, warning: String?) {
        guard songMetadataStore != nil || collaboratorStore != nil else { return (song, nil) }
        var metadata: SongUserMetadata?
        var warning: String?
        if let songMetadataStore {
            switch loadMetadataReport(songMetadataStore) {
            case .success(let report):
                metadata = report.metadata[song.id]
                if !report.corruptSongIDs.isEmpty {
                    integrity.recordCorrupt(
                        songIDs: report.corruptSongIDs,
                        names: Self.names(for: [song], ids: report.corruptSongIDs)
                    )
                }
                if report.corruptSongIDs.contains(song.id) {
                    warning = SongMetadataIntegrityCopy.corrupt([SongMetadataIntegrityCopy.name(of: song)])
                }
            case .failure(let error):
                diagnostics.log(.error, "Song metadata load for new song failed: \(error)")
                let name = SongMetadataIntegrityCopy.name(of: song)
                integrity.recordUnverified(songID: song.id, name: name)
                warning = SongMetadataIntegrityCopy.unverified(name)
            }
        }
        let map = Dictionary(uniqueKeysWithValues: collaborators.map { ($0.id, $0) })
        let merged = ArchiveMetadataMerger.merge(scanned: song, metadata: metadata, collaboratorsByID: map)
        return (merged, warning)
    }

    /// Explicit repair (D2): salvage each row through the store, then re-read
    /// and unblock only the songs whose rows now decode. Other songs' gates are
    /// untouched (their in-memory values were never replaced), and any newly
    /// corrupt rows seen on the re-read are added to the gate.
    func repairSongMetadata(songIDs: [String]) -> SongMetadataRepairResult {
        var result = SongMetadataRepairResult()
        guard let songMetadataStore, !songIDs.isEmpty else {
            result.failedSongIDs = songIDs
            return result
        }
        guard let repairing = songMetadataStore as? any SongUserMetadataRepairing else {
            result.failedSongIDs = songIDs
            return result
        }
        integrity.recordWrite()
        var cleared = Set<SongUserMetadataListColumn>()
        var attempted: [String] = []
        for songID in songIDs {
            do {
                if let repair = try repairing.repairCorruptRow(songID: songID) {
                    cleared.formUnion(repair.clearedLists)
                    diagnostics.log(.info, "Repaired song metadata row \(songID); cleared \(repair.clearedLists.map(\.rawValue))")
                }
                attempted.append(songID)
            } catch {
                diagnostics.log(.error, "Song metadata repair failed for \(songID): \(error)")
                result.failedSongIDs.append(songID)
            }
        }
        result.clearedLists = SongUserMetadataListColumn.allCases.filter(cleared.contains)
        switch loadMetadataReport(songMetadataStore) {
        case .success(let report):
            let stillCorrupt = Set(report.corruptSongIDs)
            if !stillCorrupt.isEmpty {
                integrity.recordCorrupt(songIDs: report.corruptSongIDs)
            }
            let healed = attempted.filter { !stillCorrupt.contains($0) }
            integrity.clearCorrupt(songIDs: healed)
            for songID in healed {
                result.reloaded[songID] = report.metadata[songID]
                    ?? SongUserMetadata(songID: songID)
            }
            result.failedSongIDs.append(contentsOf: attempted.filter { stillCorrupt.contains($0) })
        case .failure(let error):
            // Repaired rows stay blocked until a later read proves them clean.
            diagnostics.log(.error, "Song metadata reload after repair failed: \(error)")
            result.failedSongIDs.append(contentsOf: attempted)
        }
        return result
    }

    /// Detached cache load without integrity side effects. The caller applies
    /// the returned integrity only after confirming the result is still current
    /// (same root generation and no fresher scan applied); a stale cache result
    /// must never clear or set the fail-closed gate. Empty/failed results carry
    /// no integrity and must leave valid scan state untouched.
    struct ArchiveCacheLoadReport: Sendable {
        let result: ArchiveCacheLoadResult
        let corruptSongIDs: [String]
        let metadataLoadFailed: Bool
        let hasMetadataSources: Bool
    }

    /// Launch-time cache bootstrap. Decoding a real catalog snapshot is tens of MB of JSON,
    /// so the load, metadata merge, and decode all run off the main actor.
    func loadCachedSongsReportDetached(
        roots: [URL],
        collaborators: [Collaborator]
    ) async -> ArchiveCacheLoadReport {
        guard let archiveIndexStore else {
            return ArchiveCacheLoadReport(
                result: .empty,
                corruptSongIDs: [],
                metadataLoadFailed: false,
                hasMetadataSources: false
            )
        }
        let songMetadataStore = self.songMetadataStore
        let hasMetadataSources = songMetadataStore != nil || collaboratorStore != nil
        let outcome = await Task.detached(priority: .userInitiated) {
            () -> (result: ArchiveCacheLoadResult, logs: [String], corruptSongIDs: [String], metadataLoadFailed: Bool) in
            let snapshot: ArchiveIndexSnapshot?
            do {
                snapshot = try archiveIndexStore.loadLatest()
            } catch {
                return (
                    .failed("Archive cache could not be loaded. Details are in the diagnostics log."),
                    ["Archive cache load failed: \(error)"],
                    [],
                    false
                )
            }
            guard let snapshot, snapshot.matchesCurrentRoots(roots), !snapshot.songs.isEmpty else {
                return (.empty, [], [], false)
            }
            let uniqueSongs = SongCatalogDeduplicator.uniqueByID(snapshot.songs)
            guard hasMetadataSources else {
                return (
                    .loaded(
                        songs: PreviewAutoSelectionNormalizer.normalizedForLaunch(
                            uniqueSongs, snapshotVersion: snapshot.previewSemanticsVersion
                        ),
                        scannedAt: snapshot.scannedAt
                    ),
                    [],
                    [],
                    false
                )
            }
            var logs: [String] = []
            let metadata: [String: SongUserMetadata]
            var corruptSongIDs: [String] = []
            var metadataLoadFailed = false
            do {
                try songMetadataStore?.migrateRootLevelSongIdentities(for: uniqueSongs)
                if let songMetadataStore {
                    let report = try songMetadataStore.loadAllWithReport()
                    metadata = report.metadata
                    corruptSongIDs = report.corruptSongIDs
                    if !report.corruptSongIDs.isEmpty {
                        logs.append("Song metadata skipped corrupt rows for: \(report.corruptSongIDs.sorted().joined(separator: ", "))")
                    }
                } else {
                    metadata = [:]
                }
            } catch {
                logs.append("Song metadata load failed: \(error)")
                metadata = [:]
                metadataLoadFailed = true
            }
            let map = Dictionary(uniqueKeysWithValues: collaborators.map { ($0.id, $0) })
            let merged = ArchiveMetadataMerger.merge(
                scanned: uniqueSongs,
                metadataByID: metadata,
                collaboratorsByID: map
            )
            return (
                .loaded(
                    songs: PreviewAutoSelectionNormalizer.normalizedForLaunch(
                        merged, snapshotVersion: snapshot.previewSemanticsVersion
                    ),
                    scannedAt: snapshot.scannedAt
                ),
                logs,
                corruptSongIDs,
                metadataLoadFailed
            )
        }.value
        for log in outcome.logs {
            diagnostics.log(.error, log)
        }
        return ArchiveCacheLoadReport(
            result: outcome.result,
            corruptSongIDs: outcome.corruptSongIDs,
            metadataLoadFailed: outcome.metadataLoadFailed,
            hasMetadataSources: hasMetadataSources
        )
    }

    /// Legacy entry point for direct callers. Applies cache integrity
    /// immediately; the launch bootstrap in the view model uses
    /// `loadCachedSongsReportDetached` plus `applyCacheLoadReport` so a stale
    /// result can be dropped before it touches the gate.
    func loadCachedSongsDetached(
        roots: [URL],
        collaborators: [Collaborator]
    ) async -> ArchiveCacheLoadResult {
        let report = await loadCachedSongsReportDetached(roots: roots, collaborators: collaborators)
        applyCacheLoadReport(report)
        return report.result
    }

    /// Records cache integrity for a current result. No-op for empty/failed
    /// results so missing cache never clears valid scan state.
    /// Fail-closed (M1): current loaded snapshots feed the same gate as scans,
    /// otherwise an edit before the first full scan could clobber a corrupt
    /// row (or defaulted values after a failed load) with no visible block.
    func applyCacheLoadReport(_ report: ArchiveCacheLoadReport) {
        if case .loaded(let songs, _) = report.result {
            if report.metadataLoadFailed {
                integrity.recordLoadFailure()
            } else if report.hasMetadataSources {
                integrity.recordLoadSuccess(
                    corruptSongIDs: report.corruptSongIDs,
                    names: Self.names(for: songs, ids: report.corruptSongIDs)
                )
            }
        }
    }

    /// Single-row (or single-edit) persist for explicit user edits and new songs.
    /// Never called for whole-catalog scans: scans must not rewrite stored
    /// metadata (P0 data-loss fix). Fail-closed (M1): refuses blocked songs
    /// without touching SQLite (no row or status-history mutation); good rows
    /// in the same request still persist. No full-table read here.
    func persistUserMetadata(for songs: [Song]) -> String? {
        guard !songs.isEmpty else { return nil }
        // Never report success when the production store is missing.
        if songMetadataStorageUnavailable { return SongMetadataIntegrityCopy.storageUnavailable }
        guard let songMetadataStore else { return nil }
        var allowed: [Song] = []
        allowed.reserveCapacity(songs.count)
        var blockWarnings: [String] = []
        for song in songs {
            if let block = metadataEditBlockWarning(for: song.id) {
                blockWarnings.append(block)
            } else {
                allowed.append(song)
            }
        }
        var persistWarning: String?
        if !allowed.isEmpty {
            let items = allowed.map { SongUserMetadata.from(song: $0) }
            integrity.recordWrite()
            do {
                try songMetadataStore.upsertAll(items)
            } catch let corrupt as SongUserMetadataCorruptRowError {
                // Store-level backstop: corruption appeared after the last load
                // (or a caller bypassed the pre-check). Record it so later edits
                // block without another store hit, and warn visibly.
                integrity.recordCorrupt(songIDs: corrupt.songIDs, names: Self.names(for: allowed, ids: corrupt.songIDs, scannedTitleOnly: true))
                let sorted = corrupt.songIDs.sorted()
                diagnostics.log(.error, "Refused metadata overwrite for corrupt rows: \(sorted.joined(separator: ", "))")
                persistWarning = SongMetadataIntegrityCopy.corrupt(sorted.map { integrity.name(for: $0) })
            } catch {
                diagnostics.log(.error, "Song metadata save failed: \(error)")
                persistWarning = "Song metadata could not be saved. Your edit is shown but may be lost on the next launch."
            }
        }
        if blockWarnings.isEmpty { return persistWarning }
        let blockMessage = blockWarnings.joined(separator: " ")
        if let persistWarning { return "\(blockMessage) \(persistWarning)" }
        return blockMessage
    }

    /// Off-main-actor variant of ``persistCachedIndex(roots:songs:scannedAt:)`` — encoding the
    /// whole catalog to JSON is proportional to catalog size and stalls the UI on the main actor.
    func persistCachedIndexDetached(roots: [URL], songs: [Song], scannedAt: Date) async -> String? {
        guard let archiveIndexStore else { return nil }
        let snapshot = ArchiveIndexSnapshot(
            roots: roots.map { $0.standardizedFileURL.path },
            songs: SongCatalogDeduplicator.uniqueByID(songs),
            scannedAt: scannedAt,
            // Saved songs come from a scan or a load that used the current preview semantics.
            previewSemanticsVersion: PreviewAutoSelectionNormalizer.currentVersion
        )
        let failure = await Task.detached(priority: .utility) { () -> String? in
            do {
                try archiveIndexStore.save(snapshot)
                return nil
            } catch {
                return "\(error)"
            }
        }.value
        guard let failure else { return nil }
        diagnostics.log(.error, "Archive cache save failed: \(failure)")
        return "Archive cache could not be saved. The next launch may need a full scan."
    }
}

enum ArchiveCacheLoadResult {
    case loaded(songs: [Song], scannedAt: Date)
    case empty
    case failed(String)
}
