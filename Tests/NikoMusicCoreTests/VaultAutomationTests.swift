import CoreTestSupport
import Foundation
import Darwin
import XCTest
@testable import NikoMusicCore

final class VaultAutomationTests: XCTestCase {
    func testCopyReserveGatesTheDoneCopy() {
        let evaluator = VaultArchiveWriteAdmissionEvaluator()
        let gib: Int64 = 1_073_741_824
        XCTAssertNil(evaluator.postponement(
            availableCapacityBytes: 117 * gib, projectedCopyBytes: 4 * gib, minimumFreeSpaceGiB: 5
        ))
        XCTAssertEqual(
            evaluator.postponement(availableCapacityBytes: 8 * gib, projectedCopyBytes: 4 * gib, minimumFreeSpaceGiB: 5),
            .insufficientArchiveCapacity
        )
        XCTAssertEqual(
            evaluator.postponement(availableCapacityBytes: nil, projectedCopyBytes: 4 * gib, minimumFreeSpaceGiB: 5),
            .archiveCapacityUnavailable
        )
    }

    func testPostponementTextsNameNoRemovedSetting() {
        let postponements: [VaultAutomationPostponement] = [
            .invalidPolicy, .archiveCapacityUnavailable, .insufficientArchiveCapacity,
            .cubaseRunning, .openFiles, .recentWriteActivity, .uncertainActivity("probe-failed")
        ]
        for postponement in postponements {
            for removed in ["inactivity", "untouched", "Automatic archiving"] {
                XCTAssertFalse(postponement.message.contains(removed), "\(postponement): \(removed)")
            }
        }
        XCTAssertEqual(VaultAutomationPostponement.invalidPolicy.message, "Check the Project Vault free-space settings.")
    }

    func testWorkflowDonePostponesWhenProjectedCopyWouldBreachFreeSpaceFloor() {
        let bytesPerGiB: Int64 = 1_073_741_824
        let availableCapacityBytes = 80 * bytesPerGiB
        let projectedProjectBytes = 21 * bytesPerGiB
        let projectedRemainingBytes = availableCapacityBytes - projectedProjectBytes
        XCTAssertEqual(projectedRemainingBytes, 59 * bytesPerGiB)

        let result = VaultArchiveWriteAdmissionEvaluator().postponement(
            availableCapacityBytes: availableCapacityBytes,
            projectedCopyBytes: projectedProjectBytes,
            minimumFreeSpaceGiB: 60
        )

        XCTAssertNotNil(result, "80 GiB available minus 21 GiB projected must not cross a 60 GiB floor")
    }

