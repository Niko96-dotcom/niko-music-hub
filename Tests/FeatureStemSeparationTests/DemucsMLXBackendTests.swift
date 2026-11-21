import AppCore
import CoreTestSupport
import FeatureStemSeparation
import Foundation
import XCTest

final class DemucsMLXBackendTests: XCTestCase {

    func testSeparate_success_publishesProgressAndReturnsStems() async throws {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: ["Loading model", "10%", "50%", "100%", "Done"],
            errorLines: ["Tracks: 25%|██ | 1/4 [00:01<00:03, 1track/s]", "unrecognized terminal chatter"],
            filesToWrite: [
                (outputFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("drums.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("bass.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("other.wav"), StemAudioFixture.wavData)
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let progressCollector = ProgressCollector()
        let messages = MessageCollector()
        let result = await backend.separate(request: request) { progress, message in
            if let message { messages.add(message) }
            progressCollector.add(progress)
        }
        let progressValues = progressCollector.values

        guard case .success(let folder, let stems) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        XCTAssertEqual(folder, outputFolder)
        XCTAssertEqual(stems.count, 4)
        // The fake replays all stdout before stderr, so stderr's 25% arrives after
        // 100%; progress never moves backwards, so it must not appear.
        XCTAssertFalse(progressValues.contains(0.25))
        XCTAssertEqual(progressValues, progressValues.sorted())
        XCTAssertFalse(messages.messages.contains { $0.contains("stderr:") || $0.contains("track/s") || $0.contains("chatter") })
        XCTAssertTrue(progressValues.contains(0.1))
        XCTAssertTrue(progressValues.contains(0.5))
        XCTAssertTrue(progressValues.contains(1.0))
    }

    func testSeparate_success_scansCurrentDemucsNestedOutputLayout() async throws {
        let outputFolder = makeOutputFolder()
        let inputURL = URL(fileURLWithPath: "/Users/music/input.wav")
        let nestedFolder = outputFolder.appendingPathComponent("input", isDirectory: true)
        let request = StemSeparationBackendRequest(
            inputURL: inputURL,
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: ["Done"],
            errorLines: [],
            filesToWrite: [
                (nestedFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData),
                (nestedFolder.appendingPathComponent("drums.wav"), StemAudioFixture.wavData),
                (nestedFolder.appendingPathComponent("bass.wav"), StemAudioFixture.wavData),
                (nestedFolder.appendingPathComponent("other.wav"), StemAudioFixture.wavData)
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        guard case .success(let folder, let stems) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        XCTAssertEqual(folder, nestedFolder)
        XCTAssertEqual(stems.count, 4)
    }

    func testSeparate_canceled_returnsCanceledAndDoesNotPublishStems() async throws {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: ["10%", "20%"],
            errorLines: [],
            filesToWrite: [(outputFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData)],
            cancellationPoint: 0
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let finished = TestEvent()
        let task = Task {
            let result = await backend.separate(request: request) { _, _ in }
            finished.signal()
            return result
        }
        try await runner.reachedCancellationPoint.wait("the demucs process at its cancellation point")
        backend.cancel()
        do {
            try await finished.wait("the canceled separation's end")
        } catch {
            // Keep a regression failure from leaving the fake parked at its cancellation point.
            task.cancel()
            throw error
        }
        let result = await task.value

        XCTAssertEqual(result, .canceled)
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: outputFolder.path)) ?? []
        XCTAssertTrue(contents.isEmpty)
    }

    func testSeparate_rejectsSecondOperationWhileFirstProcessIsActive() async throws {
        let firstOutput = makeOutputFolder()
        let secondOutput = makeOutputFolder()
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = BlockingConcurrentRunner()
        let backend = makeBackend(settings: settings, runner: runner)
        let firstRequest = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/first.wav"),
            outputFolderURL: firstOutput,
            preset: .fast4
        )
        let secondRequest = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/second.wav"),
            outputFolderURL: secondOutput,
            preset: .fast4
        )

        let firstTask = Task {
            await backend.separate(request: firstRequest) { _, _ in }
        }
        try await runner.invoked.wait("the first demucs process")
        XCTAssertEqual(runner.invocationCount, 1)

        let secondReturned = TestEvent()
        let secondTask = Task {
            let result = await backend.separate(request: secondRequest) { _, _ in }
            secondReturned.signal()
            return result
        }
        do {
            try await secondReturned.wait("the second separation's refusal")
        } catch {
            // A regression that started a second process blocks it; release every call so
            // the test leaves no intentionally blocked task behind.
            runner.releaseAll()
            throw error
        }

        let capturedSecondResult = await secondTask.value
        XCTAssertEqual(runner.invocationCount, 1)
        XCTAssertEqual(capturedSecondResult, .failed(message: "A stem separation is already running."))

        // Release every call even if a regression started a second process, so the test
        // leaves no intentionally blocked task behind before recording its failure.
        runner.releaseAll()
        _ = await firstTask.value
        _ = await secondTask.value
    }

