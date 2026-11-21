import AppCore
import CoreTestSupport
import Foundation
import XCTest
@testable import FeatureAudioRecorder

final class CoreAudioTapAdapterStateTests: XCTestCase {
    func testThresholdBurstTriggersExactlyOneStopAndOneStreamFinish() async throws {
        let session = CountingStopSession()
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adapter_threshold_\(UUID().uuidString).wav")
        let stream = try await adapter.startRecording(
            outputURL: outputURL,
            preset: .cubaseDefault,
            maxDuration: 1
        )
        let probe = StreamProbe()
        let consumeTask = Task {
            for await _ in stream {
                probe.levelReceived.signal()
            }
            probe.finished.signal()
        }

        session.emitThresholdBurst(count: 100)
        try await probe.finished.wait("the level stream to finish after the auto stop")
        let result = try await adapter.stopRecording()
        _ = await consumeTask.value
        let finishCount = probe.finished.count

        XCTAssertEqual(session.stopCallCount, 1)
        XCTAssertEqual(finishCount, 1)
        XCTAssertEqual(result.outputURL, outputURL)
        XCTAssertFalse(adapter.recording)
    }

    func testLevelStreamCoalescesToLatestValueWhenConsumerFallsBehind() async throws {
        let session = CountingStopSession()
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adapter_levels_\(UUID().uuidString).wav")
        let stream = try await adapter.startRecording(
            outputURL: outputURL,
            preset: .cubaseDefault,
            maxDuration: nil
        )

        // Do not start consuming until after a burst, as a busy main actor would behave.
        session.emitLevelBurst(count: 100)
        _ = try await adapter.stopRecording()

        var receivedElapsedTimes: [TimeInterval] = []
        for await level in stream {
            receivedElapsedTimes.append(level.elapsedTime)
        }

        XCTAssertEqual(receivedElapsedTimes, [100])
    }

    func testManualAndAutomaticStopsShareOneInFlightResult() async throws {
        let releaseStop = TestEvent()
        let session = CountingStopSession(holdingStopUntil: releaseStop)
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("adapter_stop_race_\(UUID().uuidString).wav")
        _ = try await adapter.startRecording(
            outputURL: outputURL,
            preset: .cubaseDefault,
            maxDuration: 1
        )

        let callers = TestEvent()
        let resultsTask = Task {
            try await withThrowingTaskGroup(of: RecorderResult.self) { group in
                for _ in 0..<20 {
                    group.addTask {
                        callers.signal()
                        return try await adapter.stopRecording()
                    }
                }
                var results: [RecorderResult] = []
                for try await result in group {
                    results.append(result)
                }
                return results
            }
        }
        session.emitThresholdBurst(count: 100)
        // The one stop holds in the session until every caller has asked to stop.
        try await session.stopEntered.wait("the first stop to reach the session")
        try await callers.wait("all twenty manual stops", times: 20)
        releaseStop.signal()
        let results = try await resultsTask.value

        XCTAssertEqual(results.count, 20)
        XCTAssertTrue(results.allSatisfy { $0.outputURL == outputURL })
        XCTAssertEqual(session.stopCallCount, 1)
    }

