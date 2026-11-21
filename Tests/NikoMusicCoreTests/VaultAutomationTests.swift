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
