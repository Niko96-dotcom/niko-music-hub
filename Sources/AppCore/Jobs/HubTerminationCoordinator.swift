import Foundation
import NikoMusicCore

/// The quit alert for running work (ADR-019). The app delegate shows it as an
/// `NSAlert`; the keep-open button comes first so Return keeps the work.
///
/// It says what quit does with each piece of work: work with a cancel stops; work without one
/// (`ShellJobStatus.stopsAtQuit == false`) cannot stop part-way, so quit waits up to `deadline`
/// for it and then ends it unfinished.
public struct HubQuitPrompt: Equatable, Sendable {
    public let work: [ShellJobStatus]
    /// How long a confirmed quit waits for the work to unwind (`HubTerminationCoordinator`).
    public let deadline: Duration

    public init(work: [ShellJobStatus], deadline: Duration = HubTerminationCoordinator.defaultDeadline) {
        self.work = work
        self.deadline = deadline
    }

    public var title: String {
        work.count == 1 ? "1 job is still running" : "\(CountCopy.count(work.count, "job")) are still running"
    }

    public var message: String {
        let unstoppable = work.filter { !$0.stopsAtQuit }
        let mixed = !unstoppable.isEmpty && unstoppable.count < work.count
        // Among work that stops, mark the lines quit can only wait for.
        var lines = work.map { $0.stopsAtQuit || !mixed ? $0.displayLine : "\($0.displayLine) · cannot stop part-way" }
        lines.append("")
        let wait = "waits up to \(CountCopy.count(deadlineSeconds, "second"))"
        var closing: String
        if unstoppable.isEmpty {
            closing = "Quitting stops them."
        } else if mixed {
            closing = "Quitting stops the other work and \(wait) for the work that cannot stop part-way to finish, then ends it unfinished."
        } else {
            closing = "This work cannot stop part-way. Quitting \(wait) for it to finish, then ends it unfinished."
        }
        if work.contains(where: { $0.id == ShellJobExtraSourceID.vaultTransfer.rawValue }) {
            closing += " Project Vault cancels its waiting requests and stops the transfer at the next safe point; existing recovery records are kept."
        }
        lines.append(closing)
        return lines.joined(separator: "\n")
    }

    /// Whole seconds, rounded up, so the alert never promises a shorter wait than quit gives.
    private var deadlineSeconds: Int64 {
        let parts = deadline.components
        return parts.seconds + (parts.attoseconds > 0 ? 1 : 0)
    }

    public var keepOpenButton: String { "Keep Music Hub Open" }
    /// Says what the confirmed quit does: it stops work that can stop (also when other work only gets
    /// its wait), and it only waits when nothing can stop.
    public var quitButton: String {
        work.allSatisfy({ !$0.stopsAtQuit }) && !work.isEmpty ? "Wait and Quit" : "Stop and Quit"
    }
}

/// Decides what quit does with the work registered in `ShellJobStatusCenter`
/// (ADR-019). Nothing registered: quit now. Otherwise ask; on confirm cancel
/// everything and reply once the work has unwound or the deadline passes, so
/// a cancel that never finishes (a hung recorder stop, ENG-14) cannot block
/// quit. The delegate returns `.terminateLater` meanwhile, which keeps the run
/// loop and main-actor cancels running.
@MainActor
public final class HubTerminationCoordinator {
    public enum Decision: Equatable, Sendable {
        case terminateNow
        case ask(HubQuitPrompt)
        /// Nothing left to ask about, but work cancelled earlier (from the jobs
        /// strip) is still unwinding: wait for it without asking.
        case waitForCancelledWork
    }

    /// Long enough for helper teardown and partial-file cleanup; after it,
    /// `applicationWillTerminate` still reaps any live helper process group.
    nonisolated public static let defaultDeadline: Duration = .seconds(5)

    private let center: ShellJobStatusCenter
    private let deadline: Duration
    private let pollInterval: Duration
    private let sleep: @Sendable (Duration) async -> Void
    private var waitTask: Task<Void, Never>?

    public init(
        jobStatusCenter: ShellJobStatusCenter,
        deadline: Duration = HubTerminationCoordinator.defaultDeadline,
        pollInterval: Duration = .milliseconds(50),
        sleep: (@Sendable (Duration) async -> Void)? = nil
    ) {
        center = jobStatusCenter
        self.deadline = deadline
        self.pollInterval = pollInterval
        // The default lives here, not in the signature: an async closure as a
        // default argument is emitted into every calling module, and two such
        // copies in one test binary crashed the task allocator ("freed pointer
        // was not the last allocation").
        self.sleep = sleep ?? { try? await Task.sleep(for: $0) }
    }

    /// True once quit is confirmed; a repeated quit request then waits for the
    /// pending reply instead of asking again.
    public var isStoppingWork: Bool { waitTask != nil }

    /// The delegate's answer without AppKit (ADR-019).
    public enum TerminateAnswer: Equatable, Sendable { case now, cancel, later }

    /// The delegate's whole applicationShouldTerminate decision (ADR-019), without AppKit.
    public func answerTerminateRequest(
        confirm: @MainActor (HubQuitPrompt) -> Bool,
        reply: @escaping @MainActor () -> Void
    ) -> TerminateAnswer {
        if isStoppingWork { return .later }
        switch decision() {
        case .terminateNow:
            return .now
        case .waitForCancelledWork:
            break
        case .ask(let prompt):
            guard confirm(prompt) else { return .cancel }
        }
        cancelRunningWork(thenReply: reply)
        return .later
    }

    public func decision() -> Decision {
        let work = center.quitBlockingWork
        if !work.isEmpty { return .ask(HubQuitPrompt(work: work, deadline: deadline)) }
        return center.hasUnfinishedQuitBlockingWork ? .waitForCancelledWork : .terminateNow
    }

    /// Confirmed quit, or `.waitForCancelledWork`. Replies exactly once; a
    /// second call while waiting is ignored.
    public func cancelRunningWork(thenReply reply: @escaping @MainActor () -> Void) {
        guard waitTask == nil else { return }
        center.cancelAllForQuit()
        let center = center
        let deadline = deadline
        let pollInterval = pollInterval
        let sleep = sleep
        waitTask = Task { @MainActor in
            // Elapsed time is counted in polls so tests can inject the clock.
            var waited: Duration = .zero
            while center.hasUnfinishedQuitBlockingWork, waited < deadline {
                await sleep(pollInterval)
                waited += pollInterval
            }
            reply()
        }
    }
}
