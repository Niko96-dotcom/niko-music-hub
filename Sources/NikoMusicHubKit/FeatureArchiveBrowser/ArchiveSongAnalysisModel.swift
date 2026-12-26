import Combine
import Foundation
import NikoMusicCore

/// What the archive learns about a song beyond the scan: the tempo and key of its
/// main preview and the plug-ins of its latest project. Owns the two result
/// caches, the two loads (tempo and key, and plug-ins), and the rules that keep the caches true to the
/// catalog:
///
/// - A result lands only while its song is still the selected one (and, for
///   tempo and key, while the selected song still has the same main preview).
/// - Tempo and key are cached by main preview (`song id|preview id`), plug-ins by the
///   latest project's path, so a changed preview or project drops its entry. The project
///   is also a witness for tempo and key, so its change drops them too.
/// - "Not sure" is a result and is cached like any other. A file that could not be read is tried again.
/// - A mixdown that is only in the cloud is not read, which would download it. The load waits while its song
///   stays selected and runs once the file is on this Mac, for example after its preview was played.
/// - A catalog change looks only at the changed and removed songs, never the
///   whole catalog.
///
/// `ArchiveLibraryStore` holds it; the song detail observes it and reads
/// the results through `mixdownAnalysis(for:)` and `pluginSummary(for:)`.
@MainActor
final class ArchiveSongAnalysisModel: ObservableObject {
    typealias MixdownAnalyzer = @Sendable (_ mixdown: URL, _ project: URL?) async -> MixdownAnalysis?

    @Published private(set) var mixdownAnalysisByCacheKey: [String: MixdownAnalysis] = [:]
    @Published private(set) var cprPluginSummaryByCPRPath: [String: CPRPluginSummary] = [:]

    /// The running tempo and key analysis. Readable so a test can await a cancelled analysis to its end.
    private(set) var mixdownTask: Task<Void, Never>?
    private var pluginTask: Task<Void, Never>?
    /// Whether the optional `cubase-project-plugins` is on the PATH: looked up once per launch, so a
    /// Mac without it starts no process per project. `nil` until a look-up has finished.
    private var pluginToolIsInstalled: Bool?
    private let mixdownAnalyzer: MixdownAnalyzer
    private let waitUntilLocal: @Sendable (URL) async -> Bool
    private let processRunner: any ExternalProcessRunning
    /// The song the person has selected now. A result for any other song is dropped.
    private let selectedSong: @MainActor () -> Song?

    init(
        processRunner: any ExternalProcessRunning,
        mixdownAnalyzer: @escaping MixdownAnalyzer = { MixdownAnalysis(mixdown: $0, project: $1) },
        waitUntilLocal: @escaping @Sendable (URL) async -> Bool = { await CloudOnlyFile.waitUntilLocal($0) },
        selectedSong: @escaping @MainActor () -> Song?
    ) {
        self.processRunner = processRunner
        self.mixdownAnalyzer = mixdownAnalyzer
        self.waitUntilLocal = waitUntilLocal
        self.selectedSong = selectedSong
    }

    // MARK: - Reads

    func mixdownAnalysis(for song: Song) -> MixdownAnalysis? {
        Self.mixdownCacheKey(for: song).flatMap { mixdownAnalysisByCacheKey[$0] }
    }

    func pluginSummary(for song: Song) -> CPRPluginSummary? {
        guard let cpr = song.effectiveLatestCPR else { return nil }
        return cprPluginSummaryByCPRPath[cpr.filePath.standardizedFileURL.path]
    }

    /// Tempo and key belong to the active preview file, not just song folder id.
    static func mixdownCacheKey(for song: Song) -> String? {
        guard let previewID = song.mainPreviewCandidateID else { return nil }
        return "\(song.id)|\(previewID)"
    }

    // MARK: - Loads

