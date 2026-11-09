@testable import AppCore
import Darwin
import XCTest

final class ExternalProcessRunningTests: XCTestCase {
    func testBuildsRequestWithExecutableURLAndArguments() {
        let executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let request = ExternalProcessRequest(
            executableURL: executableURL,
            arguments: ["--version"],
            environment: ["LC_ALL": "C"],
            timeoutSeconds: 5
        )

        XCTAssertEqual(request.executableURL, executableURL)
        XCTAssertEqual(request.arguments, ["--version"])
        XCTAssertEqual(request.environment, ["LC_ALL": "C"])
        XCTAssertEqual(request.timeoutSeconds, 5)
    }

    func testFoundationRunnerCapturesExitCodeAndOutput() async throws {
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: URL(fileURLWithPath: "/bin/echo"),
                arguments: ["Outside Cubase"]
            )
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines), "Outside Cubase")
        XCTAssertEqual(result.standardError, "")
    }

    func testFoundationRunnerTimesOutAndTerminatesProcess() async throws {
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())

        do {
            _ = try await runner.run(
                ExternalProcessRequest(
                    executableURL: URL(fileURLWithPath: "/bin/sleep"),
                    arguments: ["5"],
                    timeoutSeconds: 0.2
                )
            )
            XCTFail("Expected timeout")
        } catch let error as ExternalProcessError {
            XCTAssertEqual(error, .timedOut(executable: "sleep", seconds: 0.2))
        }
    }

    func testTimeoutRacesPromptChildExitAcrossConcurrentRuns() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))

        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 0.05, processGroups: LiveProcessGroupRegistry())
        let request = ExternalProcessRequest(
            executableURL: perlURL,
            arguments: [
                "-e",
                """
                $| = 1;
                $SIG{TERM} = sub { print \"terminating\\n\"; exit 0; };
                print \"ready\\n\";
                sleep 10;
                """
            ],
            timeoutSeconds: 0.03
        )
        let expectedError = ExternalProcessError.timedOut(executable: "perl", seconds: 0.03)

        // The timeout runs on a global queue while the exited child is flushed
        // on the I/O queue. Repeating this in parallel makes their cleanup race
        // observable under Thread Sanitizer without relying on a long sleep.
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<12 {
                group.addTask {
                    do {
                        _ = try await runner.run(request)
                        throw ExternalProcessRaceTestError.expectedTimeout
                    } catch let error as ExternalProcessError {
                        guard error == expectedError else { throw error }
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    func testFoundationRunnerCapturesLargeStandardErrorWithoutBlocking() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: perlURL,
                arguments: ["-e", "print STDERR 'x' x 200000"]
            )
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardError.count, 200000)
    }

    func testFoundationRunnerStreamsOutputBeforeCompletion() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        let streamed = LockedStringArray()

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: perlURL,
                arguments: ["-e", "$|=1; print \"first\\n\"; select undef, undef, undef, 0.05; print STDERR \"warn\\n\"; print \"second\\n\";"]
            ),
            onStandardOutput: { chunk in
                streamed.append(chunk)
            },
            onStandardError: { chunk in
                streamed.append(chunk)
            }
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertTrue(streamed.joined().contains("first"))
        XCTAssertTrue(streamed.joined().contains("warn"))
        XCTAssertTrue(result.standardOutput.contains("second"))
    }

    func testEarlyClosedStreamDoesNotSpinWhileHelperKeepsRunning() async throws {
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        let cpuBefore = Self.processCPUSeconds()

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "exec 1>&-; sleep 1; echo done >&2"],
                timeoutSeconds: 10
            )
        )

        let cpuSpent = Self.processCPUSeconds() - cpuBefore
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput, "")
        XCTAssertEqual(result.standardError.trimmingCharacters(in: .whitespacesAndNewlines), "done")
        // A read source left armed at EOF fires continuously for the whole second.
        XCTAssertLessThan(cpuSpent, 0.4)
    }

    private static func processCPUSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
        return user + system
    }

    func testStreamingDecodesUTF8ScalarSplitAcrossReadsWithStreamIsolation() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        let stdoutChunks = LockedStringArray()
        let stderrChunks = LockedStringArray()

        // The two bytes of "é" (U+00E9) are written ~0.2 s apart, so they
        // arrive in separate pipe reads. A per-read strict decode would drop
        // both halves; the stream must reassemble the scalar instead.
        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: perlURL,
                arguments: ["-e", "binmode STDOUT, ':raw'; binmode STDERR, ':raw'; $|=1; print STDOUT \"\\xC3\"; select undef, undef, undef, 0.2; print STDOUT \"\\xA9\"; print STDERR \"plain-err\\n\";"]
            ),
            onStandardOutput: { chunk in
                stdoutChunks.append(chunk)
            },
            onStandardError: { chunk in
                stderrChunks.append(chunk)
            }
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(stdoutChunks.joined(), "é")
        XCTAssertEqual(result.standardOutput, "é")
        XCTAssertEqual(stderrChunks.joined(), "plain-err\n")
        XCTAssertEqual(result.standardError, "plain-err\n")
        XCTAssertFalse(stdoutChunks.joined().contains("plain-err"))
        XCTAssertFalse(stderrChunks.joined().contains("é"))
    }

    func testStreamingDecoderEmitsMalformedPrefixPromptly() {
        // Direct behavioral test for bytes FF 4F 4B 0A: the old whole-prefix
        // strict check retained "OK\n" as a fake incomplete tail and delayed
        // valid text until a later read or flush. Only a truly incomplete
        // trailing scalar may be held.
        let decoder = StreamingUTF8Decoder()
        let chunk = decoder.decode(Data([0xFF, 0x4F, 0x4B, 0x0A]))
        XCTAssertTrue(
            chunk.contains("OK"),
            "valid ASCII after an invalid byte must emit promptly, got \(chunk.debugDescription)"
        )
        XCTAssertTrue(
            chunk.contains("�"),
            "malformed byte must surface lossily in the same chunk, got \(chunk.debugDescription)"
        )
        XCTAssertEqual(decoder.flush(), "", "complete ASCII suffix must leave nothing pending")

        // An invalid byte alone emits immediately and does not pin the next read.
        let split = StreamingUTF8Decoder()
        XCTAssertEqual(split.decode(Data([0xFF])), "�")
        XCTAssertEqual(split.decode(Data([0x4F, 0x4B, 0x0A])), "OK\n")
        XCTAssertEqual(split.flush(), "")

        // A genuinely split scalar is still held across reads, then emitted whole.
        let scalar = StreamingUTF8Decoder()
        XCTAssertEqual(scalar.decode(Data([0xC3])), "")
        XCTAssertEqual(scalar.decode(Data([0xA9])), "é")
        XCTAssertEqual(scalar.flush(), "")
    }

    func testStreamingDecoderRejectsRestrictedSecondBytesPromptly() {
        let invalidPrefixes: [[UInt8]] = [
            [0xE0, 0x80],
            [0xED, 0xA0],
            [0xF0, 0x80],
            [0xF4, 0x90],
        ]
        for prefix in invalidPrefixes {
            let decoder = StreamingUTF8Decoder()
            let chunk = decoder.decode(Data(prefix))
            XCTAssertTrue(
                chunk.contains("�"),
                "prefix \(prefix) must emit replacement promptly, got \(chunk.debugDescription)"
            )
            XCTAssertEqual(
                decoder.flush(),
                "",
                "prefix \(prefix) must leave nothing pending"
            )
        }

        // Malformed restricted prefix plus ASCII emits ASCII in the same call.
        for prefix in invalidPrefixes {
            let decoder = StreamingUTF8Decoder()
            let chunk = decoder.decode(Data(prefix + [0x41]))
            XCTAssertTrue(
                chunk.contains("�"),
                "prefix \(prefix) plus ASCII must surface replacement, got \(chunk.debugDescription)"
            )
            XCTAssertTrue(
                chunk.contains("A"),
                "prefix \(prefix) must not hold trailing ASCII, got \(chunk.debugDescription)"
            )
            XCTAssertEqual(decoder.flush(), "")
        }

        // An invalid prefix does not pin the next read.
        for prefix in invalidPrefixes {
            let decoder = StreamingUTF8Decoder()
            _ = decoder.decode(Data(prefix))
            XCTAssertEqual(decoder.decode(Data([0x42])), "B")
            XCTAssertEqual(decoder.flush(), "")
        }

        // Split restricted second bytes also emit promptly on arrival.
        let splitInvalid: [(first: [UInt8], second: [UInt8])] = [
            ([0xE0], [0x80]),
            ([0xED], [0xA0]),
            ([0xF0], [0x80]),
            ([0xF4], [0x90]),
        ]
        for pair in splitInvalid {
            let decoder = StreamingUTF8Decoder()
            XCTAssertEqual(decoder.decode(Data(pair.first)), "")
            let chunk = decoder.decode(Data(pair.second))
            XCTAssertTrue(
                chunk.contains("�"),
                "split prefix \(pair.first)+\(pair.second) must emit replacement, got \(chunk.debugDescription)"
            )
            XCTAssertEqual(decoder.flush(), "")
        }

        // Valid boundary second bytes remain pending until completed.
        let e0 = StreamingUTF8Decoder()
        XCTAssertEqual(e0.decode(Data([0xE0])), "")
        XCTAssertEqual(e0.decode(Data([0xA0])), "")
        XCTAssertEqual(e0.decode(Data([0x80])), "\u{0800}")
        XCTAssertEqual(e0.flush(), "")

        let ed = StreamingUTF8Decoder()
        XCTAssertEqual(ed.decode(Data([0xED])), "")
        XCTAssertEqual(ed.decode(Data([0x9F])), "")
        XCTAssertEqual(ed.decode(Data([0xBF])), "\u{D7FF}")
        XCTAssertEqual(ed.flush(), "")

        let f0 = StreamingUTF8Decoder()
        XCTAssertEqual(f0.decode(Data([0xF0])), "")
        XCTAssertEqual(f0.decode(Data([0x90])), "")
        XCTAssertEqual(f0.decode(Data([0x80, 0x80])), "\u{10000}")
        XCTAssertEqual(f0.flush(), "")

        let f4 = StreamingUTF8Decoder()
        XCTAssertEqual(f4.decode(Data([0xF4])), "")
        XCTAssertEqual(f4.decode(Data([0x8F])), "")
        XCTAssertEqual(f4.decode(Data([0xBF, 0xBF])), "\u{10FFFF}")
        XCTAssertEqual(f4.flush(), "")
    }

    func testTimeoutReturnsPromptlyWhenChildIgnoresSIGTERM() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 0.05, processGroups: LiveProcessGroupRegistry())
        let startedAt = ContinuousClock.now

        do {
            _ = try await runner.run(
                ExternalProcessRequest(
                    executableURL: perlURL,
                    arguments: ["-e", "$SIG{TERM}='IGNORE'; sleep 10"],
                    timeoutSeconds: 0.1
                )
            )
            XCTFail("Expected timeout")
        } catch let error as ExternalProcessError {
            XCTAssertEqual(error, .timedOut(executable: "perl", seconds: 0.1))
        }

        XCTAssertLessThan(startedAt.duration(to: .now), .seconds(1))
    }

    func testTimeoutKillsDescendantProcessGroup() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-descendant-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 0.05, processGroups: LiveProcessGroupRegistry())
        let script = """
        $child=fork();
        if ($child == 0) {
          $SIG{TERM}='IGNORE';
          open($fh, '>', $ARGV[0]) or die $!;
          print $fh $$;
          close($fh);
          sleep 10;
          exit 0;
        }
        $SIG{TERM}='IGNORE';
        sleep 10;
        """

        do {
            _ = try await runner.run(
                ExternalProcessRequest(
                    executableURL: perlURL,
                    arguments: ["-e", script, pidFile.path],
                    timeoutSeconds: 0.3
                )
            )
            XCTFail("Expected timeout")
        } catch let error as ExternalProcessError {
            XCTAssertEqual(error, .timedOut(executable: "perl", seconds: 0.3))
        }

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
        let descendantPID = try XCTUnwrap(pid_t(pidText))
        // No event says the descendant is gone: the kernel posts a process's exit before it
        // takes the process out of its group and the process table, and the reap of a
        // grandchild posts nothing, so `kill(pid, 0)` can still find it after the exit event.
        for _ in 0..<100 where kill(descendantPID, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(kill(descendantPID, 0), -1, "Descendant process survived group termination")
        XCTAssertEqual(errno, ESRCH)
    }

    func testCapturedOutputUsesBoundedRingBuffer() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let limit = 32 * 1024
        let runner = FoundationExternalProcessRunner(maximumCapturedOutputBytes: limit, processGroups: LiveProcessGroupRegistry())

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: perlURL,
                arguments: ["-e", "print 'a' x (2 * 1024 * 1024)"]
            )
        )

        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.standardOutput.utf8.count, limit)
        XCTAssertTrue(result.standardOutputWasTruncated)
    }

    func testTaskCancellationReturnsWithoutWaitingForIgnoredTERMChild() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 0.05, processGroups: LiveProcessGroupRegistry())
        let ready = TestEvent()
        let task = Task {
            try await runner.run(
                ExternalProcessRequest(
                    executableURL: perlURL,
                    arguments: ["-e", "$|=1; $SIG{TERM}='IGNORE'; print \"ready\\n\"; sleep 10"]
                ),
                onStandardOutput: { _ in ready.signal() },
                onStandardError: { _ in }
            )
        }
        try await ready.wait("the helper ignoring TERM")
        let canceledAt = ContinuousClock.now
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertLessThan(canceledAt.duration(to: .now), .seconds(1))
    }

    /// Swift concurrency / dispatch worker threads block asynchronous signals and
    /// `posix_spawn` inherits the caller's mask. The child must start with an empty
    /// mask, or the graceful SIGTERM never lands and only the SIGKILL escalation works.
    func testTaskCancellationDeliversSIGTERMBeforeKillEscalation() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-sigterm-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let groupForgotten = TestEvent()
        let registry = LiveProcessGroupRegistry(groupForgotten: { _ in groupForgotten.signal() })
        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 30, processGroups: registry)
        let ready = TestEvent()
        let task = Task.detached {
            try await runner.run(
                ExternalProcessRequest(
                    executableURL: perlURL,
                    arguments: [
                        "-e",
                        "open($fh, '>', $ARGV[0]) or die $!; print $fh $$; close($fh); $|=1; print \"ready\\n\"; sleep 60;",
                        pidFile.path
                    ]
                ),
                onStandardOutput: { _ in ready.signal() },
                onStandardError: { _ in }
            )
        }
        try await ready.wait("the helper writing its PID")
        let childPID = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)))

        task.cancel()
        _ = try? await task.value

        // The KILL escalation comes only after 30 s and the helper would sleep 60 s, so a reap
        // within the wait's bound is TERM's.
        try await groupForgotten.wait("the registry forgetting the helper's group once TERM ends it")
        XCTAssertEqual(kill(childPID, 0), -1, "SIGTERM did not reach the helper process")
        XCTAssertEqual(errno, ESRCH)
    }

    func testSignalTerminationIsTyped() async throws {
        let shellURL = URL(fileURLWithPath: "/bin/sh")
        let runner = FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: shellURL,
                arguments: ["-c", "kill -KILL $$"]
            )
        )

        XCTAssertEqual(result.exitCode, 128 + SIGKILL)
        XCTAssertEqual(result.termination, .signaled(signal: SIGKILL))
    }

    /// ADR-019: the registry holds the group of a running helper and forgets it once the
    /// helper's leader is reaped, so a later reap never signals a reused PID.
    func testLiveProcessGroupRegistryTracksRunningHelperAndForgetsFinishedOne() async throws {
        let groupsForgotten = TestEvent()
        let registry = LiveProcessGroupRegistry(groupForgotten: { _ in groupsForgotten.signal() })
        let runner = FoundationExternalProcessRunner(terminationGraceSeconds: 0.05, processGroups: registry)
        let ready = TestEvent()
        let sleeper = Task.detached {
            try await runner.run(
                ExternalProcessRequest(
                    executableURL: URL(fileURLWithPath: "/bin/sh"),
                    arguments: ["-c", "echo ready; exec /bin/sleep 30"]
                ),
                onStandardOutput: { _ in ready.signal() },
                onStandardError: { _ in }
            )
        }
        defer { sleeper.cancel() }

        // The registry records a helper's group before the runner reads its output.
        try await ready.wait("the sleeper helper running")
        let sleeperGroup = try singleLiveGroup(in: registry)
        XCTAssertEqual(kill(-sleeperGroup, 0), 0, "The registered group must be a live process group")

        let result = try await runner.run(
            ExternalProcessRequest(executableURL: URL(fileURLWithPath: "/usr/bin/true"), arguments: [])
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(registry.liveGroupIDs, [sleeperGroup], "A finished helper's group must be forgotten")

        sleeper.cancel()
        _ = try? await sleeper.value
        // The finished helper's group was forgotten first, before its run returned.
        try await groupsForgotten.wait("the registry forgetting the cancelled sleeper's group", times: 2)
        XCTAssertEqual(registry.liveGroupIDs, [], "A cancelled helper's group must be forgotten once reaped")
    }

    /// ADR-019: at app termination the reaper sends TERM, then KILL after the grace period,
    /// to every live group, including a descendant that ignores TERM, and the pending run
    /// returns a typed signal termination.
    func testReapLiveProcessGroupsKillsRunningHelperAndItsChildren() async throws {
        let perlURL = URL(fileURLWithPath: "/usr/bin/perl")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: perlURL.path))
        let pidFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("process-reap-\(UUID().uuidString).pid")
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let registry = LiveProcessGroupRegistry()
        let runner = FoundationExternalProcessRunner(processGroups: registry)
        // The descendant says "ready" once its PID file is written.
        let script = """
        $child=fork();
        if ($child == 0) {
          $SIG{TERM}='IGNORE';
          open($fh, '>', $ARGV[0]) or die $!;
          print $fh $$;
          close($fh);
          $| = 1;
          print "ready\\n";
          sleep 30;
          exit 0;
        }
        sleep 30;
        """
        let ready = TestEvent()
        let helper = Task.detached {
            try await runner.run(
                ExternalProcessRequest(executableURL: perlURL, arguments: ["-e", script, pidFile.path]),
                onStandardOutput: { _ in ready.signal() },
                onStandardError: { _ in }
            )
        }
        defer { helper.cancel() }

        // The registry records a helper's group before the runner reads its output.
        try await ready.wait("the descendant writing its PID")
        let group = try singleLiveGroup(in: registry)
        let descendantPID = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8)))

        let signalled = registry.reapLiveProcessGroups(graceSeconds: 0.2)
        XCTAssertEqual(signalled, [group])

        let result = try await helper.value
        guard case .signaled = result.termination else {
            return XCTFail("Expected a typed signal termination, got \(result.termination)")
        }

        // No event says the descendant and its group are gone: the kernel posts a process's
        // exit before it takes the process out of its group and the process table, and the
        // reap of a grandchild posts nothing (the group then answers EPERM, not ESRCH).
        let deadline = ContinuousClock.now + .seconds(5)
        while kill(-group, 0) == 0 || kill(descendantPID, 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let groupStatus = kill(-group, 0)
        let groupErrno = errno
        XCTAssertEqual(groupStatus, -1, "The helper's process group survived the reap")
        XCTAssertEqual(groupErrno, ESRCH)
        let descendantStatus = kill(descendantPID, 0)
        let descendantErrno = errno
        XCTAssertEqual(descendantStatus, -1, "The TERM-ignoring descendant survived the reap")
        XCTAssertEqual(descendantErrno, ESRCH)
        XCTAssertEqual(registry.liveGroupIDs, [])
    }

    /// A helper spawned after the reap (the app is exiting) is killed at once instead of orphaned.
    func testHelperSpawnedAfterReapIsKilledImmediately() async throws {
        let registry = LiveProcessGroupRegistry()
        XCTAssertEqual(registry.reapLiveProcessGroups(graceSeconds: 0), [])
        let runner = FoundationExternalProcessRunner(processGroups: registry)

        let result = try await runner.run(
            ExternalProcessRequest(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeoutSeconds: 10
            )
        )

        XCTAssertEqual(result.termination, .signaled(signal: SIGKILL))
        XCTAssertEqual(registry.liveGroupIDs, [])
    }

    private func singleLiveGroup(in registry: LiveProcessGroupRegistry) throws -> pid_t {
        let groups = registry.liveGroupIDs
        XCTAssertEqual(groups.count, 1, "Expected exactly one live helper group, got \(groups)")
        return try XCTUnwrap(groups.first)
    }

    func testNoShellExecutionStringsAppearInRunnerSource() throws {
        let source = try String(
            contentsOfFile: "Sources/AppCore/Services/ExternalProcessRunning.swift",
            encoding: .utf8
        )

        XCTAssertFalse(source.contains("\"/bin/sh\""))
        XCTAssertFalse(source.contains("\"sh\", \"-c\""))
        XCTAssertFalse(source.contains("shell"))
    }
}

private enum ExternalProcessRaceTestError: Error {
    case expectedTimeout
}

private final class LockedStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.withLock {
            values.append(value)
        }
    }

    func joined() -> String {
        lock.withLock {
            values.joined()
        }
    }
}
