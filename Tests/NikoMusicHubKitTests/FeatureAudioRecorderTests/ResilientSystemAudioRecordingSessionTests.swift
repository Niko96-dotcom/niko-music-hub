@testable import NikoMusicHubKit
import AVFAudio
import Combine
import CoreTestSupport
import HubTestSupport
import XCTest

final class ResilientSystemAudioRecordingSessionTests: XCTestCase {
    func testFirstHealthyBufferCompletesStartup() async throws {
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertEqual(result.diagnostics?.startAttemptCount, 1)
        XCTAssertEqual(core.startCount, 1)
    }

    func testStructuralNoDataRetriesOnce() async throws {
        let first = FakeRecorderBackend(behavior: .structuralNoData)
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(first.stopCount, 1)
        XCTAssertEqual(second.startCount, 1)
        XCTAssertEqual(result.diagnostics?.coreAudioRebuildCount, 1)
        XCTAssertEqual(result.diagnostics?.startupTimeoutCount, 1)
    }

    func testTwoFailedStartsReturnNoAudioCapturedNotAPermissionClaim() async throws {
        let first = FakeRecorderBackend(behavior: .structuralNoData)
        let second = FakeRecorderBackend(behavior: .startFailure)
        let third = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second, third])
        let url = temporaryWAV()

        do {
            try await start(session, url: url)
            XCTFail("Expected terminal no-audio failure")
        } catch RecorderError.noAudioCaptured(let message) {
            XCTAssertTrue(message.contains("Core Audio readiness timeout"), message)
            XCTAssertTrue(message.contains("Core Audio start: "), message)
            XCTAssertTrue(message.contains("Screen & System Audio Recording"), message)
        }
        XCTAssertEqual(third.startCount, 0, "exactly two attempts")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStopDuringStartupCancelsTheRetry() async throws {
        let started = expectation(description: "first backend started")
        let first = FakeRecorderBackend(behavior: .waitForExternalPCM, onStart: {
            started.fulfill()
        })
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second], timeout: .seconds(5))
        let url = temporaryWAV()

        let startTask = Task {
            try await session.start(
                outputURL: url,
                preset: .cubaseDefault,
                maxDuration: nil,
                onLevel: { _ in },
                onEnded: {}
            )
        }
        await fulfillment(of: [started], timeout: 1)
        await session.cancelStart()
        do {
            try await startTask.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // expected
        }

        XCTAssertEqual(first.stopCount, 1)
        XCTAssertEqual(second.startCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testASecondCancelDuringStartupWaitsForTheFirstOnesDeviceStop() async throws {
        // The first Cancel takes the tap and is still stopping its device. A second one
        // finds no tap to take; it must not return while the device still runs.
        let started = expectation(description: "first backend started")
        let stopEntered = expectation(description: "the first stop reached the backend")
        let stopLatch = FirstStopLatch(onEnter: { stopEntered.fulfill() })
        let backend = FakeRecorderBackend(
            behavior: .waitForExternalPCM,
            onStart: { started.fulfill() },
            onStop: { await stopLatch.holdFirstStop() }
        )
        let session = makeSession(core: [backend], timeout: .seconds(5))
        let url = temporaryWAV()
        let startTask = Task {
            try await session.start(outputURL: url, preset: .cubaseDefault, maxDuration: nil, onLevel: { _ in }, onEnded: {})
        }
        await fulfillment(of: [started], timeout: 1)

        let firstCancel = Task { await session.cancelStart() }
        await fulfillment(of: [stopEntered], timeout: 1)
        let secondReturned = LockedCounter()
        let secondCancel = Task {
            await session.cancelStart()
            secondReturned.increment()
        }
        // Proves a negative: the second Cancel has nothing else to wait for.
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(secondReturned.value, 0, "the second Cancel returned while the device was still stopping")

        stopLatch.release()
        await firstCancel.value
        await secondCancel.value
        await assertCancelled(startTask)
        XCTAssertEqual(secondReturned.value, 1)
        XCTAssertEqual(backend.stopCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDefaultOutputChangeSchedulesOneDebouncedRebuild() async throws {
        let rebuilt = expectation(description: "rebuilt core audio started")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], debounce: .milliseconds(5))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        for _ in 0..<8 { first.emitRouteChange() }
        await fulfillment(of: [rebuilt], timeout: 1)
        let result = try await session.stop()

        XCTAssertEqual(second.startCount, 1)
        XCTAssertEqual(first.stopCount, 1, "the old graph is torn down before the new one starts")
        XCTAssertEqual(result.diagnostics?.routeChangeCount, 1)
        XCTAssertEqual(result.diagnostics?.coreAudioRebuildCount, 1)
    }

    func testStopDuringRouteRebuildTeardownStartsNoNewBackend() async throws {
        let teardownEntered = expectation(description: "old backend teardown entered")
        let latch = FirstStopLatch(onEnter: { teardownEntered.fulfill() })
        let first = FakeRecorderBackend(
            behavior: .healthy(sampleRate: 44_100),
            onStop: { await latch.holdFirstStop() }
        )
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [teardownEntered], timeout: 1)
        let result = try await session.stop()
        latch.release()
        // Proves a negative with no barrier: after the held teardown the rebuild resumes on
        // the session actor and only returns, and nothing a test can await follows that.
        try await Task.sleep(for: .milliseconds(100))

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertEqual(second.startCount, 0, "no new Core Audio graph after the take was finalized")
    }

    func testCancelledStartDuringRouteRebuildTeardownStartsNoNewBackend() async throws {
        let teardownEntered = expectation(description: "old backend teardown entered")
        let latch = FirstStopLatch(onEnter: { teardownEntered.fulfill() })
        let first = FakeRecorderBackend(
            behavior: .healthy(sampleRate: 44_100),
            onStop: { await latch.holdFirstStop() }
        )
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [teardownEntered], timeout: 1)
        await session.cancelStart()
        latch.release()
        try await Task.sleep(for: .milliseconds(100)) // Same negative as above.

        XCTAssertEqual(second.startCount, 0, "a cancelled take never starts a new graph")
    }

    func testRouteLossAfterAudioKeepsTheTake() async throws {
        // Audio is already on disk when the output route changes, and neither rebuild
        // attempt can start. The take must survive: stop() returns it instead of an error
        // and a deleted file.
        let ended = expectation(description: "capture ended")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        first.emitRouteChange()
        await fulfillment(of: [ended], timeout: 2)
        let result = try await session.stop()

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
    }

    func testStalledRouteRebuildIsRetriedOnceAndTheTakeContinues() async throws {
        let recovered = expectation(description: "second rebuild wrote PCM")
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let stalled = FakeRecorderBackend(behavior: .structuralNoData)
        let retried = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100), onPCM: {
            recovered.fulfill()
        })
        let session = makeSession(core: [first, stalled, retried], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [recovered], timeout: 2)
        let result = try await session.stop()

        XCTAssertEqual(stalled.stopCount, 1)
        XCTAssertEqual(result.frameCount, 512, "audio from before and after the switch, one file")
        XCTAssertEqual(result.diagnostics?.coreAudioRebuildCount, 2)
        XCTAssertFalse(result.isDigitalSilence)
    }

    func testFailedRouteRebuildEndsTheTakeAndKeepsItsAudio() async throws {
        let ended = expectation(description: "capture ended")
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let stalled = FakeRecorderBackend(behavior: .structuralNoData)
        let stalledAgain = FakeRecorderBackend(behavior: .structuralNoData)
        let session = makeSession(core: [first, stalled, stalledAgain], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        first.emitRouteChange()
        await fulfillment(of: [ended], timeout: 2)
        let result = try await session.stop()

        XCTAssertEqual(stalled.stopCount, 1)
        XCTAssertEqual(stalledAgain.startCount, 1, "one retry, then the take ends")
        // The final stop() tears the last graph down again; teardown is idempotent.
        XCTAssertGreaterThanOrEqual(stalledAgain.stopCount, 1)
        XCTAssertEqual(result.frameCount, 256)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
    }

    func testSampleRateChangeRebuildsConverterUsingNewExactSourceFormat() async throws {
        let rebuilt = expectation(description: "48 kHz backend started")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 48_000), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [rebuilt], timeout: 1)
        let result = try await session.stop()

        XCTAssertEqual(result.diagnostics?.tapSampleRate, 48_000)
        XCTAssertEqual(result.diagnostics?.outputSampleRate, 44_100)
        XCTAssertGreaterThan(result.frameCount, 0)
    }

    func testRouteChangeKeepsWriterAndLevelStreamAlive() async throws {
        let rebuilt = expectation(description: "replacement wrote PCM")
        let levelCount = LockedCounter()
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100), onPCM: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in levelCount.increment() },
            onEnded: {}
        )
        first.emitRouteChange()
        await fulfillment(of: [rebuilt], timeout: 1)
        let result = try await session.stop()

        XCTAssertGreaterThanOrEqual(levelCount.value, 2)
        XCTAssertGreaterThanOrEqual(result.frameCount, 512)
    }

    func testStaleGenerationCallbackCannotWriteAfterRebuild() async throws {
        let rebuilt = expectation(description: "replacement ready")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100, frames: 256))
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100, frames: 256), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [rebuilt], timeout: 1)
        first.emitPCM(frames: 256) // obsolete generation; must be ignored
        let result = try await session.stop()

        XCTAssertEqual(result.frameCount, 512)
    }

    func testStaleGenerationCallbackCannotOpenTheReadinessGateOfARebuild() async throws {
        // The rebuilt graph never delivers; only the old graph keeps calling back. The
        // rebuild must time out instead of counting the stale buffer as its first one.
        let ended = expectation(description: "capture ended")
        let rebuildStarted = expectation(description: "rebuild started")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let silentRebuild = FakeRecorderBackend(behavior: .waitForExternalPCM, onStart: {
            rebuildStarted.fulfill()
        })
        let silentRetry = FakeRecorderBackend(behavior: .waitForExternalPCM)
        let session = makeSession(
            core: [first, silentRebuild, silentRetry],
            timeout: .milliseconds(200),
            debounce: .milliseconds(1)
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )

        first.emitRouteChange()
        await fulfillment(of: [rebuildStarted], timeout: 1)
        first.emitPCM(frames: 256)
        await fulfillment(of: [ended], timeout: 2)
        let result = try await session.stop()

        XCTAssertEqual(result.frameCount, 256, "only the first graph's buffer is in the take")
        XCTAssertEqual(result.diagnostics?.startupTimeoutCount, 2)
    }

    func testGenuineSilentFramesProduceValidWAV() async throws {
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100, frames: 512))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()
        _ = try WAVOutputVerifier().verify(
            url: result.outputURL,
            expectedSpec: WAVOutputSpec(sampleRate: 44_100, bitDepth: 24, channelCount: 2)
        )

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertEqual(result.diagnostics?.zeroBufferCallbackCount, 0)
    }

    func testBackendChangeDoesNotFinishLevelStream() async throws {
        let rebuilt = expectation(description: "replacement ready")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100), onPCM: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], debounce: .milliseconds(1))
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let stream = try await adapter.startRecording(outputURL: url, preset: .cubaseDefault, maxDuration: nil)
        let probe = StreamLifetimeProbe()
        let consumer = Task {
            for await _ in stream { await probe.recordValue() }
            await probe.recordFinished()
        }

        first.emitRouteChange()
        await fulfillment(of: [rebuilt], timeout: 1)
        let finishedDuringRebuild = await probe.finished
        XCTAssertFalse(finishedDuringRebuild)
        _ = try await adapter.stopRecording()
        _ = await consumer.value

        let finishedAfterStop = await probe.finished
        let valueCount = await probe.valueCount
        XCTAssertTrue(finishedAfterStop)
        XCTAssertGreaterThanOrEqual(valueCount, 2)
    }

    func testConcurrentCallbacksCannotWriteAfterFinalization() async throws {
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100, frames: 256))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)
        let result = try await session.stop()

        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<32 {
                group.addTask { core.emitPCM(frames: 256) }
            }
        }
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.length, AVAudioFramePosition(result.frameCount))
    }

    @MainActor
    func testRetriedStartAddsOneOutputInboxItem() async throws {
        let session = makeSession(core: [
            FakeRecorderBackend(behavior: .structuralNoData),
            FakeRecorderBackend(behavior: .audible(sampleRate: 48_000))
        ])
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("retry-inbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = RecordingOutputInboxStore()
        let viewModel = AudioRecorderViewModel(
            capturePort: adapter,
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: inbox)
        )

        try await recordAndStop(viewModel)

        XCTAssertEqual(try inbox.listItems().count, 1)
        XCTAssertEqual(viewModel.recordingState, RecordingDisplayState.idle)
    }

    // MARK: - Write failures (ENG-11)

    func testWriteErrorMidTakeEndsTheTakeAndStopThrowsIt() async throws {
        let ended = expectation(description: "capture ended on the write error")
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core], writerFactory: writers.make)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        core.emitPCM()
        await fulfillment(of: [ended], timeout: 5)
        core.emitPCM()

        do {
            _ = try await session.stop()
            XCTFail("Expected the write error")
        } catch RecorderError.writeError(let message) {
            XCTAssertTrue(message.contains("The disk is full."), message)
            XCTAssertTrue(message.contains(url.path), "the error names the kept take")
        }
        XCTAssertEqual(writers.writeAttempts, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "audio written before the error is kept")
    }

    func testWriteErrorDuringStartupFailsStartWithoutRetrying() async throws {
        let writers = FailingPCMWriterFactory(failOnWrite: 1)
        let second = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(
            core: [FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100)), second],
            timeout: .seconds(5),
            writerFactory: writers.make
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            try await start(session, url: url)
            XCTFail("Expected the write error")
        } catch RecorderError.writeError {
            // expected: a disk failure, not "no audio" after every attempt timed out
        }
        XCTAssertEqual(second.startCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriteErrorRightAfterTheFirstBufferStillFailsStart() async throws {
        // Buffer 1 opens the readiness gate, buffer 2 fails before start resumes.
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(behavior: .twoBuffers(sampleRate: 44_100))
        let session = makeSession(core: [core], writerFactory: writers.make)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            try await start(session, url: url)
            XCTFail("Expected the write error")
        } catch RecorderError.writeError {
            // expected: never report a running take whose pipeline is closed
        }
        XCTAssertEqual(core.stopCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the first buffer is kept")
    }

    func testWriteErrorDuringRouteRecoveryEndsTheTakeWithoutRetrying() async throws {
        let ended = expectation(description: "capture ended on the write error")
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let rebuilt = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let retry = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(
            core: [first, rebuilt, retry],
            timeout: .seconds(5),
            debounce: .milliseconds(1),
            writerFactory: writers.make
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        first.emitRouteChange()
        await fulfillment(of: [ended], timeout: 5)

        do {
            _ = try await session.stop()
            XCTFail("Expected the write error")
        } catch RecorderError.writeError {
            // expected
        }
        XCTAssertEqual(rebuilt.startCount, 1)
        XCTAssertEqual(retry.startCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "audio written before the error is kept")
    }

    @MainActor
    func testWriteErrorEventStopsTakeWithoutUserStop() async throws {
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(core: core, writerFactory: writers.make)
        defer { try? FileManager.default.removeItem(at: directory) }
        let recording = expectation(description: "view model is recording")
        let failed = expectation(description: "view model shows the write error")
        var failedMessage = ""
        var cancellable: AnyCancellable?
        cancellable = viewModel.$recordingState.sink { state in
            switch state {
            case .recording: recording.fulfill()
            case .error(.writeError(let message)):
                failedMessage = message
                failed.fulfill()
            default: break
            }
        }
        defer { cancellable?.cancel() }

        await viewModel.startRecording()
        await fulfillment(of: [recording], timeout: 5)
        core.emitPCM() // No stopRecording from the user or the duration limit follows.
        await fulfillment(of: [failed], timeout: 5)

        XCTAssertEqual(try inbox.listItems().count, 0)
        XCTAssertFalse(viewModel.isCaptureActive)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers.count, 1, "the failed take's written audio is kept")
        XCTAssertTrue(failedMessage.contains(try XCTUnwrap(leftovers.first)), "the error names the kept file")
    }

    @MainActor
    func testFinalizeErrorOnStopKeepsTheAudibleTakeOutOfTheInboxAndNamesItsPath() async throws {
        let writers = FailingPCMWriterFactory(finalize: .throwsAfterClosingFile)
        let core = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(core: core, writerFactory: writers.make)
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        guard case .error(.writeError(let message)) = viewModel.recordingState else {
            return XCTFail("Expected a write error, got \(viewModel.recordingState)")
        }
        XCTAssertTrue(message.contains("The file could not be closed."), message)
        XCTAssertEqual(try inbox.listItems().count, 0, "no success row for a take that could not be finalized")
        XCTAssertNil(viewModel.lastRecordedURL)
        XCTAssertFalse(viewModel.showSaveConfirmation)
        XCTAssertFalse(viewModel.isCaptureActive)
        let kept = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        XCTAssertTrue(message.contains(kept.lastPathComponent), "the error names the kept file")
        let file = try AVAudioFile(forReading: kept)
        XCTAssertEqual(file.length, 256, "the audio written before the failed close survives")
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 256))
        try file.read(into: samples)
        let channels = try XCTUnwrap(samples.floatChannelData)
        for channel in 0..<Int(file.processingFormat.channelCount) {
            XCTAssertTrue((0..<256).allSatisfy { channels[channel][$0] == 0.25 }, "samples equal the fed PCM")
        }
    }

    @MainActor
    func testWriteErrorRightAfterTheFirstBufferKeepsTheTakeThroughTheViewModel() async throws {
        // Buffer 1 opens the readiness gate, buffer 2 fails before start resumes: the take
        // is reported as a failed start, and the adapter must not delete what was written.
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(behavior: .twoBuffers(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(core: core, writerFactory: writers.make)
        defer { try? FileManager.default.removeItem(at: directory) }

        await viewModel.startRecording()
        try await waitUntil("the failed start to show its error", on: viewModel) {
            if case .error = viewModel.recordingState { true } else { false }
        }

        guard case .error(.writeError(let message)) = viewModel.recordingState else {
            return XCTFail("Expected a write error, got \(viewModel.recordingState)")
        }
        XCTAssertEqual(try inbox.listItems().count, 0)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(leftovers.count, 1, "the written first buffer is kept")
        XCTAssertTrue(message.contains(try XCTUnwrap(leftovers.first)), "the error names the kept file")
    }

    // MARK: - Digital silence ("check permission")

    func testDigitallySilentTakeIsKeptAndFlagged() async throws {
        // A denied tap and a take where nothing played both deliver exact zeros; the
        // silent file stays on disk either way.
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertTrue(result.isDigitalSilence)
        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testAudibleTakeIsNotFlagged() async throws {
        let core = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertFalse(result.isDigitalSilence)
        XCTAssertGreaterThan(result.frameCount, 0)
    }

    func testAudioAfterLeadingSilenceIsNotFlagged() async throws {
        let core = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        core.emitPCM(frames: 256, amplitude: 0.1)
        let result = try await session.stop()

        XCTAssertFalse(result.isDigitalSilence)
        XCTAssertEqual(result.frameCount, 512)
    }

    func testIntegerAudioIsNotFlaggedAlthoughTheFloatMeterReadsZero() async throws {
        // The level meter reads only float channels, so it shows 0 for integer PCM. The
        // silence rule reads the source bytes and must not mistake this audio for silence.
        let peaks = LockedPeaks()
        let core = FakeRecorderBackend(behavior: .audibleInt16(sampleRate: 44_100))
        let session = makeSession(core: [core])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { peaks.append($0.peak) },
            onEnded: {}
        )
        let result = try await session.stop()

        XCTAssertEqual(peaks.values, [0], "the meter cannot see integer PCM")
        XCTAssertFalse(result.isDigitalSilence)
        XCTAssertGreaterThan(result.frameCount, 0)
    }

    func testSilentTakeEndedByRouteLossIsKeptAndFlagged() async throws {
        let ended = expectation(description: "capture ended")
        let first = FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        first.emitRouteChange()
        await fulfillment(of: [ended], timeout: 2)
        let result = try await session.stop()

        XCTAssertTrue(result.isDigitalSilence)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
    }

    func testRouteLossAfterAudibleAudioKeepsTheTakeUnflagged() async throws {
        let ended = expectation(description: "capture ended")
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let session = makeSession(core: [first], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: { ended.fulfill() }
        )
        first.emitRouteChange()
        await fulfillment(of: [ended], timeout: 2)
        let result = try await session.stop()

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURL.path))
        XCTAssertFalse(result.isDigitalSilence)
    }

    @MainActor
    func testSilentTakeReachesTheCheckPermissionCardAndIsSaved() async throws {
        let (viewModel, inbox, directory) = try makeViewModel(
            core: FakeRecorderBackend(behavior: .healthy(sampleRate: 44_100))
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        XCTAssertEqual(viewModel.recordingState, .permissionNeeded)
        XCTAssertTrue(viewModel.savedRecordingIsSilent)
        XCTAssertNil(viewModel.error, "silence alone is no proof of a denied permission")
        let items = try inbox.listItems()
        XCTAssertEqual(items.count, 1)
        let saved = try XCTUnwrap(items.first?.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(viewModel.lastRecordedURL, saved)

        viewModel.dismissError()
        XCTAssertEqual(viewModel.recordingState, .idle)
        XCTAssertFalse(viewModel.savedRecordingIsSilent)
    }

    @MainActor
    func testAudibleTakeIsSavedWithoutThePermissionCard() async throws {
        let (viewModel, inbox, directory) = try makeViewModel(
            core: FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        XCTAssertEqual(viewModel.recordingState, .idle)
        XCTAssertFalse(viewModel.savedRecordingIsSilent)
        XCTAssertEqual(try inbox.listItems().count, 1)
    }

    // MARK: - Stop and Cancel while a tap start is pending (no capture may outlive them)

    // Each pending start is the real tap session on a fake HAL. The tap's stop latch keeps
    // a start that lost the race from creating anything; the session's re-checks keep a
    // start that won it from being accepted after Stop or Cancel.

    func testCancelWhileTheFirstStartIsPendingCreatesNoCapture() async throws {
        let tap = ParkedStartTap(.beforeTheTap)
        let session = makeSession(core: [tap], timeout: .seconds(5))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let startTask = Task {
            try await session.start(outputURL: url, preset: .cubaseDefault, maxDuration: nil, onLevel: { _ in }, onEnded: {})
        }

        try await tap.parked.wait("the first start to be pending")
        await session.cancelStart()
        tap.release.signal()
        await assertCancelled(startTask)
        try await tap.startReturned.wait("the pending start to return")

        assertNoCaptureStarted(tap)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCancelAfterTheFirstTapStartedFailsTheStartAndLeavesNoCaptureRunning() async throws {
        // The tap won its lock and delivers audio, but the session has not seen the start
        // return yet when Cancel lands. The start must not report a running take.
        let tap = ParkedStartTap(.afterTheTap)
        let session = makeSession(core: [tap], timeout: .seconds(5))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let startTask = Task {
            try await session.start(outputURL: url, preset: .cubaseDefault, maxDuration: nil, onLevel: { _ in }, onEnded: {})
        }

        try await tap.parked.wait("the first tap to have started")
        try await tap.wrotePCM.wait("the tap's first buffer to open the readiness gate")
        await session.cancelStart()
        tap.release.signal()
        await assertCancelled(startTask)

        XCTAssertEqual(tap.hal.startCalls.count, 1)
        assertNoCaptureRunning(tap)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStopWhileTheFirstRebuildStartIsPendingStartsNoCapture() async throws {
        let pending = ParkedStartTap(.beforeTheTap)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        let (result, laterGraph) = try await endTakeWhileARebuildStartIsPending(pending, asRetry: false, ending: .stop, url: url)

        assertNoCaptureStarted(pending)
        XCTAssertEqual(laterGraph.startCount, 0, "no retry after Stop")
        XCTAssertEqual(try XCTUnwrap(result).frameCount, 256)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, 256, "the take was finalized once; nothing reached it later")
    }

    func testCancelWhileTheFirstRebuildStartIsPendingStartsNoCapture() async throws {
        let pending = ParkedStartTap(.beforeTheTap)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        let (_, laterGraph) = try await endTakeWhileARebuildStartIsPending(pending, asRetry: false, ending: .cancel, url: url)

        assertNoCaptureStarted(pending)
        XCTAssertEqual(laterGraph.startCount, 0, "no retry after Cancel")
    }

    func testStopAfterTheRebuildTapStartedLeavesNoCaptureRunning() async throws {
        let pending = ParkedStartTap(.afterTheTap)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        let (result, laterGraph) = try await endTakeWhileARebuildStartIsPending(pending, asRetry: false, ending: .stop, url: url)

        XCTAssertEqual(pending.hal.startCalls.count, 1)
        assertNoCaptureRunning(pending)
        XCTAssertEqual(laterGraph.startCount, 0)
        let take = try XCTUnwrap(result)
        XCTAssertGreaterThanOrEqual(take.frameCount, 256)
        XCTAssertEqual(try AVAudioFile(forReading: url).length, AVAudioFramePosition(take.frameCount), "nothing reached the take after Stop")
    }

    func testCancelWhileTheRetryStartIsPendingStartsNoCapture() async throws {
        let pending = ParkedStartTap(.beforeTheTap)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        _ = try await endTakeWhileARebuildStartIsPending(pending, asRetry: true, ending: .cancel, url: url)

        assertNoCaptureStarted(pending)
    }

    @MainActor
    func testStopWhileTheRetryStartIsPendingSavesOneTakeAndStartsNoCapture() async throws {
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let retry = ParkedStartTap(.beforeTheTap)
        let session = makeSession(
            core: [first, FakeRecorderBackend(behavior: .startFailure), retry],
            timeout: .seconds(5),
            debounce: .milliseconds(1)
        )
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pending-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = RecordingOutputInboxStore()
        let viewModel = AudioRecorderViewModel(
            capturePort: adapter,
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: inbox)
        )
        let recording = expectation(description: "view model is recording")
        var cancellable: AnyCancellable?
        cancellable = viewModel.$recordingState.sink { state in
            if state == .recording { recording.fulfill() }
        }
        defer { cancellable?.cancel() }

        await viewModel.startRecording()
        await fulfillment(of: [recording], timeout: 1)
        first.emitRouteChange()
        try await retry.parked.wait("the retry's start to be pending")
        await viewModel.stopRecording()
        retry.release.signal()
        try await retry.startReturned.wait("the pending retry start to return")
        try await Task.sleep(for: .milliseconds(100)) // Same negative as above.

        assertNoCaptureStarted(retry)
        let items = try inbox.listItems()
        XCTAssertEqual(items.count, 1, "one take, saved once")
        let saved = try XCTUnwrap(items.first?.fileURL)
        XCTAssertEqual(try AVAudioFile(forReading: saved).length, 256, "only the audio from before Stop")
    }

    func testStaleRebuildGraphThatTurnsReadyLateIsTornDownAndNeverWrites() async throws {
        let recovered = expectation(description: "the retry wrote PCM")
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let late = FakeRecorderBackend(behavior: .waitForExternalPCM)
        let retry = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100), onPCM: { recovered.fulfill() })
        let session = makeSession(core: [first, late, retry], timeout: .milliseconds(50), debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [recovered], timeout: 2)
        late.emitPCM(frames: 256, amplitude: 0.25) // the timed-out graph delivers after all
        let result = try await session.stop()

        XCTAssertEqual(late.stopCount, 1, "the timed-out graph was torn down")
        XCTAssertEqual(result.frameCount, 512, "only the first graph and the retry are in the take")
    }

    private enum TakeEnding { case stop, cancel }

    /// Records audio through a fake first graph and changes the output route. `pending` is
    /// the rebuild's first attempt or, with `asRetry`, the retry after a first attempt that
    /// fails to start. The take ends while `pending` is parked; then its start is released.
    /// `laterGraph` is what a further attempt would start.
    private func endTakeWhileARebuildStartIsPending(
        _ pending: ParkedStartTap,
        asRetry: Bool,
        ending: TakeEnding,
        url: URL
    ) async throws -> (result: RecorderResult?, laterGraph: FakeRecorderBackend) {
        let first = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let laterGraph = FakeRecorderBackend(behavior: .audible(sampleRate: 44_100))
        let graphs: [any RecorderCaptureBackend] = asRetry
            ? [first, FakeRecorderBackend(behavior: .startFailure), pending, laterGraph]
            : [first, pending, laterGraph]
        let session = makeSession(core: graphs, timeout: .seconds(5), debounce: .milliseconds(1))
        try await start(session, url: url)

        first.emitRouteChange()
        try await pending.parked.wait("the rebuild's start to be pending")
        if pending.hold == .afterTheTap {
            try await pending.wrotePCM.wait("the rebuild tap's first buffer to open the readiness gate")
        }
        var result: RecorderResult?
        switch ending {
        case .stop: result = try await session.stop()
        case .cancel: await session.cancelStart()
        }
        pending.release.signal()
        try await pending.startReturned.wait("the pending start to return")
        // Proves a negative, as above: after the start returns, the rebuild only returns.
        try await Task.sleep(for: .milliseconds(100))
        return (result, laterGraph)
    }

    private func assertCancelled(
        _ task: Task<Void, any Error>,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await task.value
            XCTFail("Expected cancellation", file: file, line: line)
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    private func assertNoCaptureStarted(_ tap: ParkedStartTap, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(tap.hal.createdObjectCount, 0, "a start that lost to Stop or Cancel creates no HAL object", file: file, line: line)
        XCTAssertTrue(tap.hal.startCalls.isEmpty, "no device start after Stop or Cancel", file: file, line: line)
    }

    private func assertNoCaptureRunning(_ tap: ParkedStartTap, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(tap.hal.deviceIsRunning, "the device was stopped", file: file, line: line)
        XCTAssertEqual(tap.hal.liveObjectCount, 0, "every HAL object was destroyed", file: file, line: line)
    }

    @MainActor
    private func makeViewModel(
        core: FakeRecorderBackend,
        writerFactory: RecorderPCMWriterFactory? = nil
    ) throws -> (AudioRecorderViewModel, RecordingOutputInboxStore, URL) {
        let session = makeSession(core: [core], writerFactory: writerFactory)
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("permission-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let inbox = RecordingOutputInboxStore()
        let viewModel = AudioRecorderViewModel(
            capturePort: adapter,
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: inbox)
        )
        return (viewModel, inbox, directory)
    }

    @MainActor
    private func recordAndStop(_ viewModel: AudioRecorderViewModel) async throws {
        let recording = expectation(description: "view model is recording")
        var cancellable: AnyCancellable?
        cancellable = viewModel.$recordingState.sink { state in
            if state == .recording { recording.fulfill() }
        }
        await viewModel.startRecording()
        await fulfillment(of: [recording], timeout: 1)
        cancellable?.cancel()
        await viewModel.stopRecording()
    }

    /// `core` lists the tap graphs in start order; once it is used up, every start fails.
    private func makeSession(
        core: [any RecorderCaptureBackend],
        timeout: Duration = .milliseconds(20),
        debounce: Duration = .milliseconds(5),
        writerFactory: RecorderPCMWriterFactory? = nil
    ) -> ResilientSystemAudioRecordingSession {
        let queue = BackendFactoryQueue(backends: core)
        return ResilientSystemAudioRecordingSession(
            configuration: RecorderRecoveryConfiguration(startupTimeout: timeout, routeDebounce: debounce),
            makeBackend: { queue.next() },
            writerFactory: writerFactory ?? wavRecorderWriterFactory
        )
    }

    private func start(_ session: ResilientSystemAudioRecordingSession, url: URL) async throws {
        try await session.start(
            outputURL: url,
            preset: .cubaseDefault,
            maxDuration: nil,
            onLevel: { _ in },
            onEnded: {}
        )
    }

    private func temporaryWAV() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("resilient-recorder-\(UUID().uuidString).wav")
    }
}