    func refreshMixdown(for song: Song) {
        cancelMixdown()
        guard let cacheKey = Self.mixdownCacheKey(for: song), mixdownAnalysisByCacheKey[cacheKey] == nil,
              let mixdown = song.previewCandidates.first(where: { $0.id == song.mainPreviewCandidateID })?.filePath
        else { return }
        let songID = song.id
        let project = song.effectiveLatestCPR?.filePath
        let mixdownAnalyzer = mixdownAnalyzer
        let waitUntilLocal = waitUntilLocal
        // It reads the whole file: never ahead of the preview that the same selection may start.
        mixdownTask = Task(priority: .utility) { [weak self] in
            guard await waitUntilLocal(mixdown) else { return }
            let analysis = await mixdownAnalyzer(mixdown, project)
            guard let analysis, !Task.isCancelled, let self, let current = self.selectedSong(),
                  current.id == songID,
                  Self.mixdownCacheKey(for: current) == cacheKey else { return }
            self.storeMixdownAnalysis(analysis, cacheKey: cacheKey)
        }
    }

    func refreshPluginSummary(for song: Song) {
        cancelPluginSummary()
        guard let cpr = song.effectiveLatestCPR else { return }
        let path = cpr.filePath.standardizedFileURL.path
        guard cprPluginSummaryByCPRPath[path] == nil else { return }
        let songID = song.id
        let processRunner = processRunner
        pluginTask = Task { [weak self] in
            let summary = await CPRPluginSummaryService.loadPlugins(
                cprURL: cpr.filePath,
                subprocessRunner: { [weak self] cprURL in
                    guard await self?.shouldRunPluginTool() == true else { return nil }
                    do {
                        let result = try await processRunner.run(
                            ExternalProcessRequest(
                                executableURL: URL(fileURLWithPath: "/usr/bin/env"),
                                arguments: ["cubase-project-plugins", cprURL.path],
                                timeoutSeconds: 5
                            )
                        )
                        guard result.exitCode == 0 else { return nil }
                        return CPRPluginSummaryService.parsePluginListOutput(result.standardOutput)
                    } catch {
                        return nil
                    }
                }
            )
            guard !Task.isCancelled, let self, self.selectedSong()?.id == songID else { return }
            self.storePluginSummary(summary, forCPRPath: path)
        }
    }

    /// A look-up that did not finish (cancelled, timed out, killed) answers yes and is not kept: the tool's
    /// own start then decides.
    private func shouldRunPluginTool() async -> Bool {
        if let pluginToolIsInstalled { return pluginToolIsInstalled }
        let lookUp = ExternalProcessRequest(
            executableURL: URL(fileURLWithPath: "/usr/bin/which"),
            arguments: ["cubase-project-plugins"],
            timeoutSeconds: 5
        )
        guard let result = try? await processRunner.run(lookUp), case .exited = result.termination else { return true }
        let isInstalled = result.exitCode == 0
        pluginToolIsInstalled = isInstalled
        return isInstalled
    }

    /// The write path of a finished tempo and key load.
    func storeMixdownAnalysis(_ analysis: MixdownAnalysis, cacheKey: String) {
        mixdownAnalysisByCacheKey[cacheKey] = analysis
    }

    /// The write path of a finished plug-in load.
    func storePluginSummary(_ summary: CPRPluginSummary, forCPRPath path: String) {
        cprPluginSummaryByCPRPath[path] = summary
    }

    // MARK: - Invalidation

    func invalidateMixdown(for songID: String) {
        cancelMixdown()
        mixdownAnalysisByCacheKey = mixdownAnalysisByCacheKey.filter { !$0.key.hasPrefix("\(songID)|") }
    }

    func invalidatePluginSummary(forCPRPath path: String) {
        cancelPluginSummary()
        cprPluginSummaryByCPRPath.removeValue(forKey: path)
    }

    /// A root change: both loads stop. The catalog's `.clear` edit that follows
    /// drops every cached result through `follow(_:remainingSongIDs:pluginsSectionExpanded:)`.
    func clearForRootChange() {
        cancelMixdown()
        cancelPluginSummary()
    }

    private func cancelMixdown() {
        mixdownTask?.cancel()
        mixdownTask = nil
    }

    private func cancelPluginSummary() {
        pluginTask?.cancel()
        pluginTask = nil
    }

