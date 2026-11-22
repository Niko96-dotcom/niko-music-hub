import Combine
import Foundation

/// One-click helper-tool "Set Up" state (STATE + ROUTING layer only; views come later).
///
/// Owned by the app composition (`AppComposition.helperSetup`) so installs continue
/// if the sheet closes. The sheet itself is owned by `HubShellSession.isSetupPresented`.
@MainActor
public final class HelperToolSetupModel: ObservableObject {
    public enum BundleState: Equatable {
        case checking
        case notInstalled
        case installed
        /// Every file is there, but `HelperToolHealth` found `tool` outdated or
        /// broken: installing the bundle again replaces it.
        case needsUpdate(tool: HelperTool, status: HelperToolStatus)
        /// A saved path in Settings → Helpers overrides the path the installer
        /// publishes to, and that saved copy is outdated or broken. Installing
        /// again would leave the same path selected, so the row is not installable.
        case blockedBySavedPath(tool: HelperTool, path: URL, status: HelperToolStatus)
        case installing(HelperInstallProgress)
        case failed(String)
    }

    public enum BulkAction: Equatable {
        case installAll
        case updateAll
    }

    private struct ToolHealthSnapshot: Equatable {
        let status: HelperToolStatus?
        let isProbing: Bool
    }

    @Published public private(set) var states: [HelperToolBundle: BundleState] = [
        .downloadAndConvert: .checking,
        .stemSeparation: .checking,
    ]
    /// Counts successful installs. Surfaces learn of an install through `HelperToolHealth`.
    @Published public private(set) var installGeneration: Int = 0

    private let locator: HelperToolLocator
    private let installer: HelperToolInstaller
    private let settingsProvider: @MainActor () -> HelperToolSettings
    private let jobStatusCenter: ShellJobStatusCenter?
    /// Told after every finished install, so every surface sees the new helpers.
    private let helperHealth: HelperToolHealth?
    /// Readable so a test can await a run it cancelled; only this model writes it.
    private(set) var installTask: Task<Void, Never>?
    /// Runs whose Task has not returned yet. A cancelled run still unwinds
    /// (staging removal, helper teardown), so quit waits for it (ADR-019).
    private var liveRunIDs: Set<UInt64> = []
    /// Identifies the run that owns `installTask`. A run cancelled by
    /// `cancelInstalls()` still finishes its Task later; without the check its
    /// completion would nil out the task of an install started after the cancel
    /// and let a second install run concurrently.
    private var installRunID: UInt64 = 0
    private var healthSubscription: AnyCancellable?
    /// Last health snapshot observed per bundle, so an unrelated probe cannot
    /// overwrite a genuine install failure on another bundle.
    private var lastHealthSnapshots: [HelperToolBundle: [ToolHealthSnapshot]] = [:]

