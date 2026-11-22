import Foundation

public enum VaultAutomationPostponement: Equatable, Sendable {
    case invalidPolicy
    case archiveCapacityUnavailable
    case insufficientArchiveCapacity
    case cubaseRunning
    case openFiles
    case recentWriteActivity
    case uncertainActivity(String)

    public var message: String {
        switch self {
        case .invalidPolicy: "Check the Project Vault free-space settings."
        case .archiveCapacityUnavailable: "Available space could not be checked. Reconnect the destination drive and check folder access, then retry."
        case .insufficientArchiveCapacity: "There isn’t enough free space on the Vault drive for this project plus the spare room you set. Free up space and retry. Every copy was kept."
        case .cubaseRunning: "Close Cubase and Ableton Live before removing the Active copy."
        case .openFiles: "Close programs using files in this project and retry."
        case .recentWriteActivity: "Files in this project are still changing. Wait for saving to finish and retry."
        case .uncertainActivity(let reason): "Project activity could not be checked: \(reason). Existing copies were kept."
        }
    }

    public var permitsBoundedAutomaticRetry: Bool {
        switch self {
        case .cubaseRunning, .openFiles, .recentWriteActivity, .uncertainActivity:
            true
        default:
            false
        }
    }
}

public struct VaultArchiveWriteAdmissionEvaluator: Sendable {
    private static let bytesPerGiB: Int64 = 1_073_741_824

    public init() {}

    public func postponement(
        availableCapacityBytes: Int64?,
        projectedCopyBytes: Int64?,
        minimumFreeSpaceGiB: Int
    ) -> VaultAutomationPostponement? {
        guard minimumFreeSpaceGiB >= 0,
              Int64(minimumFreeSpaceGiB) <= Int64.max / Self.bytesPerGiB else {
            return .invalidPolicy
        }
        guard let availableCapacityBytes,
              let projectedCopyBytes,
              availableCapacityBytes >= 0,
              projectedCopyBytes >= 0 else {
            return .archiveCapacityUnavailable
        }
        let minimumFreeBytes = Int64(minimumFreeSpaceGiB) * Self.bytesPerGiB
        let (requiredBytes, overflow) = projectedCopyBytes.addingReportingOverflow(minimumFreeBytes)
        guard !overflow, availableCapacityBytes >= requiredBytes else {
            return .insufficientArchiveCapacity
        }
        return nil
    }
}

public enum VaultActivityStatus: Equatable, Sendable {
    case clear
    case busy
    case uncertain(String)
}

public protocol VaultAutomationActivityProbing: Sendable {
    /// Legacy API name; probes both Cubase and Ableton Live before any Vault mutation.
    func cubaseStatus() async -> VaultActivityStatus
    func openFileStatus(in projectURL: URL) async -> VaultActivityStatus
    func writeActivityStatus(in projectURL: URL, since: Date) async -> VaultActivityStatus
}

enum VaultActivityCommandStatus: Equatable, Sendable {
    /// The tool ended and all of its output was read. A tool that a signal ended reports
    /// 128 + the signal number, so it never reads as exit 0 or 1.
    case exited(Int32, output: String = "", hasDiagnostics: Bool = false)
    case timedOut
    case cancelled
    case unavailable
    case failed
}

protocol VaultActivityCommandRunning: Sendable {
    func status(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> VaultActivityCommandStatus
}

struct FoundationVaultActivityCommandRunner: VaultActivityCommandRunning {
    /// Standard output above this size is not parsed: the run is `.failed`.
    static let maximumOutputBytes = 1_048_576
    /// Tests only: runs on the run's queue when the tool has ended and its output is
    /// whole, just before the run decides its result.
    var beforeResult: (@Sendable () -> Void)?