    func testStartFailureRemovesPartialOutputAndResetsState() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("adapter_partial_\(UUID().uuidString).wav")
        let session = FailingStartSession()
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })

        do {
            _ = try await adapter.startRecording(outputURL: outputURL, preset: .cubaseDefault, maxDuration: nil)
            XCTFail("Expected start failure")
        } catch RecorderError.apiError(let message) {
            XCTAssertEqual(message, "forced start failure")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(adapter.recording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertTrue(session.didStart)
    }

    func testStopFailureResetsStateAndFinishesLevelStream() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("adapter_stop_failure_\(UUID().uuidString).wav")
        let session = StopFailingSession()
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let probe = StreamProbe()

        let stream = try await adapter.startRecording(outputURL: outputURL, preset: .cubaseDefault, maxDuration: nil)
        let consumeTask = Task {
            for await _ in stream {
                probe.levelReceived.signal()
            }
            probe.finished.signal()
        }
        defer { consumeTask.cancel() }

        try await probe.levelReceived.wait("the first level")
        XCTAssertTrue(adapter.recording)

        do {
            _ = try await adapter.stopRecording()
            XCTFail("Expected stop failure")
        } catch RecorderError.apiError(let message) {
            XCTAssertEqual(message, "forced stop failure")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertFalse(adapter.recording)
        try await probe.finished.wait("the level stream to finish after the failed stop")
    }

    func testAutoStopFailureIsReportedOnceByNextStop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("adapter_auto_stop_failure_\(UUID().uuidString).wav")
        let session = StopFailingSession(elapsedTime: 1)
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let probe = StreamProbe()

        let stream = try await adapter.startRecording(outputURL: outputURL, preset: .cubaseDefault, maxDuration: 1)
        let consumeTask = Task {
            for await _ in stream {
                probe.levelReceived.signal()
            }
            probe.finished.signal()
        }
        defer { consumeTask.cancel() }

        try await probe.finished.wait("the level stream to finish after the auto stop")
        XCTAssertFalse(adapter.recording)

        do {
            _ = try await adapter.stopRecording()
            XCTFail("Expected stop failure")
        } catch RecorderError.apiError(let message) {
            XCTAssertEqual(message, "forced stop failure")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        do {
            _ = try await adapter.stopRecording()
            XCTFail("Expected no active recording")
        } catch RecorderError.apiError(let message) {
            XCTAssertEqual(message, "No active recording")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }
}

private final class FailingStartSession: SystemAudioRecordingSession, @unchecked Sendable {
    private(set) var didStart = false

    func start(
        outputURL: URL,
        preset: AudioPreset,
        maxDuration: TimeInterval?,
        onLevel: @escaping @Sendable (RecorderAudioLevel) -> Void,
        onEnded: @escaping @Sendable () -> Void
    ) async throws {
        didStart = true
        try Data("partial".utf8).write(to: outputURL)
        throw RecorderError.apiError("forced start failure")
    }

    func stop() async throws -> RecorderResult {
        throw RecorderError.apiError("unexpected stop")
    }
}

private final class StopFailingSession: SystemAudioRecordingSession, @unchecked Sendable {
    private let elapsedTime: TimeInterval

    init(elapsedTime: TimeInterval = 0.1) {
        self.elapsedTime = elapsedTime
    }

    func start(
        outputURL: URL,
        preset: AudioPreset,
        maxDuration: TimeInterval?,
        onLevel: @escaping @Sendable (RecorderAudioLevel) -> Void,
        onEnded: @escaping @Sendable () -> Void
    ) async throws {
        onLevel(RecorderAudioLevel(peak: 0.5, average: 0.25, elapsedTime: elapsedTime))
    }

    func stop() async throws -> RecorderResult {
        throw RecorderError.apiError("forced stop failure")
    }
}

/// What the test's consumer saw of the adapter's level stream.
private struct StreamProbe: Sendable {
    let levelReceived = TestEvent()
    let finished = TestEvent()
}

private final class CountingStopSession: SystemAudioRecordingSession, @unchecked Sendable {
    private let lock = NSLock()
    private let stopRelease: TestEvent?
    private var levelHandler: (@Sendable (RecorderAudioLevel) -> Void)?
    private var outputURL: URL?
    private var _stopCallCount = 0
    /// Signals each `stop()` call as it reaches the session.
    let stopEntered = TestEvent()

    /// With `stopRelease`, `stop()` holds until the test signals it.
    init(holdingStopUntil stopRelease: TestEvent? = nil) {
        self.stopRelease = stopRelease
    }

    var stopCallCount: Int {
        lock.withLock { _stopCallCount }
    }

    func start(
        outputURL: URL,
        preset: AudioPreset,
        maxDuration: TimeInterval?,
        onLevel: @escaping @Sendable (RecorderAudioLevel) -> Void,
        onEnded: @escaping @Sendable () -> Void
    ) async throws {
        lock.withLock {
            self.outputURL = outputURL
            levelHandler = onLevel
        }
    }

    func emitThresholdBurst(count: Int) {
        let handler = lock.withLock { levelHandler }
        for _ in 0..<count {
            handler?(RecorderAudioLevel(peak: 0.8, average: 0.4, elapsedTime: 1))
        }
    }

    func emitLevelBurst(count: Int) {
        let handler = lock.withLock { levelHandler }
        for elapsedTime in 1...count {
            handler?(
                RecorderAudioLevel(
                    peak: 0.8,
                    average: 0.4,
                    elapsedTime: TimeInterval(elapsedTime)
                )
            )
        }
    }

    func stop() async throws -> RecorderResult {
        let url = lock.withLock { () -> URL? in
            _stopCallCount += 1
            return outputURL
        }
        stopEntered.signal()
        await stopRelease?.parkUntilSignaled()
        guard let url else {
            throw RecorderError.apiError("Missing output URL")
        }
        return RecorderResult(
            outputURL: url,
            duration: 1,
            sampleRate: 44_100,
            bitDepth: 24,
            channelCount: 2,
            frameCount: 44_100
        )
    }
}
