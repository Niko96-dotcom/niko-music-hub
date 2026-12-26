import Darwin
import Foundation

public struct MusicArchiveScanner: Sendable {
    @SendableFileManager private var fileManager: FileManager
    private let titleResolver: SongTitleResolver
    private let projectDetector: ProjectVersionDetector
    private let previewDetector: PreviewCandidateDetector
    private let previewRanker: PreviewConfidenceRanker
    private let sidecarNotesReader: SidecarNotesReader
    private let exclusionTerms: [String]
    private let workerBudget: ScanWorkerBudget
    /// Test seams for filesystem races; production leaves them empty.
    var raceHooks = RaceHooks()
    /// Benchmark seam: fixes the number of folder workers, ignoring the volume and the budget.
    var workerLimitOverride: Int?

    /// `@unchecked` for the two test closures that are not `@Sendable`: a scanner with either one
    /// installed keeps the serial walk (`scanSongFolders`), so they only run on the thread that called `scan`.
    struct RaceHooks: @unchecked Sendable {
        /// Runs after the song-folder walk lists an entry and before the scan resolves it.
        var entryListed: ((URL) -> Void)?
        /// Runs after a song folder's walk and before its preview files are opened.
        var songWalked: ((URL) -> Void)?
        /// Runs on the worker thread just before a song folder is scanned. Unlike the two hooks
        /// above it keeps the parallel walk, so tests can observe it (and cancel during it).
        var folderWillScan: (@Sendable (URL) -> Void)?
    }

    public init(
        fileManager: FileManager = .default,
        exclusionTerms: [String] = [],
        workerBudget: ScanWorkerBudget = .interactive
    ) {
        _fileManager = SendableFileManager(fileManager)
        self.exclusionTerms = exclusionTerms.map { $0.lowercased() }
        self.workerBudget = workerBudget
        self.titleResolver = SongTitleResolver()
        self.projectDetector = ProjectVersionDetector(fileManager: fileManager)
        self.previewDetector = PreviewCandidateDetector(fileManager: fileManager)
        self.previewRanker = PreviewConfidenceRanker()
        self.sidecarNotesReader = SidecarNotesReader(fileManager: fileManager)
    }

    public func scan(roots: [URL]) throws -> ScanResult {
        try scan(roots: roots, reusing: nil).result
    }