    func testSeparate_missingExecutable_returnsFailed() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings()
        let emptyLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let backend = DemucsMLXBackend(
            settings: settings,
            commandBuilder: DemucsMLXCommandBuilder(locator: emptyLocator),
            runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )

        let result = await backend.separate(request: request) { _, _ in }

        guard case let .failed(message, _) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertEqual(message, StemSeparationHelperCopy.missingBody)
    }

    func testSeparate_missingExecutable_returnsHelperUnavailableReason() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings()
        let emptyLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let backend = DemucsMLXBackend(
            settings: settings,
            commandBuilder: DemucsMLXCommandBuilder(locator: emptyLocator),
            runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )

        let result = await backend.separate(request: request) { _, _ in }

        guard case let .failed(_, reason) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertEqual(reason, .helperUnavailable)
    }

    func testSeparate_unreadableSettings_refusesInsteadOfUsingDefaultHelperPaths() async {
        struct Unreadable: Error {}
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let backend = DemucsMLXBackend(
            commandBuilder: DemucsMLXCommandBuilder(locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: []
            )),
            runner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            settingsProvider: { throw Unreadable() }
        )

        let result = await backend.separate(request: request) { _, _ in }

        XCTAssertEqual(result, .failed(message: StemSeparationHelperCopy.settingsUnreadable))
        XCTAssertNil(backend.configuredDemucsURL)
    }

    func testSeparate_nonzeroExit_returnsFailedWithStderr() async {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 1,
            outputLines: ["Loading model"],
            errorLines: ["ModelDownloadError: could not fetch weights"]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        guard case let .failed(message, _) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("could not fetch weights"))
    }

    func testSeparate_nonzeroExit_showsPlainSentenceWithLastCauseLineOnly() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 1,
            outputLines: [],
            errorLines: [
                "Downloading model weights...",
                "Tracks: 25%|██ | 1/4 [00:01<00:03, 1track/s]",
                "Traceback (most recent call last):",
                "  File \"/Users/niko/.venv/demucs_mlx/model.py\", line 88, in load_model",
                "ModelDownloadError: could not fetch weights",
                "Tracks: 50%|████ | 2/4 [00:02<00:02, 1track/s]"
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        XCTAssertEqual(result, .failed(
            message: "Stem separation failed (demucs-mlx exit code 1): ModelDownloadError: could not fetch weights"
        ))
    }

    func testSeparate_nonzeroExit_keepsExceptionLineThatMentionsAPhaseWord() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 1,
            outputLines: [],
            errorLines: [
                "Traceback (most recent call last):",
                "  File \"\(NSHomeDirectory())/.venv/demucs_mlx/model.py\", line 88, in load_model",
                "RuntimeError: error loading model weights from \(NSHomeDirectory())/.cache/htdemucs"
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        XCTAssertEqual(result, .failed(
            message: "Stem separation failed (demucs-mlx exit code 1): "
                + "RuntimeError: error loading model weights from ~/.cache/htdemucs"
        ))
    }

    func testSeparate_nonzeroExitWithOnlyProgressOutput_showsPlainSentence() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(exitCode: 2, outputLines: [], errorLines: ["10%", "40%"])
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        XCTAssertEqual(result, .failed(message: "Stem separation failed (demucs-mlx exit code 2)."))
    }

    func testSeparate_unexpectedOutputLayout_returnsFailed() async {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: ["Done"],
            errorLines: [],
            filesToWrite: [(outputFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData)]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let result = await backend.separate(request: request) { _, _ in }

        guard case let .failed(message, _) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("Missing stems"))
    }

    func testSeparate_elapsedTimeInMessages() async {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: ["50%"],
            errorLines: [],
            filesToWrite: [
                (outputFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("drums.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("bass.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("other.wav"), StemAudioFixture.wavData)
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let messageCollector = MessageCollector()
        _ = await backend.separate(request: request) { _, message in
            if let message { messageCollector.add(message) }
        }
        let messages = messageCollector.messages

        XCTAssertTrue(messages.contains { $0.contains("elapsed") })
    }

    func testSeparate_modelDownloadIsOwnPhaseAndPathPercentIsNotProgress() async {
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: makeOutputFolder(),
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = FakeStreamingRunner(
            exitCode: 0,
            outputLines: [
                "Loading model htdemucs...",
                "Downloading model weights...",
                "25%",
                "100%",
                "Separating track /Users/music/Song 100%.wav",
                "0%",
                "50%"
            ],
            errorLines: []
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let progressCollector = ProgressCollector()
        let messages = MessageCollector()
        _ = await backend.separate(request: request) { progress, message in
            progressCollector.add(progress)
            messages.add(message ?? "")
        }

        XCTAssertEqual(progressCollector.values, [0, 0, 0.25, 1.0, 0, 0, 0.5])
        let phases = messages.messages.map { $0.components(separatedBy: " | ").first ?? "" }
        XCTAssertEqual(phases, [
            "Loading model…",
            "Downloading model…",
            "Downloading model…",
            "Downloading model…",
            "Separating stems…",
            "Separating stems…",
            "Separating stems…"
        ])
    }

    func testSeparate_chunkWithCarriageReturns_reportsEachUpdateWithoutRegression() async throws {
        let outputFolder = makeOutputFolder()
        let request = StemSeparationBackendRequest(
            inputURL: URL(fileURLWithPath: "/Users/music/input.wav"),
            outputFolderURL: outputFolder,
            preset: .fast4
        )
        let settings = HelperToolSettings(demucsMlx: URL(fileURLWithPath: "/usr/local/bin/demucs-mlx"))
        let runner = ChunkStreamingRunner(
            exitCode: 0,
            chunks: ["Tracks:  10%|█\rTracks:  40%|██\r", "Writing vocals.wav\n"],
            filesToWrite: [
                (outputFolder.appendingPathComponent("vocals.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("drums.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("bass.wav"), StemAudioFixture.wavData),
                (outputFolder.appendingPathComponent("other.wav"), StemAudioFixture.wavData)
            ]
        )
        let backend = makeBackend(settings: settings, runner: runner)

        let progressCollector = ProgressCollector()
        let result = await backend.separate(request: request) { progress, _ in
            progressCollector.add(progress)
        }
        guard case .success = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        let values = progressCollector.values
        XCTAssertFalse(values.contains { $0 < 0 })
        XCTAssertTrue(values.contains(0.1))
        XCTAssertTrue(values.contains(0.4))
        // The "Writing" phase carries no percentage; it must repeat the last
        // known fraction instead of jumping back to 0 or -1.
        XCTAssertTrue(values.count >= 3)
        XCTAssertEqual(values.last, 0.4)
        var maxSoFar = 0.0
        for value in values {
            XCTAssertTrue(value >= maxSoFar - 1e-9)
            maxSoFar = max(maxSoFar, value)
        }
    }
}

private func makeBackend(settings: HelperToolSettings, runner: any StreamingExternalProcessRunning) -> DemucsMLXBackend {
    let executables: Set<String> = settings.demucsMlx.map { [$0.path] } ?? []
    let locator = HelperToolLocator(
        managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
        systemDirectories: [],
        isExecutable: { executables.contains($0) }
    )
    let commandBuilder = DemucsMLXCommandBuilder(locator: locator)
    return DemucsMLXBackend(
        settings: settings,
        commandBuilder: commandBuilder,
        runner: runner
    )
}

private func makeOutputFolder() -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private final class ProgressCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var values: [Double] = []
    func add(_ value: Double) { lock.withLock { values.append(value) } }
}

private final class MessageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var messages: [String] = []
    func add(_ message: String) { lock.withLock { messages.append(message) } }
}

private final class BlockingConcurrentRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: CheckedContinuation<ExternalProcessResult, any Error>] = [:]
    private var invocationTotal = 0
    private var wasReleased = false
    /// Signaled at each process start.
    let invoked = TestEvent()

    var invocationCount: Int { lock.withLock { invocationTotal } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        try await run(request, onStandardOutput: { _ in }, onStandardError: { _ in })
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        lock.withLock { invocationTotal += 1 }
        invoked.signal()
        let invocationID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            let releaseImmediately = lock.withLock { () -> Bool in
                guard !wasReleased else { return true }
                continuations[invocationID] = continuation
                return false
            }
            if releaseImmediately {
                continuation.resume(returning: Self.releasedResult)
            }
        }
    }

    func releaseAll() {
        let stored = lock.withLock { () -> [CheckedContinuation<ExternalProcessResult, any Error>] in
            wasReleased = true
            let stored = Array(continuations.values)
            continuations.removeAll()
            return stored
        }
        stored.forEach { $0.resume(returning: Self.releasedResult) }
    }

    private static let releasedResult = ExternalProcessResult(
        exitCode: 1,
        standardOutput: "",
        standardError: "stopped by test"
    )
}