private final class BackendFactoryQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var backends: [any RecorderCaptureBackend]

    init(backends: [any RecorderCaptureBackend]) { self.backends = backends }

    func next() -> any RecorderCaptureBackend {
        lock.lock()
        defer { lock.unlock() }
        if !backends.isEmpty { return backends.removeFirst() }
        return FakeRecorderBackend(behavior: .startFailure)
    }
}

private final class FakeRecorderBackend: @unchecked Sendable, RecorderCaptureBackend {
    enum Behavior {
        case healthy(sampleRate: Double, frames: AVAudioFrameCount = 256)
        case audible(sampleRate: Double, frames: AVAudioFrameCount = 256)
        case audibleInt16(sampleRate: Double)
        case twoBuffers(sampleRate: Double)
        case structuralNoData
        case waitForExternalPCM
        case startFailure
    }

    private let behavior: Behavior
    private let onStart: @Sendable () -> Void
    private let onPCM: @Sendable () -> Void
    private let onStop: @Sendable () async -> Void
    private let lock = NSLock()
    private var callbacks: RecorderBackendCallbacks?
    private var generation = 0
    private var _startCount = 0
    private var _stopCount = 0

    init(
        behavior: Behavior,
        onStart: @escaping @Sendable () -> Void = {},
        onPCM: @escaping @Sendable () -> Void = {},
        onStop: @escaping @Sendable () async -> Void = {}
    ) {
        self.behavior = behavior
        self.onStart = onStart
        self.onPCM = onPCM
        self.onStop = onStop
    }

    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }

    func start(generation: Int, callbacks: RecorderBackendCallbacks) async throws {
        lock.withLock {
            _startCount += 1
            self.generation = generation
            self.callbacks = callbacks
        }
        onStart()
        switch behavior {
        case .healthy(let rate, let frames):
            emitPCM(sampleRate: rate, frames: frames)
            onPCM()
        case .audible(let rate, let frames):
            emitPCM(sampleRate: rate, frames: frames, amplitude: 0.25)
            onPCM()
        case .audibleInt16(let rate):
            emitInt16PCM(sampleRate: rate)
            onPCM()
        case .twoBuffers(let rate):
            emitPCM(sampleRate: rate)
            emitPCM(sampleRate: rate)
            onPCM()
        case .structuralNoData:
            callbacks.onStructuralNoData(generation)
        case .waitForExternalPCM:
            break
        case .startFailure:
            throw RecorderError.apiError("forced backend start failure")
        }
    }

    func stop() async {
        lock.withLock { _stopCount += 1 }
        await onStop()
    }

    func emitRouteChange() {
        lock.withLock { callbacks }?.onRouteChange()
    }

    func emitPCM(sampleRate: Double = 44_100, frames: AVAudioFrameCount = 256, amplitude: Float = 0) {
        let snapshot = lock.withLock { (generation, callbacks) }
        guard let callbacks = snapshot.1,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: sampleRate,
                  channels: 2,
                  interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)
        else { return }
        buffer.frameLength = frames // zero-valued storage is genuine silent PCM.
        if amplitude != 0, let channels = buffer.floatChannelData {
            for channel in 0..<2 {
                for frame in 0..<Int(frames) { channels[channel][frame] = amplitude }
            }
        }
        let bytes = Int64(frames) * Int64(format.streamDescription.pointee.mBytesPerFrame) * 2
        callbacks.onMetadata(RecorderBackendMetadata(
            outputDeviceUID: "fake-output",
            sourceSampleRate: sampleRate,
            sourceChannelCount: 2
        ))
        _ = callbacks.onPCM(snapshot.0, format, buffer, bytes)
    }

    /// Interleaved 16-bit PCM with one quiet nonzero sample per frame on the left channel.
    func emitInt16PCM(sampleRate: Double, frames: AVAudioFrameCount = 256) {
        let snapshot = lock.withLock { (generation, callbacks) }
        guard let callbacks = snapshot.1,
              let format = AVAudioFormat(
                  commonFormat: .pcmFormatInt16,
                  sampleRate: sampleRate,
                  channels: 2,
                  interleaved: true
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let samples = buffer.int16ChannelData?[0]
        else { return }
        buffer.frameLength = frames
        for frame in 0..<Int(frames) {
            samples[frame * 2] = 64
            samples[frame * 2 + 1] = 0
        }
        let bytes = Int64(frames) * Int64(format.streamDescription.pointee.mBytesPerFrame)
        _ = callbacks.onPCM(snapshot.0, format, buffer, bytes)
    }
}