    /// `scan(roots:)` that takes the song of each folder that `baseline` proves unchanged instead of reading its
    /// files. The result is the one of a full scan: roots, root entries, exclusions and project files at a root
    /// are read as always, and a folder with any doubt is scanned. `fingerprints` belong to the next baseline;
    /// `reusedSongCount` songs came from this one.
    public func scan(
        roots: [URL],
        reusing baseline: RescanBaseline?
    ) throws -> (result: ScanResult, fingerprints: [String: Data], reusedSongCount: Int) {
        try Task.checkCancellation()
        var songs: [Song] = []
        var globalWarnings: [String] = []
        var skippedEntries: [SkippedScanEntry] = []
        var unusableSongFolderIDs: Set<String> = []
        var fingerprints: [String: Data] = [:]
        var reusedSongCount = 0

        for root in roots {
            try Task.checkCancellation()
            let standardizedRoot = root.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: standardizedRoot.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                let message = "Root is not a directory: \(standardizedRoot.path)"
                globalWarnings.append(message)
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .invalidRoot,
                        label: standardizedRoot.path,
                        reason: "Root is not a directory"
                    )
                )
                continue
            }

            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: standardizedRoot,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                let message = "Could not read root: \(standardizedRoot.path)"
                globalWarnings.append(message)
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .invalidRoot,
                        label: standardizedRoot.path,
                        reason: "Could not read root: \(error.localizedDescription)"
                    )
                )
                continue
            }
            let rootLevelVersions: [ProjectVersion]
            do {
                try Task.checkCancellation()
                rootLevelVersions = try projectDetector.detectImmediateVersions(in: standardizedRoot)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                globalWarnings.append("Could not read root-level project files: \(standardizedRoot.path)")
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .unreadableChild,
                        label: standardizedRoot.lastPathComponent,
                        reason: "Could not read root-level project files: \(error.localizedDescription)"
                    )
                )
                rootLevelVersions = []
            }
            let rootLevelCPRPaths = Set(rootLevelVersions.map { $0.filePath.standardizedFileURL.path })
            songs.append(contentsOf: rootLevelSongs(from: rootLevelVersions))

            // Classify every root entry first (one stat each), then scan the song folders. Song folders
            // are independent, so a large archive scans them on several cores; outcomes are merged back
            // in directory order, which leaves `songs`, `skippedEntries` and `unusableSongFolderIDs`
            // exactly as a one-folder-at-a-time walk built them.
            var entries: [RootEntry] = []
            entries.reserveCapacity(children.count)
            var songFolders: [URL] = []
            for child in children {
                try Task.checkCancellation()
                let values: URLResourceValues
                do {
                    values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                } catch {
                    entries.append(.skipped(
                        SkippedScanEntry(
                            kind: .unreadableChild,
                            label: child.lastPathComponent,
                            reason: "Could not read entry: \(error.localizedDescription)"
                        )
                    ))
                    continue
                }
                if values.isSymbolicLink == true {
                    entries.append(.skipped(
                        SkippedScanEntry(
                            kind: .unreadableChild,
                            label: child.lastPathComponent,
                            reason: "Skipped symbolic-link folder at archive root"
                        )
                    ))
                    continue
                }
                if values.isDirectory == true {
                    let folderName = child.lastPathComponent
                    if ScanExclusionPolicy.shouldSkipFolder(named: folderName, terms: exclusionTerms) {
                        entries.append(.skipped(
                            SkippedScanEntry(
                                kind: .unreadableChild,
                                label: folderName,
                                reason: "Excluded by scan settings"
                            )
                        ))
                        continue
                    }
                    entries.append(.songFolder)
                    songFolders.append(child)
                    continue
                }

                if rootLevelCPRPaths.contains(child.standardizedFileURL.path) {
                    continue
                }

                entries.append(.skipped(
                    SkippedScanEntry(
                        kind: .nonFolderAtRoot,
                        label: child.lastPathComponent,
                        reason: SkippedScanEntry.standardNonFolderAtRootReason
                    )
                ))
            }

            var outcomes = try scanSongFolders(songFolders, root: standardizedRoot, reusing: baseline).makeIterator()
            for entry in entries {
                switch entry {
                case .skipped(let skipped):
                    skippedEntries.append(skipped)
                case .songFolder:
                    guard let outcome = outcomes.next() else { preconditionFailure("A song folder has no scan outcome") }
                    switch outcome {
                    case .song(let song, let fingerprint):
                        songs.append(song)
                        if let fingerprint { fingerprints[song.id] = fingerprint }
                    case .reused(let song, let fingerprint):
                        songs.append(song)
                        fingerprints[song.id] = fingerprint
                        reusedSongCount += 1
                    case .failed(let skipped, let unusablePath):
                        if let unusablePath { unusableSongFolderIDs.insert(unusablePath) }
                        skippedEntries.append(skipped)
                    }
                }
            }
        }

        try Task.checkCancellation()
        songs.sort { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        skippedEntries.sort {
            let kindOrder = $0.kind.rawValue.localizedCaseInsensitiveCompare($1.kind.rawValue)
            if kindOrder != .orderedSame { return kindOrder == .orderedAscending }
            return $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }
        let result = ScanResult(
            songs: songs,
            globalWarnings: globalWarnings,
            skippedEntries: skippedEntries,
            unusableSongFolderIDs: unusableSongFolderIDs
        )
        return (result, fingerprints, reusedSongCount)
    }

    /// One archive-root entry in directory order: either already decided, or a song folder whose
    /// scan outcome is taken from the next slot of the batch scan.
    private enum RootEntry {
        case skipped(SkippedScanEntry)
        case songFolder
    }

    private enum FolderOutcome {
        /// `fingerprint` is for the next `RescanBaseline`; nil without a baseline and for a folder in doubt.
        case song(Song, fingerprint: Data?)
        case reused(Song, fingerprint: Data)
        /// `unusablePath` is set when the song base itself failed, so the incremental merge drops the card.
        case failed(SkippedScanEntry, unusablePath: String?)
    }

    /// Folders per batch. The size adapts to how long a batch takes: large batches keep every thread
    /// busy on fast storage, small ones keep progress steady when each folder is slow (a network volume
    /// or a cloud drive). Cancellation also stops a running batch (see `scanSongFolders`).
    private static let minimumScanBatchSize = 32
    private static let maximumScanBatchSize = 256
    private static let targetScanBatchSeconds = 0.15
    /// Below this many song folders the serial walk is as fast and simpler.
    private static let parallelScanMinimumFolders = 16
    /// Threads scanning song folders at once: the smaller of what the root's volume handles well
    /// (`ScanWorkerBudget.volumeLimit`) and the caller's budget. Each folder is dozens of file opens and
    /// header reads; past a handful of threads the kernel spends the gain on contention (see `ParallelMap`).
    private func scanThreads(for root: URL, budget: ScanWorkerBudget) -> Int {
        if let workerLimitOverride { return max(1, workerLimitOverride) }
        return max(1, min(ScanWorkerBudget.volumeLimit(for: root), budget.maximumWorkers))
    }

    private func scanOutcome(of folder: URL, reusing baseline: RescanBaseline?) throws -> FolderOutcome {
        do {
            try Task.checkCancellation()
            guard let baseline, let state = SongFolderState(folder: folder) else {
                return .song(try scanSongFolder(folder).song, fingerprint: nil)
            }
            if let known = baseline.song(for: folder, in: state) {
                return .reused(known.song, fingerprint: known.fingerprint)
            }
            let (song, isComplete) = try scanSongFolder(folder)
            guard isComplete else { return .song(song, fingerprint: nil) }
            return .song(song, fingerprint: baseline.fingerprint(of: song, before: state, after: SongFolderState(folder: folder)))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let unusablePath = (error as? ScanError)?.isSongBaseFailure == true ? folder.standardizedFileURL.path : nil
            return .failed(
                SkippedScanEntry(
                    kind: .unreadableChild,
                    label: folder.lastPathComponent,
                    reason: "Could not scan folder: \(error.localizedDescription)"
                ),
                unusablePath: unusablePath
            )
        }
    }

    /// Outcomes in the order of `folders`. The race hooks run test code that assumes one folder at a
    /// time, so a scanner with one of them installed keeps the serial walk.
    private func scanSongFolders(
        _ folders: [URL],
        root: URL,
        reusing baseline: RescanBaseline?
    ) throws -> [FolderOutcome] {
        let threads = scanThreads(for: root, budget: workerBudget)
        guard raceHooks.entryListed == nil, raceHooks.songWalked == nil, threads > 1,
              folders.count >= Self.parallelScanMinimumFolders else {
            return try folders.map { folder in
                try Task.checkCancellation()
                raceHooks.folderWillScan?(folder)
                return try autoreleasepool { try scanOutcome(of: folder, reusing: baseline) }
            }
        }
        // Cancellation inside a batch: the workers run on GCD threads, where `Task.isCancelled` is always
        // false, so each one asks the scan's own task before a folder. Stopping takes at most the folders
        // already in work (`ScanWorkerBudgetTests.testCancellationStopsInsideABatch`).
        let folderWillScan = raceHooks.folderWillScan
        var outcomes: [FolderOutcome] = []
        outcomes.reserveCapacity(folders.count)
        var start = 0
        var batchSize = Self.minimumScanBatchSize
        var reusesSongs = true
        while start < folders.count {
            try Task.checkCancellation()
            let end = min(folders.count, start + batchSize)
            let began = ContinuousClock.now
            // Without one reused song the rescan after launch is a full scan (a new app or system build):
            // it gets every worker, or it would take longer than a scan without a baseline.
            outcomes.append(contentsOf: try withUnsafeCurrentTask { task in
                // The task outlives this call, and reading its cancellation is safe from any thread.
                nonisolated(unsafe) let task = task
                return try ParallelMap.map(
                    Array(folders[start..<end]), minimumParallelCount: 2,
                    maximumThreads: reusesSongs ? threads : scanThreads(for: root, budget: .interactive)
                ) { folder in
                    if task?.isCancelled == true { throw CancellationError() }
                    folderWillScan?(folder)
                    return try scanOutcome(of: folder, reusing: baseline)
                }
            })
            let elapsed = began.duration(to: .now)
            let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
            if seconds > 0 {
                let scaled = Double(batchSize) * Self.targetScanBatchSeconds / seconds
                batchSize = min(Self.maximumScanBatchSize, max(Self.minimumScanBatchSize, Int(scaled)))
            } else {
                batchSize = Self.maximumScanBatchSize
            }
            if baseline != nil {
                reusesSongs = outcomes[start..<end].contains { if case .reused = $0 { true } else { false } }
            }
            start = end
        }
        return outcomes
    }

    /// Rescan only song folders and/or root-level CPR groups affected by filesystem changes.
    public func scanIncremental(
        resolution: ArchiveSongFolderResolver.Resolution,
        roots: [URL]
    ) throws -> ScanResult {
        try Task.checkCancellation()
        var songs: [Song] = []
        var skippedEntries: [SkippedScanEntry] = []
        var unusableSongFolderIDs: Set<String> = []

        for folder in resolution.songFolders.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            // Same exclusion rule as `scan`; the merge drops a card cached before the exclusion.
            if ScanExclusionPolicy.shouldSkipFolder(named: folder.lastPathComponent, terms: exclusionTerms) {
                unusableSongFolderIDs.insert(folder.standardizedFileURL.path)
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .unreadableChild,
                        label: folder.lastPathComponent,
                        reason: "Excluded by scan settings"
                    )
                )
                continue
            }
            // Same rule as `scan`: a symlink at the archive root is never followed. This is a
            // single `lstat` (via the song-base verification in `scanSongFolder`): `S_IFLNK`
            // keeps the existing skipped reason, while a vanished path or non-directory keeps
            // the existing silent-drop behavior. No fail-open `resourceValues`/`fileExists`
            // sequence that a swap could slip between.
            do {
                songs.append(try scanSongFolder(folder).song)
            } catch is CancellationError {
                throw CancellationError()
            } catch ScanError.songBaseLeavesBase {
                unusableSongFolderIDs.insert(folder.standardizedFileURL.path)
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .unreadableChild,
                        label: folder.lastPathComponent,
                        reason: "Skipped symbolic-link folder at archive root"
                    )
                )
            } catch ScanError.songBaseUnavailable {
                unusableSongFolderIDs.insert(folder.standardizedFileURL.path)
                continue
            } catch {
                if let songBaseError = error as? ScanError, songBaseError.isSongBaseFailure {
                    unusableSongFolderIDs.insert(folder.standardizedFileURL.path)
                }
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .unreadableChild,
                        label: folder.lastPathComponent,
                        reason: "Could not scan folder: \(error.localizedDescription)"
                    )
                )
            }
        }

        for root in resolution.rootsForRootLevelScan.sorted(by: { $0.path < $1.path }) {
            try Task.checkCancellation()
            let standardizedRoot = root.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: standardizedRoot.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                continue
            }
            do {
                let rootLevelVersions = try projectDetector.detectImmediateVersions(in: standardizedRoot)
                songs.append(contentsOf: rootLevelSongs(from: rootLevelVersions))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                skippedEntries.append(
                    SkippedScanEntry(
                        kind: .unreadableChild,
                        label: standardizedRoot.lastPathComponent,
                        reason: "Could not read root-level project files: \(error.localizedDescription)"
                    )
                )
            }
        }

        try Task.checkCancellation()
        songs.sort { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        skippedEntries.sort {
            let kindOrder = $0.kind.rawValue.localizedCaseInsensitiveCompare($1.kind.rawValue)
            if kindOrder != .orderedSame { return kindOrder == .orderedAscending }
            return $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }
        return ScanResult(
            songs: songs,
            skippedEntries: skippedEntries,
            unusableSongFolderIDs: unusableSongFolderIDs
        )
    }

    private func rootLevelSongs(from versions: [ProjectVersion]) -> [Song] {
        let grouped = Dictionary(grouping: versions, by: RootLevelSongIdentity.groupKey)
        return grouped.values.compactMap { versions in
            let sorted = versions.sorted { $0.modifiedAt > $1.modifiedAt }
            guard let latest = projectDetector.latestProject(from: sorted) else { return nil }
            let title = titleResolver.bestTitle(from: sorted)
                ?? (latest.fileName as NSString).deletingPathExtension
            return Song(
                folderPath: latest.filePath,
                originalFolderName: latest.fileName,
                displayTitle: title,
                projectVersions: sorted,
                previewCandidates: [],
                latestCPR: latest
            )
        }
    }

    /// `isComplete` is false when a subfolder could not be listed or a listed preview could not be opened: another
    /// scan of the same files could then find more.
    private func scanSongFolder(_ folder: URL) throws -> (song: Song, isComplete: Bool) {
        try Task.checkCancellation()
        let folderName = folder.lastPathComponent
        var warnings: [String] = []
        // The song base itself must never be followed through a symlink (including a swap
        // between the root enumeration and this walk). Verified once per folder here with one
        // `lstat` plus one `fstat` and no path resolution; the verified fd stays pinned for
        // this whole song and every later per-file `NoFollowPath` and the sidecar `openat`
        // walk from it with no path lookup of the base, so a swapped link or a swapped-in
        // real directory cannot redirect them. The archive root above may still be reached
        // through a link (`/Volumes`, aliases): `O_NOFOLLOW` only refuses the final
        // song-folder component. No `isReadableFile` follows the base path: the verified
        // `O_RDONLY` open already proved readability, and that check would follow a swap.
        let paths = EnumeratedPathResolver(folder: folder, fileManager: fileManager, baseKind: .songFolder)
        switch paths.songBaseValidity {
        case .leavesBase:
            throw ScanError.songBaseLeavesBase(folder.path)
        case .unavailable:
            throw ScanError.songBaseUnavailable(folder.path)
        case .valid:
            break
        }

        let walk = try walkSongFolder(folder, paths: paths)
        raceHooks.songWalked?(folder)
        let versions = walk.versions
        if versions.isEmpty {
            warnings.append("No project files (.cpr or .als) found")
        }

        // Previews open through the pinned song base. A `nil` from a file-level link
        // (e.g. an escaped mix) skips just that file, preserving the existing partial-song
        // behavior; a `nil` because the song base itself left (link or different real
        // directory, via the `dev`/`ino` compare) discards the whole song, so no dangling
        // inside paths that now resolve outside are returned and no swapped content is read.
        // Only refused files pay for the fresh base check.
        var previews: [(candidate: PreviewCandidate, facts: PreviewFilenameFacts)] = []
        for match in walk.previewMatches {
            if let candidate = previewDetector.namedCandidate(from: match, in: folder, baseDescriptor: paths.borrowedSongDescriptor) {
                previews.append(candidate)
            } else if paths.isSongBaseChanged() {
                throw ScanError.songBaseLeavesBase(folder.path)
            }
        }
        try Task.checkCancellation()
        // A swap after the walk (including via the `songWalked` hook) with no previews to fail
        // above is still refused here with one `O_NOFOLLOW` open plus the `dev`/`ino` compare
        // against the pinned open and no resolution. A mismatch discards the song; it never
        // falls back to `PathSafety`, which would resolve the swapped path inside.
        if paths.isSongBaseChanged() {
            throw ScanError.songBaseLeavesBase(folder.path)
        }
        let previewContext = PreviewRankingProjectContext.from(projectVersions: versions)
        let ranked = previewRanker.rank(previews, projectContext: previewContext)
        let mainPreviewID = previewRanker.mainPreviewID(from: ranked)
        let mainPreview = ranked.first

        let latest = projectDetector.latestProject(from: versions)

        let song = Song(
            folderPath: folder,
            originalFolderName: folderName,
            displayTitle: titleResolver.displayTitle(
                fromFolderName: folderName,
                mainPreview: mainPreview,
                projectVersions: versions
            ),
            projectVersions: versions,
            previewCandidates: ranked,
            scanWarnings: warnings,
            sidecarNotes: sidecarNotesReader.readNotes(in: folder, borrowing: paths.borrowedSongDescriptor),
            mainPreviewCandidateID: mainPreviewID,
            latestCPR: latest
        )
        return (song, walk.isComplete && previews.count == walk.previewMatches.count)
    }

    /// One recursive enumeration of a song folder feeding both `ProjectVersionDetector` and
    /// `PreviewCandidateDetector`, with the same results and failures as running their two
    /// walks back to back: project errors win, a preview error surfaces only after the project
    /// walk completes, a project entry leaving the song skips only project descendants, and no
    /// audio file is opened for its duration unless the whole walk succeeds.
    ///
    /// Symlink containment and canonical paths come from `EnumeratedPathResolver`: once per
    /// folder instead of a `stat` plus a full path resolution for every candidate file. The
    /// resolver already verified the song base itself (`O_NOFOLLOW|O_DIRECTORY` plus
    /// `dev`/`ino` against the pre-open `lstat`); a song folder swapped for an outside link
    /// between the root enumeration and this walk throws `.songBaseLeavesBase` without
    /// enumerating outside, and a swap found mid-walk discards the song the same way.
    private func walkSongFolder(
        _ folder: URL,
        paths: EnumeratedPathResolver
    ) throws -> (versions: [ProjectVersion], previewMatches: [PreviewCandidateDetector.Match], isComplete: Bool) {
        try Task.checkCancellation()
        switch paths.songBaseValidity {
        case .leavesBase:
            throw ScanError.songBaseLeavesBase(folder.path)
        case .unavailable:
            throw ScanError.songBaseUnavailable(folder.path)
        case .valid:
            break
        }
        // A folder that opens but cannot be listed (e.g. mode 0400) enumerates no entries and
        // reports why only here. Such a song is skipped, never shown as having no projects.
        // Errors on nested folders keep the existing behavior: that subtree is left out.
        let songBasePath = folder.standardizedFileURL.path
        var songBaseListingError: Error?
        var isComplete = true
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: EnumeratedPathResolver.prefetchedKeys,
            options: [.skipsHiddenFiles],
            errorHandler: { url, error in
                guard url.standardizedFileURL.path == songBasePath else {
                    isComplete = false
                    return true
                }
                songBaseListingError = error
                return false
            }
        ) else {
            throw ScanError.songBaseUnlistable(underlying: nil)
        }
        var versions: [ProjectVersion] = []
        var previewMatches: [PreviewCandidateDetector.Match] = []
        var previewError: Error?
        var projectSkippedPrefixes: [String] = []
        for case let fileURL as URL in enumerator {
            try Task.checkCancellation()
            let entry = paths.observe(fileURL, level: enumerator.level)
            raceHooks.entryListed?(fileURL)
            if paths.encounteredBaseSwap {
                throw ScanError.songBaseLeavesBase(folder.path)
            }
            if ProjectFileFormat(url: fileURL) != nil {
                let path = fileURL.path
                if projectSkippedPrefixes.contains(where: { path.hasPrefix($0) }) { continue }
                switch try projectDetector.walkStep(for: fileURL, in: folder, isContained: { paths.resolve(entry).isContained }) {
                case .version(let version): versions.append(version)
                case .leavesSong: projectSkippedPrefixes.append(path.hasSuffix("/") ? path : path + "/")
                case .notProject, .excludedByName, .notRegularFile: continue
                }
                if paths.encounteredBaseSwap {
                    throw ScanError.songBaseLeavesBase(folder.path)
                }
            } else if previewError == nil {
                do {
                    if let match = try previewDetector.match(fileURL, in: folder, resolve: { paths.resolve(entry, linkCheckDeferred: true) }) {
                        previewMatches.append(match)
                    }
                } catch {
                    previewError = error
                }
                if paths.encounteredBaseSwap {
                    throw ScanError.songBaseLeavesBase(folder.path)
                }
            }
        }
        if paths.encounteredBaseSwap {
            throw ScanError.songBaseLeavesBase(folder.path)
        }
        if let songBaseListingError {
            throw ScanError.songBaseUnlistable(underlying: songBaseListingError)
        }
        if let previewError { throw previewError }
        return (versions.sorted(by: ProjectVersionDetector.newestFirst), previewMatches, isComplete)
    }

    private enum ScanError: LocalizedError {
        /// The song folder itself is a symlink or was swapped for one (or another directory)
        /// between enumeration and use. Both scans leave the song out and report it; the
        /// incremental merge drops it via the recorded set.
        case songBaseLeavesBase(String)
        /// The song folder vanished or is not a directory. Both scans leave the song out
        /// (silent drop in incremental, unscannable report in full); the incremental merge
        /// drops it via the recorded set.
        case songBaseUnavailable(String)
        /// The song folder opened but its entries could not be listed, whatever the errno
        /// (permission EACCES/EPERM and transient EIO/ESTALE alike). Both scans leave the
        /// song out and report it as an unscannable folder rather than a song with no
        /// project files; the incremental merge drops it via the recorded set.
        case songBaseUnlistable(underlying: Error?)

        /// One rule, decided once: any failure at the song base itself leaves the song out
        /// of the catalog in both scans, and the incremental merge follows the recorded set.
        var isSongBaseFailure: Bool {
            switch self {
            case .songBaseLeavesBase, .songBaseUnavailable, .songBaseUnlistable:
                return true
            }
        }

        var errorDescription: String? {
            switch self {
            case .songBaseLeavesBase(let path):
                "Song folder is a symbolic link or was replaced: \(path)"
            case .songBaseUnavailable(let path):
                "Song folder vanished or is not a directory: \(path)"
            case .songBaseUnlistable(let underlying):
                // No path: the skipped entry's label names the folder, and the full and
                // incremental scans can reach it through differently spelled roots.
                underlying?.localizedDescription ?? "Song folder could not be listed"
            }
        }
    }
}