    func status(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> VaultActivityCommandStatus {
        guard FileManager.default.isExecutableFile(atPath: executable) else { return .unavailable }
        guard timeout > 0 else { return .timedOut }
        guard !Task.isCancelled else { return .cancelled }

        let run = VaultActivityCommandRun(
            executable: executable, arguments: arguments, deadline: .now() + timeout, beforeResult: beforeResult
        )
        let result = await withTaskCancellationHandler {
            await run.start()
        } onCancel: {
            run.cancel()
        }
        // The run decided on its queue. A cancellation or the time limit can have come
        // between that decision and this line, so the rule is applied once more here.
        return run.settled(result, cancelled: Task.isCancelled)
    }
}

/// One run of a tool, without a shell, with both of its output pipes drained while it
/// runs, so the tool never blocks on a full pipe. The result is `.exited` only after the
/// tool ended and both pipes reached end of file with standard output inside the limit.
/// The time limit, a cancellation, output above the limit and a failed read end the run
/// at once with their own result and send the tool SIGTERM; the first result wins.
/// A result only moves toward uncertain: `settled` turns `.exited` into `.cancelled` or
/// `.timedOut` when the task was cancelled or the time limit passed first, also when
/// their own blocks still wait on `queue` behind the step that reads the tool's end.
///
/// `@unchecked`: `cancelRequested` is read and written only under `cancellationLock`;
/// every other stored `var` is read and written only on `queue`.
private final class VaultActivityCommandRun: @unchecked Sendable {
    private let executable: String
    private let arguments: [String]
    /// The end of the time limit, on the clock of the timer on `queue`.
    private let deadline: DispatchTime
    private let beforeResult: (@Sendable () -> Void)?
    private let queue = DispatchQueue(label: "com.nikomusichub.vault-activity-command")
    private let cancellationLock = NSLock()
    private var cancelRequested = false
    private var continuation: CheckedContinuation<VaultActivityCommandStatus, Never>?
    private var result: VaultActivityCommandStatus?
    private var process: Process?
    private var exitCode: Int32?
    /// The read ends still open, by descriptor. Cancelling a source closes its descriptor.
    private var sources: [Int32: any DispatchSourceRead] = [:]
    private var timeoutWorkItem: DispatchWorkItem?
    private var output = Data()
    private var hasDiagnostics = false

    init(executable: String, arguments: [String], deadline: DispatchTime, beforeResult: (@Sendable () -> Void)?) {
        self.executable = executable
        self.arguments = arguments
        self.deadline = deadline
        self.beforeResult = beforeResult
    }

    func start() async -> VaultActivityCommandStatus {
        await withCheckedContinuation { continuation in
            queue.async {
                // Cancelled before the start: nothing is launched.
                if let result = self.result { return continuation.resume(returning: result) }
                self.continuation = continuation
                self.launch()
            }
        }
    }

    func cancel() {
        // Recorded at once, not in the queued block: a result that `queue` decides
        // meanwhile reads it.
        cancellationLock.withLock { cancelRequested = true }
        queue.async { self.finish(.cancelled) }
    }

    /// `.exited` stands only when the task was not cancelled and the time limit has not
    /// passed; every other result stays. The run applies this when it decides (`finish`),
    /// and the caller again when it has the result.
    func settled(_ result: VaultActivityCommandStatus, cancelled: Bool) -> VaultActivityCommandStatus {
        guard case .exited = result else { return result }
        if cancelled { return .cancelled }
        return DispatchTime.now() < deadline ? result : .timedOut
    }

