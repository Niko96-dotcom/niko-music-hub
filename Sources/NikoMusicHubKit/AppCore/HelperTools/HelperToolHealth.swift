import Combine
import Foundation

/// What each helper can do now, for every tool and the shell. One instance per
/// app (`AppComposition`), carried by `ToolContext.helperHealth`.
///
/// A helper is probed the first time a surface asks for it (`check`), never at
/// launch: demucs-mlx can take up to 30 s to answer. After that it is probed
/// again when its saved path changes (followed through `appSettings`) and when
/// an install finishes (`helpersChanged()`, called by the Set Up model). A
/// status stays as it was until the new probe answers, so surfaces do not
/// flash back to "checking".
///
/// Main thread only, like `AppSettingsObserver`: the mutating calls are
/// `@MainActor`, and the init is plain so `ToolContext` can build its default.
public final class HelperToolHealth: ObservableObject, @unchecked Sendable {
    /// The last answer per helper; no entry until a surface asked for it.
    @Published public private(set) var statuses: [HelperTool: HelperToolStatus] = [:]
    /// Helpers whose latest probe is still running. Publishes on every start and
    /// completion even when the status value does not change.
    @Published public private(set) var probing: Set<HelperTool> = []
    /// Run-time gates (a download, the Converter's FFmpeg fallback) probe again
    /// with it, so they never act on an old status. A download start goes through
    /// `checkForRun`, which also keeps the answer.
    public let probe: HelperToolProbe
    public var locator: HelperToolLocator { probe.locator }

    private let appSettings: AppSettingsObserver
    /// Helpers some surface asked for; only these are probed again after a change.
    private var askedFor: Set<HelperTool> = []
    /// The standardized executable URL that produced `statuses[tool]`.
    private var probedPaths: [HelperTool: URL?] = [:]
    /// Bumped per probe start, so an older probe that answers late is dropped.
    private var probeGenerations: [HelperTool: UInt64] = [:]
    private var running: [HelperTool: Task<HelperToolStatus, Never>] = [:]
    private var helperSettingsSubscription: AnyCancellable?