private final class FakeStreamingRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    private let exitCode: Int32
    private let outputLines: [String]
    private let errorLines: [String]
    private let filesToWrite: [(URL, Data)]
    /// Before this output line the fake parks until its task is cancelled.
    private let cancellationPoint: Int?
    /// Signaled when the fake parks at its cancellation point.
    let reachedCancellationPoint = TestEvent()

    init(
        exitCode: Int32,
        outputLines: [String],
        errorLines: [String],
        filesToWrite: [(URL, Data)] = [],
        cancellationPoint: Int? = nil
    ) {
        self.exitCode = exitCode
        self.outputLines = outputLines
        self.errorLines = errorLines
        self.filesToWrite = filesToWrite
        self.cancellationPoint = cancellationPoint
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        try await run(request, onStandardOutput: { _ in }, onStandardError: { _ in })
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        if let cancellationPoint, cancellationPoint == 0 {
            reachedCancellationPoint.signal()
            try await runUntilCancelled()
        }

        for (index, line) in outputLines.enumerated() {
            try Task.checkCancellation()
            onStandardOutput(line + "\n")
            if let cancellationPoint, cancellationPoint == index + 1 {
                reachedCancellationPoint.signal()
                try await runUntilCancelled()
            }
        }

        for line in errorLines {
            try Task.checkCancellation()
            onStandardError(line + "\n")
        }

        for (url, data) in filesToWrite {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: data)
        }

        var combinedOutput = outputLines.joined(separator: "\n")
        if !combinedOutput.isEmpty { combinedOutput += "\n" }
        var combinedError = errorLines.joined(separator: "\n")
        if !combinedError.isEmpty { combinedError += "\n" }

        return ExternalProcessResult(
            exitCode: exitCode,
            standardOutput: combinedOutput,
            standardError: combinedError
        )
    }
}

private final class ChunkStreamingRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    private let exitCode: Int32
    private let chunks: [String]
    private let filesToWrite: [(URL, Data)]

    init(exitCode: Int32, chunks: [String], filesToWrite: [(URL, Data)] = []) {
        self.exitCode = exitCode
        self.chunks = chunks
        self.filesToWrite = filesToWrite
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        try await run(request, onStandardOutput: { _ in }, onStandardError: { _ in })
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        for chunk in chunks {
            try Task.checkCancellation()
            onStandardOutput(chunk)
        }
        for (url, data) in filesToWrite {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: data)
        }
        return ExternalProcessResult(
            exitCode: exitCode,
            standardOutput: chunks.joined(),
            standardError: ""
        )
    }
}