    private func launch() {
        var outputPipe: [Int32] = [-1, -1]
        var diagnosticsPipe: [Int32] = [-1, -1]
        guard pipe(&outputPipe) == 0 else { return finish(.failed) }
        guard pipe(&diagnosticsPipe) == 0 else {
            outputPipe.forEach { close($0) }
            return finish(.failed)
        }
        // Another helper launched meanwhile must not inherit a write end: it would hold
        // back this run's end of file. `Process` still hands the tool its two. Darwin has
        // no `pipe2`, so a helper spawned between `pipe` and this line can inherit one; the
        // run then ends at its time limit, as uncertain. A child of Foundation's `Process`
        // never does: it gets only its three standard descriptors (seen on macOS 27.0).
        for descriptor in outputPipe + diagnosticsPipe { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle(fileDescriptor: outputPipe[1], closeOnDealloc: false)
        process.standardError = FileHandle(fileDescriptor: diagnosticsPipe[1], closeOnDealloc: false)
        process.terminationHandler = { [weak self, queue] process in
            let signaled = process.terminationReason == .uncaughtSignal
            let status = process.terminationStatus
            queue.async { [weak self] in
                self?.exitCode = signaled ? 128 + status : status
                self?.completeIfEnded()
            }
        }
        let launched = Result { try process.run() }
        // Only the tool writes from here on, so its exit is the end of both pipes.
        close(outputPipe[1])
        close(diagnosticsPipe[1])
        guard case .success = launched else {
            close(outputPipe[0])
            close(diagnosticsPipe[0])
            return finish(.failed)
        }
        // Published only after `run()` returned, so `finish` never calls
        // `terminate()` on a process that has not launched.
        self.process = process
        read(outputPipe[0], isOutput: true)
        read(diagnosticsPipe[0], isOutput: false)
        let timedOut = DispatchWorkItem { [weak self] in self?.finish(.timedOut) }
        timeoutWorkItem = timedOut
        queue.asyncAfter(deadline: deadline, execute: timedOut)
    }

    private func read(_ descriptor: Int32, isOutput: Bool) {
        let flags = fcntl(descriptor, F_GETFL)
        if flags >= 0 { _ = fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.drain(descriptor, isOutput: isOutput) }
        source.setCancelHandler { close(descriptor) }
        sources[descriptor] = source
        source.resume()
    }

    /// One read for each event, so the time limit and a cancellation get their turn on
    /// `queue` between the reads of a tool that never stops writing.
    private func drain(_ descriptor: Int32, isOutput: Bool) {
        guard result == nil, let source = sources[descriptor] else { return }
        var buffer = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(descriptor, &buffer, buffer.count)
        if count > 0 {
            if isOutput {
                output.append(contentsOf: buffer[..<count])
                if output.count > FoundationVaultActivityCommandRunner.maximumOutputBytes { finish(.failed) }
            } else {
                // Diagnostics are read and dropped: only their presence counts.
                hasDiagnostics = true
            }
        } else if count == 0 {
            source.cancel()
            sources[descriptor] = nil
            completeIfEnded()
        } else if errno != EAGAIN && errno != EINTR {
            finish(.failed)
        }
    }

    private func completeIfEnded() {
        guard result == nil, let exitCode, sources.isEmpty else { return }
        guard let text = String(data: output, encoding: .utf8) else { return finish(.failed) }
        beforeResult?()
        finish(.exited(exitCode, output: text, hasDiagnostics: hasDiagnostics))
    }

    private func finish(_ proposed: VaultActivityCommandStatus) {
        guard self.result == nil else { return }
        let result = settled(proposed, cancelled: cancellationLock.withLock { cancelRequested })
        self.result = result
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        sources.values.forEach { $0.cancel() }
        sources = [:]
        // `Process` reaps the tool when it ends, also after this run returned.
        if exitCode == nil { process?.terminate() }
        process = nil
        continuation?.resume(returning: result)
        continuation = nil
    }
}

/// Production probe. Exit statuses other than the documented clear/busy values
/// are uncertainty and therefore postpone work.
public struct SystemVaultAutomationActivityProbe: VaultAutomationActivityProbing, Sendable {
    @SendableFileManager private var fileManager: FileManager
    private let commandRunner: any VaultActivityCommandRunning
    private let activeUseProbeTimeout: TimeInterval

    public init(fileManager: FileManager = .default) {
        self.init(
            fileManager: fileManager,
            commandRunner: FoundationVaultActivityCommandRunner(),
            activeUseProbeTimeout: 5
        )
    }

    init(
        fileManager: FileManager = .default,
        commandRunner: any VaultActivityCommandRunning,
        activeUseProbeTimeout: TimeInterval
    ) {
        _fileManager = SendableFileManager(fileManager)
        self.commandRunner = commandRunner
        self.activeUseProbeTimeout = max(0, activeUseProbeTimeout)
    }

    public func cubaseStatus() async -> VaultActivityStatus {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "comm="]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else {
                return .uncertain("probe-failed-\(process.terminationStatus)")
            }
            return (CubaseProcessDetector.containsCubase(inProcessList: text)
                || AbletonProcessDetector.containsAbleton(inProcessList: text)) ? .busy : .clear
        } catch {
            return .uncertain("probe-failed")
        }
    }