/// The real tap session on a fake HAL, with its start held by the test. `.beforeTheTap`
/// holds it before the tap takes its lifecycle lock, so a stop gets there first;
/// `.afterTheTap` holds it after the device started, before the recording session sees the
/// start return.
private final class ParkedStartTap: @unchecked Sendable, RecorderCaptureBackend {
    enum Hold { case beforeTheTap, afterTheTap }

    let hal: FakeTapHAL
    let parked = TestEvent()
    let release = TestEvent()
    let startReturned = TestEvent()
    /// Signals each buffer the recording session wrote from this tap.
    let wrotePCM = TestEvent()
    let hold: Hold
    private let tap: SystemAudioProcessTapSession

    init(_ hold: Hold) {
        let hal = FakeTapHAL(tapIsAudible: true)
        self.hal = hal
        self.hold = hold
        tap = SystemAudioProcessTapSession(hal: hal.hal)
    }

    func start(generation: Int, callbacks: RecorderBackendCallbacks) async throws {
        defer { startReturned.signal() }
        if hold == .beforeTheTap { await park() }
        let watched = RecorderBackendCallbacks(
            onPCM: { [wrotePCM] generation, format, buffer, bytes in
                let wrote = callbacks.onPCM(generation, format, buffer, bytes)
                if wrote { wrotePCM.signal() }
                return wrote
            },
            onStructuralNoData: callbacks.onStructuralNoData,
            onMetadata: callbacks.onMetadata,
            onRouteChange: callbacks.onRouteChange
        )
        try await tap.start(generation: generation, callbacks: watched)
        if hold == .afterTheTap { await park() }
    }