    /// The caches follow a catalog change. A changed main preview or project drops the
    /// song's tempo and key, a changed project its plug-in summary, and removed songs
    /// leave both caches. Only the changed and removed songs are looked at,
    /// never the whole catalog. A song new to the catalog has no cache entry yet
    /// (and is not in `change.changed`): the first load does no per-song work.
    /// `remainingSongIDs` is read only when songs were removed.
    func follow(
        _ change: SongCatalogChange,
        remainingSongIDs: () -> Set<String>,
        pluginsSectionExpanded: Bool
    ) {
        let selected = selectedSong()
        var invalidatedSelectedSongAnalysis = false
        var didInvalidatePluginSummary = false
        for entry in change.changed {
            let held = entry.before
            let song = entry.after
            let previewIDChanged = held.mainPreviewCandidateID != song.mainPreviewCandidateID
            let previewModifiedAtChanged = Self.mainPreviewModifiedAt(for: held) != Self.mainPreviewModifiedAt(for: song)
            let currentProject = Self.effectiveCPRIdentity(for: song)
            let previousProject = Self.effectiveCPRIdentity(for: held)
            let projectChanged = currentProject?.path != previousProject?.path || currentProject?.modifiedAt != previousProject?.modifiedAt
            if previewIDChanged || previewModifiedAtChanged || projectChanged {
                invalidateMixdown(for: song.id)
                if selected?.id == song.id {
                    invalidatedSelectedSongAnalysis = true
                }
            }
            if let currentCPR = currentProject, let previousCPR = previousProject,
               previousCPR.path != currentCPR.path || previousCPR.modifiedAt != currentCPR.modifiedAt {
                invalidatePluginSummary(forCPRPath: previousCPR.path)
                didInvalidatePluginSummary = true
                if previousCPR.path != currentCPR.path {
                    invalidatePluginSummary(forCPRPath: currentCPR.path)
                }
            }
        }
        if invalidatedSelectedSongAnalysis, let selected = selectedSong() {
            refreshMixdown(for: selected)
        }
        // Plug-in summaries share one load task: invalidating ANY changed project
        // cancels a pending selected load too, which would otherwise leave an
        // expanded plugins section on "Loading plugin list..." with no new
        // refresh. Restart the selected summary when needed after
        // invalidations. `refresh` is a no-op for a cached summary or a song
        // without a project, so cache hits are preserved and unrelated changes do
        // no extra work (gated on an actual invalidation).
        if didInvalidatePluginSummary, pluginsSectionExpanded, let selected = selectedSong() {
            refreshPluginSummary(for: selected)
        }
        if !change.removed.isEmpty {
            let remaining = remainingSongIDs()
            let isRemaining: (String) -> Bool = { key in
                remaining.contains(where: { key.hasPrefix("\($0)|") })
            }
            mixdownAnalysisByCacheKey = mixdownAnalysisByCacheKey.filter { isRemaining($0.key) }
            prunePluginSummaries(of: change.removed, catalogIsEmpty: remaining.isEmpty)
        }
    }

    /// Drops the plug-in summaries of removed songs, in one write. With no song
    /// left (a root change) every summary goes without resolving a path per song.
    private func prunePluginSummaries(of removed: [Song], catalogIsEmpty: Bool) {
        guard !cprPluginSummaryByCPRPath.isEmpty else { return }
        let kept: [String: CPRPluginSummary]
        if catalogIsEmpty {
            kept = [:]
        } else {
            let removedPaths = Set(removed.compactMap { Self.effectiveCPRIdentity(for: $0)?.path })
            kept = cprPluginSummaryByCPRPath.filter { !removedPaths.contains($0.key) }
        }
        if kept.count != cprPluginSummaryByCPRPath.count {
            cprPluginSummaryByCPRPath = kept
        }
    }

    private static func mainPreviewModifiedAt(for song: Song) -> Date? {
        guard let previewID = song.mainPreviewCandidateID,
              let candidate = song.previewCandidates.first(where: { $0.id == previewID }) else { return nil }
        return candidate.modifiedAt
    }

    private static func effectiveCPRIdentity(for song: Song) -> (path: String, modifiedAt: Date)? {
        guard let cpr = song.effectiveLatestCPR else { return nil }
        return (cpr.filePath.standardizedFileURL.path, cpr.modifiedAt)
    }
}

/// The song page's words. A line that is `nil` is not shown.
extension MixdownAnalysis {
    var tempoLabel: String? {
        tempo.map { "\(String(format: "%g", ($0.value * 10).rounded() / 10)) BPM" + ($0.isConfirmedByProject ? "" : " (estimated)") }
    }

    var keyLabel: String? {
        key.map { $0.value.name + ($0.isConfirmedByProject ? "" : " (estimated)") }
    }
}
