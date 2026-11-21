import CoreTestSupport
import Foundation
import Darwin
import XCTest
@testable import NikoMusicCore

final class VaultAutomationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testVaultSwitchAndCopyReserveGateTheDoneCopy() {
        let evaluator = VaultAutomationEligibilityEvaluator()
        let gib: Int64 = 1_073_741_824
        let roomy = VaultAutomationCandidate(
            projectID: candidateID, sourceURL: URL(fileURLWithPath: "/tmp/project"),
            archiveAvailableCapacityBytes: 117 * gib, projectedArchiveBytes: 4 * gib
        )
        XCTAssertEqual(evaluator.evaluate(roomy, policy: enabledPolicy), .eligible)
        XCTAssertEqual(
            evaluator.evaluate(roomy, policy: VaultAutomationPolicy(isVaultEnabled: false)),
            .postponed(.vaultDisabled)
        )
        let tight = VaultAutomationCandidate(
            projectID: candidateID, sourceURL: roomy.sourceURL,
            archiveAvailableCapacityBytes: 8 * gib, projectedArchiveBytes: 4 * gib
        )
        XCTAssertEqual(evaluator.evaluate(tight, policy: enabledPolicy), .postponed(.insufficientArchiveCapacity))
        let unknown = VaultAutomationCandidate(
            projectID: candidateID, sourceURL: roomy.sourceURL,
            archiveAvailableCapacityBytes: nil, projectedArchiveBytes: 4 * gib
        )
        XCTAssertEqual(evaluator.evaluate(unknown, policy: enabledPolicy), .postponed(.archiveCapacityUnavailable))
    }

    func testPostponementTextsNameNoRemovedSetting() {
        let postponements: [VaultAutomationPostponement] = [
            .vaultDisabled, .invalidPolicy, .archiveCapacityUnavailable, .insufficientArchiveCapacity,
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
        let evaluator = VaultAutomationEligibilityEvaluator()
        let bytesPerGiB: Int64 = 1_073_741_824
        let availableCapacityBytes = 80 * bytesPerGiB
        let projectedProjectBytes = 21 * bytesPerGiB
        let projectedRemainingBytes = availableCapacityBytes - projectedProjectBytes
        XCTAssertEqual(projectedRemainingBytes, 59 * bytesPerGiB)
        let policy = VaultAutomationPolicy(isVaultEnabled: true, transferFreeSpaceReserveGiB: 60)
        let candidate = VaultAutomationCandidate(
            projectID: candidateID,
            sourceURL: URL(fileURLWithPath: "/tmp/projected-headroom-fixture"),
            archiveAvailableCapacityBytes: availableCapacityBytes,
            projectedArchiveBytes: projectedProjectBytes
        )

        let result = evaluator.evaluate(candidate, policy: policy)

        if case .eligible = result {
            XCTFail("80 GiB available minus 21 GiB projected must not cross a 60 GiB floor")
        }
    }

    func testEveryBusyOrUncertainActivityProbePostponesWithoutArchiving() async throws {
        let cases: [(VaultActivityStatus, VaultActivityStatus, VaultActivityStatus, VaultAutomationPostponement)] = [
            (.busy, .clear, .clear, .cubaseRunning),
            (.uncertain("cubase-probe"), .clear, .clear, .uncertainActivity("cubase-probe")),
            (.clear, .busy, .clear, .openFiles),
            (.clear, .uncertain("open-file-probe"), .clear, .uncertainActivity("open-file-probe")),
            (.clear, .clear, .busy, .recentWriteActivity),
            (.clear, .clear, .uncertain("write-probe"), .uncertainActivity("write-probe"))
        ]

        for (cubase, openFiles, writes, expected) in cases {
            let archiver = RecordingAutomaticArchiver()
            let fixedNow = now
            let scheduler = VaultAutomationScheduler(
                policy: enabledPolicy,
                activityProbe: FixedActivityProbe(cubase: cubase, openFiles: openFiles, writes: writes),
                archiver: archiver,
                removesActiveCopy: true,
                now: { fixedNow }
            )

            let results = try await scheduler.run(candidates: [candidate()])

            XCTAssertEqual(results, [.postponed(candidateID, expected)])
            let archiveCalls = await archiver.archiveCallCount()
            let removalCalls = await archiver.removalCallCount()
            XCTAssertEqual(archiveCalls, 0)
            XCTAssertEqual(removalCalls, 0)
        }
    }

    func testActivityBecomingBusyAfterCopyRetainsActiveCopy() async throws {
        let archiver = RecordingAutomaticArchiver()
        let probe = SequencedActivityProbe(cubase: [.clear, .busy], openFiles: [.clear], writes: [.clear])
        let fixedNow = now
        let scheduler = VaultAutomationScheduler(
            policy: enabledPolicy,
            activityProbe: probe,
            archiver: archiver,
            removesActiveCopy: true,
            now: { fixedNow }
        )

        let results = try await scheduler.run(candidates: [candidate()])

        XCTAssertEqual(results, [.postponed(candidateID, .cubaseRunning)])
        let archiveCalls = await archiver.archiveCallCount()
        let removalCalls = await archiver.removalCallCount()
        XCTAssertEqual(archiveCalls, 1)
        XCTAssertEqual(removalCalls, 0)
    }

    func testCopyOnlyRunKeepsTheActiveCopyWithoutProbingAgain() async throws {
        let archiver = RecordingAutomaticArchiver()
        let probe = SequencedActivityProbe(cubase: [.clear, .busy], openFiles: [.clear], writes: [.clear])
        let fixedNow = now
        let scheduler = VaultAutomationScheduler(
            policy: enabledPolicy,
            activityProbe: probe,
            archiver: archiver,
            removesActiveCopy: false,
            now: { fixedNow }
        )

        let results = try await scheduler.run(candidates: [candidate()])

        guard case let .archived(projectID, record) = results.first else {
            return XCTFail("Expected a copy-only archive, got \(results)")
        }
        XCTAssertEqual(projectID, candidateID)
        XCTAssertEqual(record.state, .archiveVerified)
        let archiveCalls = await archiver.archiveCallCount()
        let removalCalls = await archiver.removalCallCount()
        XCTAssertEqual(archiveCalls, 1)
        XCTAssertEqual(removalCalls, 0)
    }

    func testStoppedArchiveIsRethrownAndFailuresUseLocalizedCopy() async throws {
        let fixedNow = now
        let stops: [any Error] = [CancellationError(), VaultTransferInterruption()]
        for stop in stops {
            let archiver = ThrowingAutomaticArchiver(error: stop)
            let scheduler = VaultAutomationScheduler(
                policy: enabledPolicy,
                activityProbe: FixedActivityProbe(cubase: .clear, openFiles: .clear, writes: .clear),
                archiver: archiver,
                removesActiveCopy: true,
                now: { fixedNow }
            )
            do {
                let results = try await scheduler.run(candidates: [
                    candidate(), candidate()
                ])
                XCTFail("Expected \(stop) to be rethrown, got \(results)")
            } catch {
                XCTAssertEqual(String(describing: type(of: error)), String(describing: type(of: stop)))
            }
            let archiveCalls = await archiver.archiveCallCount()
            XCTAssertEqual(archiveCalls, 1)
        }

        let failing = ThrowingAutomaticArchiver(error: LocalVaultTransferError.sourceMutated)
        let scheduler = VaultAutomationScheduler(
            policy: enabledPolicy,
            activityProbe: FixedActivityProbe(cubase: .clear, openFiles: .clear, writes: .clear),
            archiver: failing,
            removesActiveCopy: true,
            now: { fixedNow }
        )
        let results = try await scheduler.run(candidates: [candidate()])
        guard case let .failed(failure) = results.first else {
            return XCTFail("Expected a failure, got \(results)")
        }
        XCTAssertEqual(failure.message, LocalVaultTransferError.sourceMutated.errorDescription)
        XCTAssertNotEqual(failure.message, "sourceMutated")
    }

    func testUnattendedFixtureAutomationArchivesAndRemovesActiveOnlyAfterPersistedVerification() async throws {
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
        let fixedNow = now
        let scheduler = VaultAutomationScheduler(
            policy: enabledPolicy,
            activityProbe: FixedActivityProbe(cubase: .clear, openFiles: .clear, writes: .clear),
            archiver: engine,
            removesActiveCopy: true,
            now: { fixedNow }
        )

        let results = try await scheduler.run(candidates: [
            VaultAutomationCandidate(
                projectID: candidateID,
                sourceURL: fixture.source,
                archiveAvailableCapacityBytes: 500 * 1_073_741_824,
                projectedArchiveBytes: 1_073_741_824
            )
        ])

        guard case let .archived(projectID, record) = results.first else {
            return XCTFail("Expected unattended archive success, got \(results)")
        }
        XCTAssertEqual(projectID, candidateID)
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
            // The command marks that it runs, then becomes `sleep 10` in the same process.
            await runner.status(
                executable: shell,
                arguments: ["-c", ": > \"$1\"; exec /bin/sleep 10", "sh", running.path],
                timeout: 10
            )
        }
        try await waitUntilFileExists("the command to run", at: running)
        let cancelledAt = ContinuousClock.now
        task.cancel()

        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertLessThan(cancelledAt.duration(to: .now), .seconds(1))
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

    private var enabledPolicy: VaultAutomationPolicy {
        VaultAutomationPolicy(isVaultEnabled: true)
    }

    private func candidate() -> VaultAutomationCandidate {
        VaultAutomationCandidate(
            projectID: candidateID,
            sourceURL: URL(fileURLWithPath: "/tmp/fixture-project"),
            archiveAvailableCapacityBytes: 500 * 1_073_741_824,
            projectedArchiveBytes: 1_073_741_824
        )
    }
}