    func stop() async { await tap.stop() }

    private func park() async {
        parked.signal()
        await release.parkUntilSignaled()
    }
}

/// Holds only the first backend stop until released, so a later stop() can run in the gap.
private final class FirstStopLatch: @unchecked Sendable {
    private let lock = NSLock()
    private let onEnter: @Sendable () -> Void
    private var entered = false
    private var released = false
    private var continuation: CheckedContinuation<Void, Never>?

    init(onEnter: @escaping @Sendable () -> Void) { self.onEnter = onEnter }

    func holdFirstStop() async {
        let isFirst = lock.withLock { () -> Bool in
            let first = !entered
            entered = true
            return first
        }
        guard isFirst else { return }
        onEnter()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if released { return true }
                self.continuation = continuation
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }

    func release() {
        let pending = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            released = true
            let pending = continuation
            continuation = nil
            return pending
        }
        pending?.resume()
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedPeaks: @unchecked Sendable {
    private let lock = NSLock()
    private var peaks: [Float] = []
    var values: [Float] { lock.withLock { peaks } }
    func append(_ peak: Float) { lock.withLock { peaks.append(peak) } }
}

private actor StreamLifetimeProbe {
    private(set) var valueCount = 0
    private(set) var finished = false
    func recordValue() { valueCount += 1 }
    func recordFinished() { finished = true }
}