    func testUnattendedFixtureArchiveRemovesActiveOnlyAfterPersistedVerification() async throws {
        let fixture = try AutomationFixture()
        defer { fixture.remove() }
        let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
        let engine = try LocalVaultTransferEngine(
            activeRoot: fixture.active,
            archiveRoot: fixture.archive,
            store: store,
            writeAdmission: { _, operation in try await operation() },
            removalAdmission: { _ in }
        )

        let archived = try await engine.archive(projectID: candidateID, sourceURL: fixture.source)
        XCTAssertEqual(archived.state, .archiveVerified)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.path))
        let record = try await engine.removeActiveCopy(after: archived)

        XCTAssertEqual(record.projectID, candidateID)
        XCTAssertEqual(record.state, .archivedLocal)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.destinationURL.path))
        XCTAssertEqual(try store.record(id: record.id)?.state, .archivedLocal)
    }

    func testActiveDeletionRejectsUnpersistedEvidenceAndRetainsSource() async throws {
        let fixture = try AutomationFixture()
        defer { fixture.remove() }
        let store = try SQLiteVaultTransferStore(databaseURL: fixture.databaseURL)
        let engine = try LocalVaultTransferEngine(
            activeRoot: fixture.active,
            archiveRoot: fixture.archive,
            store: store,
            writeAdmission: { _, operation in try await operation() },
            removalAdmission: { _ in }
        )
        var forged = VaultTransferRecord(
            projectID: candidateID,
            sourceURL: fixture.source,
            stagingURL: fixture.archive.appendingPathComponent(".niko-staging/forged"),
            destinationURL: fixture.archive.appendingPathComponent("generations/forged")
        )
        forged.plantJournalState(.archiveVerified)

        do {
            _ = try await engine.removeActiveCopy(after: forged)
            XCTFail("Expected deletion without persisted archive evidence to fail")
        } catch let error as LocalVaultTransferError {
            XCTAssertEqual(error, .missingPersistedArchiveEvidence)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.source.path))
    }

    func testCubaseProcessDetectionMatchesOnlyTheSteinbergExecutableShape() {
        XCTAssertTrue(CubaseProcessDetector.isCubaseExecutable("/Applications/Cubase 15.app/Contents/MacOS/Cubase 15"))
        XCTAssertTrue(CubaseProcessDetector.isCubaseExecutable("Cubase"))
        XCTAssertFalse(CubaseProcessDetector.isCubaseExecutable("/Applications/Ableton Cubase Keys.app/Contents/MacOS/ableton-cubase-keys"))
        XCTAssertFalse(CubaseProcessDetector.isCubaseExecutable("/Applications/Cubase Song Archive Browser.app/Contents/MacOS/Cubase Song Archive Browser"))
        XCTAssertFalse(CubaseProcessDetector.isCubaseExecutable("Cubase helper"))
    }

    func testCubaseProcessListDetectionIgnoresUnrelatedNames() {
        let unrelated = """
        /Applications/Ableton Cubase Keys.app/Contents/MacOS/ableton-cubase-keys
        /Applications/Cubase Song Archive Browser.app/Contents/MacOS/Cubase Song Archive Browser
        """
        XCTAssertFalse(CubaseProcessDetector.containsCubase(inProcessList: unrelated))
        XCTAssertTrue(CubaseProcessDetector.containsCubase(
            inProcessList: unrelated + "\n/Applications/Cubase 15.app/Contents/MacOS/Cubase 15\n"
        ))
    }

    func testTimedOutLsofProbePostponesInsteadOfClaimingProjectIsClear() async {
        let runner = FixedVaultActivityCommandRunner(status: .timedOut)
        let probe = SystemVaultAutomationActivityProbe(
            commandRunner: runner,
            activeUseProbeTimeout: 0.01
        )
        let projectURL = URL(fileURLWithPath: "/tmp/project with spaces", isDirectory: true)

        let result = await probe.openFileStatus(in: projectURL)

        XCTAssertEqual(result, .uncertain("probe-timed-out"))
        let calls = await runner.calls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.executable, "/usr/sbin/lsof")
        XCTAssertEqual(calls.first?.arguments, ["-nP", "-w", "-F", "pft", "+D", projectURL.path])
    }

    func testLsofOutputOverridesNonzeroExitAndDiagnosticsFailClosed() async {
        let cases: [(VaultActivityCommandStatus, VaultActivityStatus)] = [
            (.exited(1, output: "123\n", hasDiagnostics: true), .busy),
            (.exited(1, output: "123\n"), .busy),
            (.exited(1, hasDiagnostics: true), .uncertain("probe-failed-1")),
            (.exited(1), .clear),
        ]
        for (status, expected) in cases {
            let probe = SystemVaultAutomationActivityProbe(
                commandRunner: FixedVaultActivityCommandRunner(status: status),
                activeUseProbeTimeout: 1
            )
            let result = await probe.openFileStatus(in: URL(fileURLWithPath: "/fixture"))
            XCTAssertEqual(result, expected)
        }
    }

    func testActivityCommandPreservesOutputPresenceWithExitOne() async {
        let result = await FoundationVaultActivityCommandRunner().status(
            executable: "/bin/sh",
            arguments: ["-c", "printf '123\\n'; printf 'warning\\n' >&2; exit 1"],
            timeout: 2
        )
        XCTAssertEqual(result, .exited(1, output: "123\n", hasDiagnostics: true))
    }

    func testRealOpenFileIsBusyAndBecomesClearAfterClosing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("fixture.cpr")
        try Data("fixture".utf8).write(to: file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let probe = SystemVaultAutomationActivityProbe()
        let busy = await probe.openFileStatus(in: root)
        XCTAssertEqual(busy, .busy)
        try handle.close()
        let directoryDescriptor = root.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY) }
        XCTAssertGreaterThanOrEqual(directoryDescriptor, 0)
        defer { if directoryDescriptor >= 0 { Darwin.close(directoryDescriptor) } }
        let clear = await probe.openFileStatus(in: root)
        XCTAssertEqual(clear, .clear, "Our source-binding directory descriptor must not block removal")
        let reopened = try FileHandle(forReadingFrom: file)
        defer { try? reopened.close() }
        let busyWithDirectory = await probe.openFileStatus(in: root)
        XCTAssertEqual(busyWithDirectory, .busy, "A regular file must still block while our directory is open")
    }

    func testBoundedActivityCommandRunnerReturnsAtDeadline() async throws {
        let executable = "/bin/sleep"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: executable))
        let startedAt = ContinuousClock.now

        let result = await FoundationVaultActivityCommandRunner().status(
            executable: executable,
            arguments: ["10"],
            timeout: 0.05
        )

        XCTAssertEqual(result, .timedOut)
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
    }

    func testBoundedActivityCommandRunnerCancelsPromptly() async throws {
        let shell = "/bin/sh"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: shell))
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: "/bin/sleep"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let running = folder.appendingPathComponent("running")
        let runner = FoundationVaultActivityCommandRunner()
        let task = Task {
            // The command writes its process ID, then becomes `sleep 10` in the same process.
            await runner.status(
                executable: shell,
                arguments: ["-c", "echo $$ > \"$1.part\"; mv \"$1.part\" \"$1\"; exec /bin/sleep 10", "sh", running.path],
                timeout: 10
            )
        }
        try await waitUntilFileExists("the command to run", at: running)
        let cancelledAt = ContinuousClock.now
        task.cancel()

        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(1))
        let mapped = await openFileStatus(for: result)
        XCTAssertEqual(mapped, .uncertain("probe-cancelled"))
        try await waitUntilReaped(try processID(in: running))
    }

    func testActivityCommandCancelledBeforeItStartsLaunchesNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let launched = folder.appendingPathComponent("launched")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await FoundationVaultActivityCommandRunner().status(
                executable: "/bin/sh", arguments: ["-c", ": > \"$1\"", "sh", launched.path], timeout: 10
            )
        }

        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launched.path))
    }

    func testCancellationWhileTheRunDecidesItsResultIsCancelledNeverClear() async throws {
        let deciding = TestEvent()
        let cancelled = TestEvent()
        let runner = FoundationVaultActivityCommandRunner(beforeResult: {
            deciding.signal()
            blockUntil(cancelled, "the cancellation")
        })
        // Exit 1 without output is lsof's "nothing open": the result that must not win.
        let task = Task { await runner.status(executable: "/usr/bin/false", arguments: [], timeout: 10) }
        do {
            try await deciding.wait("the run to decide its result")
        } catch {
            cancelled.signal()
            throw error
        }
        // The tool has ended and its output is whole. `cancel()` runs the handler here;
        // the handler's block on the run's queue waits behind the step that is held.
        task.cancel()
        cancelled.signal()

        let result = try await waitFor("the cancelled run", task)
        XCTAssertEqual(result, .cancelled)
        let mapped = await openFileStatus(for: result)
        XCTAssertEqual(mapped, .uncertain("probe-cancelled"))
    }

    func testTimeLimitThatPassedWhileTheRunDecidesItsResultIsTimedOutNeverClear() async {
        let timeout: TimeInterval = 1
        let held = TestEvent()
        let runner = FoundationVaultActivityCommandRunner(beforeResult: {
            // Holds the run's queue past the time limit, which began before this step:
            // the timer's block is due and waits behind it.
            let late = DispatchTime.now() + timeout
            while DispatchTime.now() < late { usleep(1_000) }
            held.signal()
        })

        let result = await runner.status(executable: "/usr/bin/false", arguments: [], timeout: timeout)

        XCTAssertTrue(held.hasHappened, "the tool must end inside the time limit, or the timer decides and this test proves nothing")
        XCTAssertEqual(result, .timedOut)
        let mapped = await openFileStatus(for: result)
        XCTAssertEqual(mapped, .uncertain("probe-timed-out"))
    }

    func testActivityCommandOutputAboveTheLimitIsUncertain() async {
        let limit = FoundationVaultActivityCommandRunner.maximumOutputBytes
        let runner = FoundationVaultActivityCommandRunner()

        let above = await runner.status(executable: "/bin/sh", arguments: ["-c", "yes | head -c \(limit + 1)"], timeout: 10)
        XCTAssertEqual(above, .failed)
        let mapped = await openFileStatus(for: above)
        XCTAssertEqual(mapped, .uncertain("probe-failed"))

        // A tool that never stops writing is stopped at the limit, not at the time limit.
        let startedAt = ContinuousClock.now
        let endless = await runner.status(executable: "/usr/bin/yes", arguments: [], timeout: 10)
        XCTAssertEqual(endless, .failed)
        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(5))

        // Output of exactly the limit arrives whole: no byte is lost at the end of the pipe.
        let atLimit = await runner.status(executable: "/bin/sh", arguments: ["-c", "yes | head -c \(limit)"], timeout: 10)
        XCTAssertEqual(atLimit, .exited(0, output: String(repeating: "y\n", count: limit / 2)))
    }

    func testActivityCommandDrainsAStandardErrorFloodWithoutHanging() async {
        let runner = FoundationVaultActivityCommandRunner()
        // 8 MB is far above a pipe's buffer: a tool whose diagnostics nobody reads would block.
        let flood = await runner.status(executable: "/bin/sh", arguments: ["-c", "yes | head -c 8000000 >&2"], timeout: 10)
        XCTAssertEqual(flood, .exited(0, output: "", hasDiagnostics: true))
        let mapped = await openFileStatus(for: flood)
        XCTAssertEqual(mapped, .uncertain("probe-failed-0"))

        // Both pipes at once: the output is whole while the diagnostics flood.
        let both = await runner.status(
            executable: "/bin/sh",
            arguments: ["-c", "yes | head -c 8000000 >&2 & yes | head -c 600000; wait"],
            timeout: 10
        )
        XCTAssertEqual(both, .exited(0, output: String(repeating: "y\n", count: 300_000), hasDiagnostics: true))
    }

    func testActivityCommandThatPrintsAndNeverExitsTimesOutAndIsReaped() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let running = folder.appendingPathComponent("running")

        // The command prints a whole own-directory record, then becomes `sleep 30` in the same process.
        let result = await FoundationVaultActivityCommandRunner().status(
            executable: "/bin/sh",
            arguments: ["-c", "echo $$ > \"$1\"; printf 'p%s\\nf4\\ntDIR\\n' \"$2\"; exec /bin/sleep 30",
                        "sh", running.path, "\(ProcessInfo.processInfo.processIdentifier)"],
            timeout: 2
        )

        XCTAssertEqual(result, .timedOut, "output of a tool that did not end is not a result")
        let mapped = await openFileStatus(for: result)
        XCTAssertEqual(mapped, .uncertain("probe-timed-out"))
        try await waitUntilReaped(try processID(in: running))
    }

    func testActivityCommandWhoseOutputPipeStaysOpenAfterExitTimesOut() async {
        // The tool exits at once, but its background child keeps the pipes open: the
        // output has no end, so it is not complete.
        let result = await FoundationVaultActivityCommandRunner().status(
            executable: "/bin/sh", arguments: ["-c", "/bin/sleep 5 & exit 0"], timeout: 0.3
        )
        XCTAssertEqual(result, .timedOut)
    }

    func testActivityCommandReportsASignalAsAFailedExitNeverZeroOrOne() async {
        let runner = FoundationVaultActivityCommandRunner()
        // SIGHUP is signal 1: it must not read as lsof's "nothing open" exit 1.
        let hangup = await runner.status(executable: "/bin/sh", arguments: ["-c", "kill -HUP $$"], timeout: 10)
        XCTAssertEqual(hangup, .exited(129))
        let mapped = await openFileStatus(for: hangup)
        XCTAssertEqual(mapped, .uncertain("probe-failed-129"))

        let killed = await runner.status(executable: "/bin/sh", arguments: ["-c", "echo p1; kill -KILL $$"], timeout: 10)
        XCTAssertEqual(killed, .exited(137, output: "p1\n"))
    }

    func testActivityCommandFailsClosedOnUnreadableOutputAndFailedLaunch() async throws {
        let runner = FoundationVaultActivityCommandRunner()
        let notText = await runner.status(executable: "/bin/sh", arguments: ["-c", "printf '\\377\\376\\n'"], timeout: 10)
        XCTAssertEqual(notText, .failed)

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let notAProgram = folder.appendingPathComponent("tool")
        try Data("not a program".utf8).write(to: notAProgram)
        XCTAssertEqual(chmod(notAProgram.path, 0o755), 0)
        let failedLaunch = await runner.status(executable: notAProgram.path, arguments: [], timeout: 10)
        XCTAssertEqual(failedLaunch, .failed)
        let missing = await runner.status(executable: folder.appendingPathComponent("missing").path, arguments: [], timeout: 10)
        XCTAssertEqual(missing, .unavailable)
    }

    func testTruncatedFinalRecordIsUncertainNeverClear() async {
        // The runner hands over the bytes as written, also without a last newline.
        let cutOff = await FoundationVaultActivityCommandRunner().status(
            executable: "/bin/sh", arguments: ["-c", "printf 'p1\\nf4\\ntDIR'"], timeout: 10
        )
        XCTAssertEqual(cutOff, .exited(0, output: "p1\nf4\ntDIR"))

        let own = "p\(ProcessInfo.processInfo.processIdentifier)\nf4\ntDIR"
        let cases: [(VaultActivityCommandStatus, VaultActivityStatus)] = [
            (.exited(0, output: own + "\n"), .clear),
            (.exited(1, output: own + "\n"), .clear),
            // The last field has no newline: lsof was cut off, so the list is not complete.
            (.exited(0, output: own), .uncertain("probe-truncated")),
            (.exited(1, output: own), .uncertain("probe-truncated")),
            // Cut off at a line end: the record is incomplete and reads as busy.
            (.exited(0, output: "p\(ProcessInfo.processInfo.processIdentifier)\nf4\n"), .busy),
            (.exited(0, output: own + "\nf5\n"), .busy),
            // Another process's handle counts, cut off or not.
            (.exited(0, output: "p1\nf4\ntREG"), .busy),
        ]
        for (status, expected) in cases {
            let result = await openFileStatus(for: status)
            XCTAssertEqual(result, expected, "\(status)")
        }
    }

    func testEveryRunnerFailureIsUncertainNeverClear() async {
        let own = "p\(ProcessInfo.processInfo.processIdentifier)\nf4\ntDIR\n"
        let cases: [(VaultActivityCommandStatus, VaultActivityStatus)] = [
            (.failed, .uncertain("probe-failed")),
            (.cancelled, .uncertain("probe-cancelled")),
            (.timedOut, .uncertain("probe-timed-out")),
            (.unavailable, .uncertain("probe-unavailable")),
            (.exited(0), .uncertain("probe-empty-success")),
            (.exited(2), .uncertain("probe-failed-2")),
            (.exited(2, output: own), .uncertain("probe-failed-2")),
            (.exited(129), .uncertain("probe-failed-129")),
            (.exited(137, output: own), .uncertain("probe-failed-137")),
            (.exited(0, output: own, hasDiagnostics: true), .uncertain("probe-failed-0")),
        ]
        for (status, expected) in cases {
            let result = await openFileStatus(for: status)
            XCTAssertEqual(result, expected, "\(status)")
        }
    }

    func testActivityCommandRunsLeaveNoOpenDescriptors() async {
        let runner = FoundationVaultActivityCommandRunner()
        func openDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
        // One run first, so anything the first launch opens for good is counted before.
        _ = await runner.status(executable: "/usr/bin/true", arguments: [], timeout: 10)
        let before = openDescriptors()
        for _ in 0..<20 {
            _ = await runner.status(executable: "/bin/sh", arguments: ["-c", "echo out; echo diagnostics >&2"], timeout: 10)
            _ = await runner.status(executable: "/bin/sleep", arguments: ["10"], timeout: 0.01)
            _ = await runner.status(executable: "/usr/bin/yes", arguments: [], timeout: 10)
        }
        // A cancelled read source closes its descriptor on the run's queue, just after the run returned.
        let after = openDescriptors()
        XCTAssertLessThan(after - before, 10, "60 runs with a leak of one descriptor each would leave 60")
    }

    func testWriteActivityProbeTimesOutFailClosedBeforeRecursiveScan() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: root.appendingPathComponent("fixture.cpr"))
        let probe = SystemVaultAutomationActivityProbe(
            commandRunner: FixedVaultActivityCommandRunner(status: .exited(1)),
            activeUseProbeTimeout: 0
        )

        let result = await probe.writeActivityStatus(in: root, since: .distantPast)

        XCTAssertEqual(result, .uncertain("probe-timed-out"))
    }

    private var candidateID: ProjectID {
        ProjectID(rawValue: UUID(uuidString: "55555555-5555-5555-5555-555555555555")!)
    }

    /// What the open-file probe makes of one result of its command.
    private func openFileStatus(for status: VaultActivityCommandStatus) async -> VaultActivityStatus {
        await SystemVaultAutomationActivityProbe(
            commandRunner: FixedVaultActivityCommandRunner(status: status),
            activeUseProbeTimeout: 1
        ).openFileStatus(in: URL(fileURLWithPath: "/fixture"))
    }

    private func processID(in file: URL) throws -> pid_t {
        let text = try String(contentsOf: file, encoding: .utf8)
        return try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), text)
    }

    /// Returns once no process has this ID. A child that ended but was not reaped (a
    /// zombie) still answers signal 0, so this fails for one. The kernel has no event for
    /// the reaping of another owner's child, so this is the one wait here that looks again.
    private func waitUntilReaped(_ processID: pid_t, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(eventWaitTimeout))
        while !(kill(processID, 0) == -1 && errno == ESRCH) {
            guard ContinuousClock.now < deadline else {
                return XCTFail("process \(processID) was not ended and reaped", file: file, line: line)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private struct VaultActivityCommandCall: Equatable, Sendable {
    let executable: String
    let arguments: [String]
    let timeout: TimeInterval
}

private actor FixedVaultActivityCommandRunner: VaultActivityCommandRunning {
    let nextStatus: VaultActivityCommandStatus
    private(set) var calls: [VaultActivityCommandCall] = []

    init(status: VaultActivityCommandStatus) {
        self.nextStatus = status
    }

    func status(
        executable: String,
        arguments: [String],
        timeout: TimeInterval
    ) async -> VaultActivityCommandStatus {
        calls.append(VaultActivityCommandCall(executable: executable, arguments: arguments, timeout: timeout))
        return nextStatus
    }
}

private struct AutomationFixture {
    let root: URL
    let active: URL
    let archive: URL
    let source: URL
    let databaseURL: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vault-automation-\(UUID().uuidString)", isDirectory: true)
        active = root.appendingPathComponent("Active", isDirectory: true)
        archive = root.appendingPathComponent("Archive", isDirectory: true)
        source = active.appendingPathComponent("Fixture Song", isDirectory: true)
        databaseURL = root.appendingPathComponent("state/vault.sqlite")
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Audio", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        try Data("fixture-cubase-project".utf8).write(to: source.appendingPathComponent("Fixture Song.cpr"))
        try Data(repeating: 42, count: 4096).write(to: source.appendingPathComponent("Audio/take.wav"))
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}