public enum ScanExclusionPolicy {
    private static let foldLocale = Locale(identifier: "en_US_POSIX")

    static func folded(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: foldLocale)
            .lowercased()
    }

    public static func terms(from settingsValue: String) -> [String] {
        settingsValue
            .split(separator: ",")
            .map { folded($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { !$0.isEmpty }
    }

    public static func shouldSkipFolder(named folderName: String, terms: [String]) -> Bool {
        guard !terms.isEmpty else { return false }
        let normalized = folded(folderName)
        return terms.contains {
            let term = folded($0)
            guard !term.isEmpty else { return false }
            return normalized.contains(term)
        }
    }
}

/// How many song folders a full scan may walk at once.
///
/// The limit is the smaller of two numbers: what the archive root's volume handles well, and the
/// caller's budget. A spinning or network disk turns parallel folder walks into seeks and round trips,
/// so its limit is low; the Mac's internal SSD takes the full budget. A scan someone waits for (started
/// by the user, or a first scan with an empty board) gets the interactive budget; a rescan behind cached
/// songs that are already on screen takes half of it.
public enum ScanWorkerBudget: Sendable, Equatable {
    case interactive
    case background

    public var maximumWorkers: Int {
        switch self {
        case .interactive: 8
        case .background: 4
        }
    }

    /// Network volumes: 2. Other external volumes (USB/Thunderbolt disks, often spinning): 4.
    /// Internal volumes: 8. Unknown: 4. Foundation cannot tell a spinning disk from an SSD, so
    /// external disks get the cautious limit.
    public static func volumeLimit(for root: URL) -> Int {
        let values = try? root.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsInternalKey])
        if values?.volumeIsLocal == false { return 2 }
        if values?.volumeIsInternal == true { return 8 }
        return 4
    }
}