    public func openFileStatus(in projectURL: URL) async -> VaultActivityStatus {
        let status = await commandRunner.status(
            executable: "/usr/sbin/lsof",
            arguments: ["-nP", "-w", "-F", "pft", "+D", projectURL.path],
            timeout: activeUseProbeTimeout
        )
        switch status {
        case .exited(let code, let output, let hasDiagnostics):
            // A warning can make lsof exit 1 even when it found open files, so
            // output that names another handle counts before the exit code.
            if !output.isEmpty && !Self.containsOnlyOwnDirectoryHandles(output) { return .busy }
            guard !hasDiagnostics, code == 0 || code == 1 else {
                return .uncertain("probe-failed-\(code)")
            }
            // lsof ends every field with a newline. A last field without one was cut off.
            guard output.isEmpty || output.hasSuffix("\n") else { return .uncertain("probe-truncated") }
            return output.isEmpty && code == 0 ? .uncertain("probe-empty-success") : .clear
        case .timedOut: return .uncertain("probe-timed-out")
        case .cancelled: return .uncertain("probe-cancelled")
        case .unavailable: return .uncertain("probe-unavailable")
        case .failed: return .uncertain("probe-failed")
        }
    }

    /// Removal pins the source inode with our own directory descriptor. Ignore
    /// only those descriptors; our regular files and every other process count.
    private static func containsOnlyOwnDirectoryHandles(_ output: String) -> Bool {
        let fields = output.split(separator: "\n")
        guard fields.first == "p\(ProcessInfo.processInfo.processIdentifier)",
              fields.count >= 3, fields.count % 2 == 1 else { return false }
        for index in stride(from: 1, to: fields.count, by: 2) {
            let descriptor = fields[index]
            guard descriptor.first == "f", Int(descriptor.dropFirst()) != nil,
                  fields[index + 1] == "tDIR" else { return false }
        }
        return true
    }

    public func writeActivityStatus(in projectURL: URL, since: Date) async -> VaultActivityStatus {
        guard fileManager.fileExists(atPath: projectURL.path) else { return .uncertain("project-missing") }
        let deadline = ContinuousClock.now.advanced(by: .seconds(activeUseProbeTimeout))
        guard !Task.isCancelled else { return .uncertain("probe-cancelled") }
        guard ContinuousClock.now < deadline else { return .uncertain("probe-timed-out") }
        guard let enumerator = fileManager.enumerator(
            at: projectURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else { return .uncertain("project-unreadable") }

        do {
            while true {
                try checkActivityScanContinues(until: deadline)
                guard let url = enumerator.nextObject() as? URL else { break }
                try checkActivityScanContinues(until: deadline)
                if let modified = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   modified >= since {
                    return .busy
                }
            }
            return .clear
        } catch is CancellationError {
            return .uncertain("probe-cancelled")
        } catch is VaultActivityProbeError {
            return .uncertain("probe-timed-out")
        } catch {
            return .uncertain("metadata-unreadable")
        }
    }

    private func checkActivityScanContinues(until deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw VaultActivityProbeError.timedOut }
    }
}

private enum VaultActivityProbeError: Error {
    case timedOut
}

struct AbletonProcessDetector: Sendable {
    static func containsAbleton(inProcessList text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            let path = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
            let url = URL(fileURLWithPath: path)
            // The macOS executable is Live inside an Ableton Live <version> app bundle.
            return url.lastPathComponent == "Live"
                && url.deletingLastPathComponent().lastPathComponent == "MacOS"
                && url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Contents"
                && url.pathComponents.contains { $0.hasPrefix("Ableton Live ") && $0.hasSuffix(".app") }
        }
    }
}

struct CubaseProcessDetector: Sendable {
    static func containsCubase(inProcessList text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).contains { line in
            isCubaseExecutable(String(line))
        }
    }

    static func isCubaseExecutable(_ command: String) -> Bool {
        let executable = URL(fileURLWithPath: command.trimmingCharacters(in: .whitespacesAndNewlines))
            .lastPathComponent
        let components = executable.split(separator: " ", omittingEmptySubsequences: true)
        guard components.first == "Cubase" else { return false }
        guard components.count > 1 else { return true }
        let version = components.dropFirst().joined(separator: " ")
        return version.contains(where: \.isNumber)
            && version.allSatisfy { $0.isNumber || $0 == "." }
    }
}