private struct FixedActivityProbe: VaultAutomationActivityProbing {
    let cubase: VaultActivityStatus
    let openFiles: VaultActivityStatus
    let writes: VaultActivityStatus

    func cubaseStatus() async -> VaultActivityStatus { cubase }
    func openFileStatus(in projectURL: URL) async -> VaultActivityStatus { openFiles }
    func writeActivityStatus(in projectURL: URL, since: Date) async -> VaultActivityStatus { writes }
}

private actor SequencedActivityProbe: VaultAutomationActivityProbing {
    private var cubase: [VaultActivityStatus]
    private var openFiles: [VaultActivityStatus]
    private var writes: [VaultActivityStatus]

    init(cubase: [VaultActivityStatus], openFiles: [VaultActivityStatus], writes: [VaultActivityStatus]) {
        self.cubase = cubase
        self.openFiles = openFiles
        self.writes = writes
    }

    func cubaseStatus() async -> VaultActivityStatus { cubase.removeFirst() }
    func openFileStatus(in projectURL: URL) async -> VaultActivityStatus { openFiles.removeFirst() }
    func writeActivityStatus(in projectURL: URL, since: Date) async -> VaultActivityStatus { writes.removeFirst() }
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

private actor RecordingAutomaticArchiver: VaultAutomaticArchiving {
    private var archiveCalls = 0
    private var removalCalls = 0

    func archive(projectID: ProjectID, sourceURL: URL) async throws -> VaultTransferRecord {
        archiveCalls += 1
        var record = VaultTransferRecord(
            projectID: projectID,
            sourceURL: sourceURL,
            stagingURL: URL(fileURLWithPath: "/tmp/staging"),
            destinationURL: URL(fileURLWithPath: "/tmp/archive")
        )
        record.plantJournalState(.archiveVerified)
        return record
    }

    func removeActiveCopy(after archivedRecord: VaultTransferRecord) async throws -> VaultTransferRecord {
        removalCalls += 1
        var record = archivedRecord
        record.plantJournalState(.archivedLocal)
        return record
    }

    func archiveCallCount() -> Int { archiveCalls }
    func removalCallCount() -> Int { removalCalls }
}

private actor ThrowingAutomaticArchiver: VaultAutomaticArchiving {
    private let error: any Error
    private var archiveCalls = 0

    init(error: any Error) {
        self.error = error
    }

    func archive(projectID: ProjectID, sourceURL: URL) async throws -> VaultTransferRecord {
        archiveCalls += 1
        throw error
    }

    func removeActiveCopy(after archivedRecord: VaultTransferRecord) async throws -> VaultTransferRecord {
        throw error
    }

    func archiveCallCount() -> Int { archiveCalls }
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