    public init(probe: HelperToolProbe, appSettings: AppSettingsObserver) {
        self.probe = probe
        self.appSettings = appSettings
        // `@Published` emits before the observer stores the value; one main-queue
        // turn later `appSettings.settings` holds the new paths the probe reads.
        helperSettingsSubscription = appSettings.$settings
            .map(\.helperTools)
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.helpersChanged() }
            }
    }

    /// Returns the last committed status for `tool` only when it came from the
    /// same resolved executable URL, so an old path's status is never attributed
    /// to a newly selected binary.
    @MainActor
    public func status(for tool: HelperTool, matching resolvedURL: URL?) -> HelperToolStatus? {
        guard let status = statuses[tool] else { return nil }
        guard let recorded = probedPaths[tool] else { return nil }
        guard recorded?.standardizedFileURL == resolvedURL?.standardizedFileURL else { return nil }
        return status
    }

    /// Probes `tool` unless an answer exists or a probe is running. Surfaces
    /// call it when they appear; the answer arrives through `statuses`.
    @MainActor
    public func check(_ tool: HelperTool) {
        askedFor.insert(tool)
        guard statuses[tool] == nil, running[tool] == nil else { return }
        startProbe(tool)
    }

    /// Starts a fresh probe for `tool` without waiting for it (for example when
    /// Set Up opens and needs a current yt-dlp check regardless of any cached answer).
    @MainActor
    public func refresh(_ tool: HelperTool) {
        askedFor.insert(tool)
        startProbe(tool)
    }

    /// Probes `tool` now and waits until the latest probe for `tool` has finished
    /// (including any superseding probe started while waiting).
    @MainActor
    @discardableResult
    public func recheck(_ tool: HelperTool) async -> HelperToolStatus {
        askedFor.insert(tool)
        startProbe(tool)
        while let task = running[tool] {
            _ = await task.value
            if Task.isCancelled { break }
        }
        return statuses[tool] ?? .missing
    }

    /// The check of a run-time gate that is about to start `tool`: always a fresh probe with the caller's
    /// `settings`. It runs in the caller's task, so cancelling the caller ends the helper process too. The answer
    /// becomes the last status, unless the caller was cancelled or a probe that started later owns it.
    @MainActor
    public func checkForRun(_ tool: HelperTool, settings: HelperToolSettings) async -> HelperToolStatus {
        askedFor.insert(tool)
        let generation = probeGenerations[tool]
        let (status, resolvedPath) = await probe.statusWithResolvedURL(of: tool, settings: settings)
        if !Task.isCancelled, probeGenerations[tool] == generation, running[tool] == nil {
            commit(status, of: tool, resolvedPath: resolvedPath)
        }
        return status
    }

    /// Helpers changed on disk or in settings: probe again every helper a
    /// surface asked for.
    @MainActor
    public func helpersChanged() {
        for tool in askedFor {
            startProbe(tool)
        }
    }

    /// Starts one fresh probe per affected helper (every previously asked-for
    /// helper — scoped to `bundle` when provided — plus `tools`, with no duplicates)
    /// and waits until NO tool in `tools` has an active probe remaining. Cancels
    /// every active probe in `tools` and throws `CancellationError` if the caller
    /// is cancelled.
    @MainActor
    public func helpersChanged(
        for bundle: HelperToolBundle? = nil,
        rechecking tools: [HelperTool]
    ) async throws {
        try Task.checkCancellation()
        for tool in tools {
            askedFor.insert(tool)
        }
        let targets: Set<HelperTool> = if let bundle {
            askedFor.intersection(bundle.tools).union(tools)
        } else {
            askedFor
        }
        for tool in targets {
            startProbe(tool)
        }
        try await waitForProbes(of: tools)
    }

    /// Waits until every tool in `tools` has no active probe running (re-checking
    /// all tools if another probe started while waiting). On caller cancellation,
    /// cancels all active probes in `tools` (including any replacement started
    /// while suspended) and throws `CancellationError`.
    @MainActor
    public func waitForProbes(of tools: [HelperTool]) async throws {
        while let nextTool = tools.first(where: { running[$0] != nil }) {
            if Task.isCancelled {
                cancelActiveProbes(of: tools)
                throw CancellationError()
            }
            let activeTasks = tools.compactMap { running[$0] }
            guard let task = running[nextTool] else { continue }
            await withTaskCancellationHandler {
                _ = await task.value
            } onCancel: {
                for active in activeTasks {
                    active.cancel()
                }
            }
            if Task.isCancelled {
                cancelActiveProbes(of: tools)
                throw CancellationError()
            }
        }
    }

    @MainActor
    private func cancelActiveProbes(of tools: [HelperTool]) {
        for tool in tools {
            running[tool]?.cancel()
        }
    }

    @MainActor
    @discardableResult
    private func startProbe(_ tool: HelperTool) -> Task<HelperToolStatus, Never> {
        running[tool]?.cancel()
        let generation = (probeGenerations[tool] ?? 0) &+ 1
        probeGenerations[tool] = generation
        probing.insert(tool)
        let probe = probe
        let settings = appSettings.settings.helperTools
        let task = Task { @MainActor [weak self] in
            let (status, resolvedPath) = await probe.statusWithResolvedURL(of: tool, settings: settings)
            let cancelled = Task.isCancelled
            self?.finishProbe(
                tool,
                status: status,
                resolvedPath: resolvedPath,
                generation: generation,
                wasCancelled: cancelled
            )
            return status
        }
        running[tool] = task
        return task
    }

    @MainActor
    private func finishProbe(
        _ tool: HelperTool,
        status: HelperToolStatus,
        resolvedPath: URL?,
        generation: UInt64,
        wasCancelled: Bool
    ) {
        guard probeGenerations[tool] == generation else { return }
        running[tool] = nil
        probing.remove(tool)
        guard !wasCancelled else { return }
        commit(status, of: tool, resolvedPath: resolvedPath)
    }

    @MainActor
    private func commit(_ status: HelperToolStatus, of tool: HelperTool, resolvedPath: URL?) {
        probedPaths[tool] = resolvedPath
        if statuses[tool] != status {
            statuses[tool] = status
        }
    }
}
