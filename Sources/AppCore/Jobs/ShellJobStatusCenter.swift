import Combine
import Foundation

/// Merges `JobRunner` snapshots with converter / archive extra sources for the shell jobs row,
/// and is the one registry of work quit must not cut off silently (ADR-019).
///
/// `@unchecked`: `jobs` changes only on the main thread (`publish`); the other `var`s are read and written only under `lock`, and `observeTask` only in `init` and `deinit`.
public final class ShellJobStatusCenter: ObservableObject, @unchecked Sendable {
    @Published public private(set) var jobs: [ShellJobStatus] = []

    public var compactCopy: String {
        switch jobs.count {
        case 0:
            return ""
        case 1:
            return jobs[0].displayLine
        default:
            return ShellJobStatusCopy.multipleJobsTitle(count: jobs.count)
        }
    }

    private let jobRunner: any JobRunning
    private let lock = NSLock()
    private var runnerJobs: [ShellJobStatus] = []
    private var extraJobs: [String: ShellJobStatus] = [:]
    private var extraCancels: [String: @Sendable () -> Void] = [:]
    private var extraQuitCancels: [String: @Sendable () -> Void] = [:]
    private var observeTask: Task<Void, Never>?

    /// Sends the source whose entry was added, changed or removed, on the thread that changed it. `jobs`
    /// publishes listed rows only, so a view that follows an unlisted entry (the Settings recovery buttons)
    /// subscribes here and reads `hasExtraJob(_:)`.
    public let extraJobChanges = PassthroughSubject<ShellJobExtraSourceID, Never>()

    public init(jobRunner: any JobRunning) {
        self.jobRunner = jobRunner
        observeTask = Task { [weak self] in
            for await snapshot in jobRunner.allUpdates() {
                self?.applyRunnerSnapshot(snapshot)
            }
        }
    }

    deinit {
        observeTask?.cancel()
    }

    /// `quitCancel` replaces `cancel` when quit stops the work (ADR-019); pass it
    /// when the jobs-strip cancel only asks for confirmation.
    public func setExtraJob(
        sourceID: ShellJobExtraSourceID,
        status: ShellJobStatus?,
        cancel: (@Sendable () -> Void)? = nil,
        quitCancel: (@Sendable () -> Void)? = nil
    ) {
        let source = sourceID
        let sourceID = sourceID.rawValue
        lock.withLock {
            if let status {
                extraJobs[sourceID] = status
                if let cancel {
                    extraCancels[sourceID] = cancel
                }
                if let quitCancel {
                    extraQuitCancels[sourceID] = quitCancel
                }
            } else {
                extraJobs.removeValue(forKey: sourceID)
                extraCancels.removeValue(forKey: sourceID)
                extraQuitCancels.removeValue(forKey: sourceID)
            }
        }
        republish()
        extraJobChanges.send(source)
    }

    /// Whether `sourceID` has an entry now.
    public func hasExtraJob(_ sourceID: ShellJobExtraSourceID) -> Bool {
        lock.withLock { extraJobs[sourceID.rawValue] != nil }
    }

    /// Registers `status` for `sourceID` only while that source has no entry, and says whether it did.
    /// The entry is then the one guard against a second run of the same work: a view's own state
    /// cannot be that guard, because SwiftUI may rebuild the view while the first run goes on.
    /// The work registers no cancel; quit waits for it (ADR-019). Remove the entry with
    /// `setExtraJob(sourceID:status: nil)` once the work has ended.
    public func claimExtraJob(sourceID: ShellJobExtraSourceID, status: ShellJobStatus) -> Bool {
        let claimed = lock.withLock { () -> Bool in
            guard extraJobs[sourceID.rawValue] == nil else { return false }
            extraJobs[sourceID.rawValue] = status
            return true
        }
        if claimed {
            republish()
            extraJobChanges.send(sourceID)
        }
        return claimed
    }

    public func cancel(id: String) {
        let extra: (@Sendable () -> Void)? = lock.withLock {
            extraCancels[id]
        }
        if let extra {
            extra()
            return
        }
        if let uuid = UUID(uuidString: id) {
            jobRunner.cancelJob(id: uuid)
        }
    }

    /// Cancels each job through its cancel action, or as a runner job.
    public func cancel(_ jobs: [ShellJobStatus]) {
        for job in jobs {
            cancel(id: job.cancelActionID ?? job.id)
        }
    }

    // MARK: - Quit (ADR-019)

    /// Work quit must not cut off silently: every unfinished runner job plus the
    /// extra sources that block quit. Read under the locks, not from `jobs`,
    /// which a background update publishes one main-queue hop later.
    /// A runner job always stops; an extra source stops only through the cancel it registered,
    /// so one without (`claimExtraJob`) comes with `stopsAtQuit == false`.
    public var quitBlockingWork: [ShellJobStatus] {
        let runner = jobRunner.snapshot().map(ShellJobStatus.fromJob)
        let extras = lock.withLock {
            extraJobs.keys.sorted().compactMap { key -> ShellJobStatus? in
                guard var status = extraJobs[key], status.blocksQuit else { return nil }
                status.stopsAtQuit = extraCancels[key] != nil || extraQuitCancels[key] != nil
                return status
            }
        }
        return runner + extras
    }

    /// True until cancelled work has unwound: a runner job reads as cancelled
    /// at once, but its operation (helper teardown, partial-file cleanup) is
    /// still running until the runner reports it finished.
    public var hasUnfinishedQuitBlockingWork: Bool {
        if jobRunner.hasUnfinishedWork { return true }
        return lock.withLock { extraJobs.values.contains(where: \.blocksQuit) }
    }

    /// Confirmed quit: cancel every runner job and every extra source, through
    /// its quit cancel where it registered one (the Vault's jobs-strip cancel
    /// only opens its stop sheet).
    public func cancelAllForQuit() {
        let extras = lock.withLock {
            extraJobs.keys.sorted().compactMap { extraQuitCancels[$0] ?? extraCancels[$0] }
        }
        extras.forEach { $0() }
        for job in jobRunner.snapshot() {
            jobRunner.cancelJob(id: job.id)
        }
    }

    private func applyRunnerSnapshot(_ jobs: [Job]) {
        lock.withLock {
            runnerJobs = jobs.map(ShellJobStatus.fromJob)
        }
        republish()
    }

    /// Publishes the listed rows only; an unlisted registration (a recorder
    /// take) leaves `jobs` unchanged and so re-evaluates no view.
    /// The list is read on main, not before the hop: a list read off main and
    /// queued could overwrite a newer one that main published in between.
    private func republish() {
        if Thread.isMainThread {
            publish()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.publish()
            }
        }
    }

    private func publish() {
        let merged = lock.withLock {
            runnerJobs + extraJobs.keys.sorted().compactMap { extraJobs[$0] }.filter(\.listed)
        }
        guard merged != jobs else { return }
        jobs = merged
    }
}