    public init(
        locator: HelperToolLocator,
        installer: HelperToolInstaller,
        settingsProvider: @escaping @MainActor () -> HelperToolSettings,
        jobStatusCenter: ShellJobStatusCenter? = nil,
        helperHealth: HelperToolHealth? = nil
    ) {
        self.locator = locator
        self.installer = installer
        self.settingsProvider = settingsProvider
        self.jobStatusCenter = jobStatusCenter
        self.helperHealth = helperHealth
        // `@Published` emits before the owner stores the value; one main-queue
        // turn later `helperHealth` holds the committed statuses and probing set.
        healthSubscription = helperHealth.map { health in
            Publishers.Merge(
                health.$statuses.dropFirst().map { _ in () },
                health.$probing.dropFirst().map { _ in () }
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.refreshFromHealth() }
            }
        }
    }

    /// File checks plus the statuses `HelperToolHealth` already holds; probes
    /// nothing, so launch can call it. Bundles currently installing keep their progress.
    public func refresh() {
        refresh(settings: settingsProvider())
    }

    /// `refresh()` with helper settings the caller already holds, such as a
    /// settings repair's result.
    public func refresh(settings: HelperToolSettings) {
        for bundle in HelperToolBundle.allCases {
            lastHealthSnapshots[bundle] = healthSnapshot(for: bundle, settings: settings)
            if case .installing = states[bundle] { continue }
            states[bundle] = state(of: bundle, settings: settings)
        }
    }

    /// The Set Up sheet appeared: forces a fresh yt-dlp probe (and probes any
    /// saved custom override in Download & Convert) whenever Download & Convert
    /// resolves yt-dlp or a saved override on disk, showing `.checking` until
    /// those answers arrive. demucs-mlx is not probed here: its check can take
    /// up to 30 s.
    public func refreshAndCheckYtDlp() {
        let settings = settingsProvider()
        if case .installing = states[.downloadAndConvert] {
            // Keep install progress; do not start a competing probe mid-install.
        } else {
            let allPresent = HelperToolBundle.downloadAndConvert.tools.allSatisfy {
                locator.resolve($0, settings: settings) != nil
            }
            for tool in HelperToolBundle.downloadAndConvert.tools {
                let resolved = locator.resolve(tool, settings: settings)
                if isSavedPathOverride(tool: tool, resolved: resolved, settings: settings) {
                    helperHealth?.refresh(tool)
                } else if tool == .ytDlp, allPresent {
                    helperHealth?.refresh(.ytDlp)
                }
            }
        }
        refresh(settings: settings)
    }

    /// Updates rows from a `HelperToolHealth` change without letting an unrelated
    /// probe clear a genuine install failure on another bundle.
    private func refreshFromHealth() {
        let settings = settingsProvider()
        for bundle in HelperToolBundle.allCases {
            let snapshot = healthSnapshot(for: bundle, settings: settings)
            let previous = lastHealthSnapshots[bundle]
            lastHealthSnapshots[bundle] = snapshot
            if case .installing = states[bundle] { continue }
            let next = state(of: bundle, settings: settings)
            if case .failed = states[bundle] {
                guard snapshot != previous else { continue }
                switch next {
                case .installed, .blockedBySavedPath:
                    states[bundle] = next
                case .checking, .notInstalled, .needsUpdate, .installing, .failed:
                    continue
                }
            } else {
                states[bundle] = next
            }
        }
    }

    private func healthSnapshot(
        for bundle: HelperToolBundle,
        settings: HelperToolSettings
    ) -> [ToolHealthSnapshot] {
        bundle.tools.map { tool in
            let resolved = locator.resolve(tool, settings: settings)
            return ToolHealthSnapshot(
                status: helperHealth?.status(for: tool, matching: resolved),
                isProbing: helperHealth?.probing.contains(tool) == true
            )
        }
    }

    private func state(of bundle: HelperToolBundle, settings: HelperToolSettings) -> BundleState {
        var resolvedURLs: [HelperTool: URL] = [:]
        var hasMissing = false
        for tool in bundle.tools {
            if let resolved = locator.resolve(tool, settings: settings) {
                resolvedURLs[tool] = resolved
            } else {
                hasMissing = true
            }
        }
        // Check saved-path overrides before returning `.notInstalled` or `.needsUpdate`,
        // so a known bad custom path (or an active probe of one) is never masked by a
        // missing sibling or an outdated Homebrew yt-dlp.
        for tool in bundle.tools {
            guard let resolved = resolvedURLs[tool],
                  isSavedPathOverride(tool: tool, resolved: resolved, settings: settings),
                  let configured = tool.configuredURL(in: settings) else {
                continue
            }
            if helperHealth?.probing.contains(tool) == true {
                return .checking
            }
            if let status = helperHealth?.status(for: tool, matching: resolved),
               Self.needsReplacing(status) {
                return .blockedBySavedPath(tool: tool, path: configured, status: status)
            }
        }
        if hasMissing {
            return .notInstalled
        }
        if bundle.tools.contains(where: { helperHealth?.probing.contains($0) == true }) {
            return .checking
        }
        for tool in bundle.tools {
            let resolved = resolvedURLs[tool]
            guard let status = helperHealth?.status(for: tool, matching: resolved),
                  Self.needsReplacing(status) else {
                continue
            }
            return .needsUpdate(tool: tool, status: status)
        }
        return .installed
    }

    /// True when Settings → Helpers points `tool` at a different path than the
    /// exact managed executable the installer publishes to, and the locator
    /// actually selected that saved path.
    private func isSavedPathOverride(
        tool: HelperTool,
        resolved: URL?,
        settings: HelperToolSettings
    ) -> Bool {
        guard let configured = tool.configuredURL(in: settings),
              let resolved,
              resolved.standardizedFileURL == configured.standardizedFileURL else {
            return false
        }
        return configured.standardizedFileURL != locator.managedExecutableURL(for: tool).standardizedFileURL
    }

    private static func needsReplacing(_ status: HelperToolStatus) -> Bool {
        switch status {
        case .outdated, .broken: true
        case .ready, .missing: false
        }
    }

    /// One install runs at a time; the sheet disables its buttons meanwhile, so a
    /// second request while one is running is ignored rather than queued. Blocked
    /// saved-path rows cannot be fixed by installing and are ignored.
    public func install(_ bundle: HelperToolBundle) {
        guard installTask == nil else { return }
        if case .blockedBySavedPath = states[bundle] { return }
        states[bundle] = .installing(HelperInstallProgress(phase: "Starting", fractionCompleted: nil))
        let runID = beginInstallRun()
        registerRunForQuit(runID)
        installTask = Task { [weak self] in
            await self?.performInstall(bundle, runID: runID)
            self?.finishInstallRun(runID)
        }
    }

    /// Installs every bundle whose state is `.notInstalled`, `.needsUpdate` or `.failed`,
    /// sequentially, Download & Convert first, in ONE Task.
    public func installMissing() {
        guard installTask == nil, hasActionableBundles else { return }
        let runID = beginInstallRun()
        registerRunForQuit(runID)
        installTask = Task { [weak self] in
            await self?.performInstallMissing(runID: runID)
            self?.finishInstallRun(runID)
        }
    }

    /// The cancelled run keeps its id until a new install starts, so its own
    /// cancellation reset (row back to Not Installed) still lands when nothing
    /// replaced it, while a run started after the cancel is left alone.
    public func cancelInstalls() {
        installTask?.cancel()
        installTask = nil
    }

    private func beginInstallRun() -> UInt64 {
        installRunID &+= 1
        return installRunID
    }

    private func finishInstallRun(_ runID: UInt64) {
        liveRunIDs.remove(runID)
        if liveRunIDs.isEmpty {
            jobStatusCenter?.setExtraJob(sourceID: ShellJobExtraSourceID.helperInstall, status: nil)
        }
        guard installRunID == runID else { return }
        installTask = nil
    }

    /// An install counts at quit until its Task returns; its progress is shown
    /// in Set Up, so it registers unlisted. Quit's cancel is `cancelInstalls()`.
    private func registerRunForQuit(_ runID: UInt64) {
        liveRunIDs.insert(runID)
        jobStatusCenter?.setExtraJob(
            sourceID: ShellJobExtraSourceID.helperInstall,
            status: ShellJobStatus(
                id: ShellJobExtraSourceID.helperInstall.rawValue,
                title: ShellJobStatusCopy.installingHelperTools,
                listed: false
            ),
            cancel: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.cancelInstalls()
                }
            }
        )
    }

    public var isInstalling: Bool {
        states.values.contains {
            if case .installing = $0 { return true }
            return false
        }
    }

    public var allInstalled: Bool {
        HelperToolBundle.allCases.allSatisfy { states[$0] == .installed }
    }

    private var actionableStates: [BundleState] {
        HelperToolBundle.allCases.compactMap { states[$0] }.filter {
            switch $0 {
            case .notInstalled, .failed, .needsUpdate: true
            case .checking, .installed, .installing, .blockedBySavedPath: false
            }
        }
    }

    public var hasActionableBundles: Bool {
        !actionableStates.isEmpty
    }

    /// Offered in the sheet footer only when more than one bundle can be
    /// installed or updated at once; for a single row, the row's own button suffices.
    public var bulkAction: BulkAction? {
        let actionable = actionableStates
        guard actionable.count >= 2 else { return nil }
        let allUpdates = actionable.allSatisfy {
            if case .needsUpdate = $0 { return true }
            return false
        }
        return allUpdates ? .updateAll : .installAll
    }

    private func performInstallMissing(runID: UInt64) async {
        // Snapshot actionable bundles (and whether each is a requested retry of a
        // `.failed` state) up front so an in-flight probe or health refresh during an
        // earlier bundle's install never causes a later bundle to be skipped.
        let planned: [(bundle: HelperToolBundle, retryFailed: Bool)] = [
            HelperToolBundle.downloadAndConvert,
            HelperToolBundle.stemSeparation,
        ].compactMap { bundle in
            switch states[bundle] ?? .checking {
            case .failed: (bundle, true)
            case .notInstalled, .needsUpdate: (bundle, false)
            case .checking, .installed, .installing, .blockedBySavedPath: nil
            }
        }
        for entry in planned {
            if Task.isCancelled { break }
            let bundle = entry.bundle
            if let helperHealth,
               bundle.tools.contains(where: { helperHealth.probing.contains($0) }) {
                do {
                    try await helperHealth.waitForProbes(of: bundle.tools)
                } catch is CancellationError {
                    break
                } catch {
                    break
                }
            }
            if Task.isCancelled { break }
            let settings = settingsProvider()
            let current = state(of: bundle, settings: settings)
            if entry.retryFailed {
                if case .blockedBySavedPath = current {
                    states[bundle] = current
                    continue
                }
                await performInstall(bundle, runID: runID)
                continue
            }
            switch current {
            case .notInstalled, .failed, .needsUpdate:
                break
            case .checking, .installed, .installing, .blockedBySavedPath:
                states[bundle] = current
                continue
            }
            await performInstall(bundle, runID: runID)
        }
    }

    private func performInstall(_ bundle: HelperToolBundle, runID: UInt64) async {
        if case .installing = states[bundle] {
            // Already tracked (set synchronously by install(_:)).
        } else {
            states[bundle] = .installing(HelperInstallProgress(phase: "Starting", fractionCompleted: nil))
        }
        do {
            // Resolve any unprobed saved-path overrides before downloading so a
            // broken custom path blocks cleanly without wasting a download.
            if let blocker = try await detectSavedPathBlockerBeforeInstall(bundle) {
                try Task.checkCancellation()
                guard installRunID == runID else { return }
                let updatedSettings = settingsProvider()
                lastHealthSnapshots[bundle] = healthSnapshot(for: bundle, settings: updatedSettings)
                states[bundle] = blocker
                return
            }
            try Task.checkCancellation()
            try await installer.install(bundle) { [weak self] value in
                Task { @MainActor [weak self] in
                    // Progress hops can land after the install finished; never
                    // turn a finished or failed row back into "installing".
                    guard let self, case .installing = self.states[bundle] else { return }
                    self.states[bundle] = .installing(value)
                }
            }
            try Task.checkCancellation()
            let settings = settingsProvider()
            let toolsToVerify = toolsToVerifyAfterInstall(bundle, settings: settings)
            if let helperHealth {
                // Starts one fresh probe per affected helper in this bundle (no
                // duplicates, and without triggering unrelated bundle probes) and
                // waits until every tool in `toolsToVerify` has settled.
                try await helperHealth.helpersChanged(for: bundle, rechecking: toolsToVerify)
            }
            try Task.checkCancellation()
            // A run cancelled and replaced meanwhile leaves the row and generation alone.
            guard installRunID == runID else { return }
            installGeneration += 1
            let updatedSettings = settingsProvider()
            lastHealthSnapshots[bundle] = healthSnapshot(for: bundle, settings: updatedSettings)
            states[bundle] = state(of: bundle, settings: updatedSettings)
        } catch is CancellationError {
            // A run cancelled and replaced by a newer install must not reset the
            // row the newer run is now driving.
            guard installRunID == runID else { return }
            let updatedSettings = settingsProvider()
            lastHealthSnapshots[bundle] = healthSnapshot(for: bundle, settings: updatedSettings)
            states[bundle] = state(of: bundle, settings: updatedSettings)
        } catch {
            guard installRunID == runID else { return }
            states[bundle] = .failed(error.localizedDescription)
        }
    }

    /// Loops until every currently selected non-managed override in `bundle` has
    /// a fresh settled status matching its resolved path (recomputing active
    /// overrides after each wait in case settings changed mid-probe), returning
    /// `.blockedBySavedPath` if any override is outdated or broken.
    private func detectSavedPathBlockerBeforeInstall(_ bundle: HelperToolBundle) async throws -> BundleState? {
        guard let helperHealth else { return nil }
        while true {
            try Task.checkCancellation()
            let settings = settingsProvider()
            let overrides = bundle.tools.filter { tool in
                let resolved = locator.resolve(tool, settings: settings)
                return isSavedPathOverride(tool: tool, resolved: resolved, settings: settings)
            }
            guard !overrides.isEmpty else { return nil }
            for tool in overrides {
                guard !helperHealth.probing.contains(tool),
                      let resolved = locator.resolve(tool, settings: settings),
                      let configured = tool.configuredURL(in: settings),
                      let status = helperHealth.status(for: tool, matching: resolved),
                      Self.needsReplacing(status) else {
                    continue
                }
                return .blockedBySavedPath(tool: tool, path: configured, status: status)
            }
            let needsProbe = overrides.filter { tool in
                let resolved = locator.resolve(tool, settings: settings)
                return helperHealth.status(for: tool, matching: resolved) == nil
            }
            if !needsProbe.isEmpty {
                try await helperHealth.helpersChanged(for: bundle, rechecking: overrides)
                continue
            }
            let activeProbes = overrides.filter { helperHealth.probing.contains($0) }
            if !activeProbes.isEmpty {
                try await helperHealth.waitForProbes(of: activeProbes)
                continue
            }
            return nil
        }
    }

    /// Helpers to await after installing `bundle`: always yt-dlp for Download &
    /// Convert, any helper in the bundle whose previous status needed replacing,
    /// and any non-managed saved override in Download & Convert.
    private func toolsToVerifyAfterInstall(
        _ bundle: HelperToolBundle,
        settings: HelperToolSettings
    ) -> [HelperTool] {
        guard let helperHealth else { return [] }
        return bundle.tools.filter { tool in
            if tool == .ytDlp { return true }
            if let status = helperHealth.statuses[tool], Self.needsReplacing(status) { return true }
            if bundle == .downloadAndConvert {
                let resolved = locator.resolve(tool, settings: settings)
                if isSavedPathOverride(tool: tool, resolved: resolved, settings: settings) {
                    return true
                }
            }
            return false
        }
    }
}
