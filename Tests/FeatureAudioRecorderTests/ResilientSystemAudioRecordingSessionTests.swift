import AppCore
import AVFAudio
import Combine
import CoreTestSupport
import HubTestSupport
import XCTest
@testable import FeatureAudioRecorder

final class ResilientSystemAudioRecordingSessionTests: XCTestCase {
    func testCoreAudioFirstHealthyBufferCompletesStartup() async throws {
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(core: [core], fallback: [fallback])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertEqual(result.diagnostics?.selectedBackend, "core-audio")
        XCTAssertEqual(core.startCount, 1)
        XCTAssertEqual(fallback.startCount, 0)
    }

    func testCoreAudioStructuralNoDataRetriesOnce() async throws {
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first, second], fallback: [])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(first.stopCount, 1)
        XCTAssertEqual(second.startCount, 1)
        XCTAssertEqual(result.diagnostics?.coreAudioRebuildCount, 1)
        XCTAssertEqual(result.diagnostics?.startupTimeoutCount, 1)
    }

    func testCoreAudioSecondFailureStartsScreenCaptureKit() async throws {
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(core: [first, second], fallback: [fallback])
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()
        _ = try WAVOutputVerifier().verify(
            url: result.outputURL,
            expectedSpec: WAVOutputSpec(sampleRate: 44_100, bitDepth: 24, channelCount: 2)
        )

        XCTAssertEqual(fallback.startCount, 1)
        XCTAssertEqual(result.diagnostics?.selectedBackend, "screen-capture-kit")
        XCTAssertEqual(result.diagnostics?.screenCaptureKitFallbackCount, 1)
    }

    func testAllBackendsFailReturnsNoAudioCaptured() async throws {
        let session = makeSession(
            core: [
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData),
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
            ],
            fallback: [FakeRecorderBackend(identity: .screenCaptureKit, behavior: .structuralNoData)]
        )
        let url = temporaryWAV()

        do {
            try await start(session, url: url)
            XCTFail("Expected terminal no-audio failure")
        } catch RecorderError.noAudioCaptured(let message) {
            XCTAssertTrue(message.contains("core-audio"))
            XCTAssertTrue(message.contains("screen-capture-kit"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStopDuringStartupCancelsRetryAndFallback() async throws {
        let started = expectation(description: "first backend started")
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .waitForExternalPCM, onStart: {
            started.fulfill()
        })
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(core: [first, second], fallback: [fallback], timeout: .seconds(5))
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
        XCTAssertEqual(fallback.startCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testDefaultOutputChangeSchedulesOneDebouncedRebuild() async throws {
        let rebuilt = expectation(description: "rebuilt core audio started")
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], fallback: [], debounce: .milliseconds(5))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        for _ in 0..<8 { first.emitRouteChange() }
        await fulfillment(of: [rebuilt], timeout: 1)
        let result = try await session.stop()

        XCTAssertEqual(second.startCount, 1)
        XCTAssertEqual(result.diagnostics?.routeChangeCount, 1)
        XCTAssertEqual(result.diagnostics?.coreAudioRebuildCount, 1)
    }

    func testStopDuringRouteRebuildTeardownStartsNoNewBackend() async throws {
        let teardownEntered = expectation(description: "old backend teardown entered")
        let latch = FirstStopLatch(onEnter: { teardownEntered.fulfill() })
        let first = FakeRecorderBackend(
            identity: .coreAudio,
            behavior: .healthy(sampleRate: 44_100),
            onStop: { await latch.holdFirstStop() }
        )
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(core: [first, second], fallback: [fallback], debounce: .milliseconds(1))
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
        XCTAssertEqual(fallback.startCount, 0)
    }

    func testRouteLossAfterAudioKeepsTheTake() async throws {
        // Audio is already on disk when the output route changes, and neither the
        // Core Audio rebuild nor the ScreenCaptureKit fallback can start. The take
        // must survive: stop() returns it instead of an error and a deleted file.
        let ended = expectation(description: "capture ended")
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [first], fallback: [], debounce: .milliseconds(1))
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

    func testSampleRateChangeRebuildsConverterUsingNewExactSourceFormat() async throws {
        let rebuilt = expectation(description: "48 kHz backend started")
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 48_000), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], fallback: [], debounce: .milliseconds(1))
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
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100), onPCM: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], fallback: [], debounce: .milliseconds(1))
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
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100, frames: 256))
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100, frames: 256), onStart: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], fallback: [], debounce: .milliseconds(1))
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [rebuilt], timeout: 1)
        first.emitPCM(frames: 256) // obsolete generation; must be ignored
        let result = try await session.stop()

        XCTAssertEqual(result.frameCount, 512)
    }

    func testCoreAudioRecoveryFailureSwitchesToScreenCaptureKit() async throws {
        let fallbackReady = expectation(description: "fallback ready")
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let failedRecovery = FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000), onPCM: {
            fallbackReady.fulfill()
        })
        let session = makeSession(
            core: [first, failedRecovery],
            fallback: [fallback],
            timeout: .milliseconds(20),
            debounce: .milliseconds(1)
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        first.emitRouteChange()
        await fulfillment(of: [fallbackReady], timeout: 1)
        let result = try await session.stop()

        XCTAssertEqual(result.diagnostics?.selectedBackend, "screen-capture-kit")
        XCTAssertEqual(result.diagnostics?.screenCaptureKitFallbackCount, 1)
    }

    func testGenuineSilentFramesProduceValidWAV() async throws {
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100, frames: 512))
        let session = makeSession(core: [core], fallback: [])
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
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100), onPCM: {
            rebuilt.fulfill()
        })
        let session = makeSession(core: [first, second], fallback: [], debounce: .milliseconds(1))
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
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100, frames: 256))
        let session = makeSession(core: [core], fallback: [])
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
    func testSuccessfulFallbackAddsOneOutputInboxItem() async throws {
        let session = makeSession(
            core: [
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData),
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
            ],
            fallback: [FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))]
        )
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fallback-inbox-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let inbox = RecordingInboxStore()
        let viewModel = AudioRecorderViewModel(
            capturePort: adapter,
            useCase: RecordSystemAudioUseCase(capturePort: adapter),
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: inbox)
        )
        let recording = expectation(description: "view model becomes recording after fallback PCM")
        var cancellable: AnyCancellable?
        cancellable = viewModel.$recordingState.sink { state in
            if state == .recording { recording.fulfill() }
        }

        await viewModel.startRecording()
        await fulfillment(of: [recording], timeout: 1)
        await viewModel.stopRecording()
        cancellable?.cancel()

        XCTAssertEqual(try inbox.listItems().count, 1)
        XCTAssertEqual(viewModel.recordingState, RecordingDisplayState.idle)
    }

    // MARK: - Write failures (ENG-11)

    func testWriteErrorMidTakeEndsTheTakeAndStopThrowsIt() async throws {
        let ended = expectation(description: "capture ended on the write error")
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        // The take is digital silence, but a failed write skips the permission probe.
        let probe = PermissionProbeStub(.blocked)
        let session = makeSession(core: [core], fallback: [], probe: probe, writerFactory: writers.make)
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
        XCTAssertEqual(probe.callCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "audio written before the error is kept")
    }

    func testWriteErrorDuringStartupFailsStartWithoutTryingOtherBackends() async throws {
        let writers = FailingPCMWriterFactory(failOnWrite: 1)
        let second = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(
            core: [FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100)), second],
            fallback: [fallback],
            timeout: .seconds(5),
            writerFactory: writers.make
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        do {
            try await start(session, url: url)
            XCTFail("Expected the write error")
        } catch RecorderError.writeError {
            // expected: a disk failure, not "no audio" after every backend timed out
        }
        XCTAssertEqual(second.startCount, 0)
        XCTAssertEqual(fallback.startCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testWriteErrorRightAfterTheFirstBufferStillFailsStart() async throws {
        // Buffer 1 opens the readiness gate, buffer 2 fails before start resumes.
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .twoBuffers(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], writerFactory: writers.make)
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

    func testWriteErrorDuringRouteRecoveryEndsTheTakeWithoutFallback() async throws {
        let ended = expectation(description: "capture ended on the write error")
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let rebuilt = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let fallback = FakeRecorderBackend(identity: .screenCaptureKit, behavior: .healthy(sampleRate: 48_000))
        let session = makeSession(
            core: [first, rebuilt],
            fallback: [fallback],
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
        XCTAssertEqual(fallback.startCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "audio written before the error is kept")
    }

    @MainActor
    func testWriteErrorEventStopsTakeWithoutUserStop() async throws {
        let writers = FailingPCMWriterFactory(failOnWrite: 2)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(
            core: core,
            probe: PermissionProbeStub(.authorized),
            writerFactory: writers.make
        )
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
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .audible(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(
            core: core,
            probe: PermissionProbeStub(.authorized),
            writerFactory: writers.make
        )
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
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .twoBuffers(sampleRate: 44_100))
        let (viewModel, inbox, directory) = try makeViewModel(
            core: core,
            probe: PermissionProbeStub(.authorized),
            writerFactory: writers.make
        )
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

    // MARK: - System-audio permission diagnosis

    func testDigitallySilentTakeWithBlockedProbeKeepsTheFileAndFlagsIt() async throws {
        // Even a correct block verdict loses nothing: the silent take stays on disk.
        let probe = PermissionProbeStub(.blocked)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], probe: probe)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(probe.callCount, 1)
        XCTAssertTrue(result.silentBecauseCaptureWasBlocked)
        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testHungProbeTapStillLetsStopReturnTheTake() async throws {
        let scenario = ProbeScenario()
        var hungProbe = scenario.probe(tap: FakeProbeTap(scenario: scenario, start: .hang, script: .allZeros))
        hungProbe.timing.deadline = .milliseconds(300)
        let probe = hungProbe
        defer { scenario.releaseHangs() }
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = ResilientSystemAudioRecordingSession(
            configuration: RecorderRecoveryConfiguration(startupTimeout: .milliseconds(20), routeDebounce: .milliseconds(5)),
            coreAudioFactory: { core },
            screenCaptureKitFactory: { FakeRecorderBackend(identity: .screenCaptureKit, behavior: .startFailure) },
            permissionProbe: { await probe.run() }
        )
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        try await start(session, url: url)

        let stopped = expectation(description: "stop returned")
        let flagged = LockedCounter()
        Task {
            if let result = try? await session.stop() {
                if result.silentBecauseCaptureWasBlocked { flagged.increment() }
                stopped.fulfill()
            }
        }
        await fulfillment(of: [stopped], timeout: 2)
        scenario.releaseHangs()

        XCTAssertEqual(flagged.value, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testDigitallySilentTakeWithAuthorizedProbeKeepsTheSilentRecording() async throws {
        // Nothing playing with permission granted: exact zeros, but the probe hears its tone.
        let probe = PermissionProbeStub(.authorized)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], probe: probe)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(probe.callCount, 1)
        XCTAssertFalse(result.silentBecauseCaptureWasBlocked)
        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testDigitallySilentTakeWithInconclusiveProbeKeepsTheSilentRecording() async throws {
        let probe = PermissionProbeStub(.inconclusive)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], probe: probe)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(probe.callCount, 1)
        XCTAssertFalse(result.silentBecauseCaptureWasBlocked)
        XCTAssertGreaterThan(result.frameCount, 0)
    }

    func testAudibleTakeIsKeptWithoutConsultingTheProbe() async throws {
        let probe = PermissionProbeStub(.blocked)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .audible(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], probe: probe)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        let result = try await session.stop()

        XCTAssertEqual(probe.callCount, 0)
        XCTAssertGreaterThan(result.frameCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testAudioAfterLeadingSilenceIsKeptWithoutConsultingTheProbe() async throws {
        let probe = PermissionProbeStub(.blocked)
        let core = FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100))
        let session = makeSession(core: [core], fallback: [], probe: probe)
        let url = temporaryWAV()
        defer { try? FileManager.default.removeItem(at: url) }

        try await start(session, url: url)
        core.emitPCM(frames: 256, amplitude: 0.1)
        let result = try await session.stop()

        XCTAssertEqual(probe.callCount, 0)
        XCTAssertEqual(result.frameCount, 512)
    }

    func testRouteLossAfterAudibleAudioKeepsTheTakeEvenWhenProbeWouldBlock() async throws {
        let ended = expectation(description: "capture ended")
        let probe = PermissionProbeStub(.blocked)
        let first = FakeRecorderBackend(identity: .coreAudio, behavior: .audible(sampleRate: 44_100))
        let session = makeSession(core: [first], fallback: [], debounce: .milliseconds(1), probe: probe)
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
        XCTAssertEqual(probe.callCount, 0)
    }

    func testScreenCaptureKitPermissionDenialSurfacesAsPermissionDenied() async throws {
        let session = makeSession(
            core: [
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData),
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
            ],
            fallback: [FakeRecorderBackend(identity: .screenCaptureKit, behavior: .permissionDenied)],
            probe: PermissionProbeStub(.inconclusive)
        )
        let url = temporaryWAV()

        do {
            try await start(session, url: url)
            XCTFail("Expected the fallback's authorization failure")
        } catch RecorderError.permissionDenied {
            // expected
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testTerminalNoAudioWithBlockedProbeSurfacesAsPermissionDenied() async throws {
        let probe = PermissionProbeStub(.blocked)
        let session = makeSession(
            core: [
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData),
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
            ],
            fallback: [FakeRecorderBackend(identity: .screenCaptureKit, behavior: .structuralNoData)],
            probe: probe
        )
        let url = temporaryWAV()

        do {
            try await start(session, url: url)
            XCTFail("Expected a permission failure")
        } catch RecorderError.permissionDenied {
            // expected
        }
        XCTAssertEqual(probe.callCount, 1)
    }

    func testTerminalNoAudioWithInconclusiveProbeStaysNoAudioCaptured() async throws {
        let probe = PermissionProbeStub(.inconclusive)
        let session = makeSession(
            core: [
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData),
                FakeRecorderBackend(identity: .coreAudio, behavior: .structuralNoData)
            ],
            fallback: [FakeRecorderBackend(identity: .screenCaptureKit, behavior: .structuralNoData)],
            probe: probe
        )
        let url = temporaryWAV()

        do {
            try await start(session, url: url)
            XCTFail("Expected terminal no-audio failure")
        } catch RecorderError.noAudioCaptured {
            // expected: a route failure, not a permission claim
        }
        XCTAssertEqual(probe.callCount, 1)
    }

    @MainActor
    func testBlockedTapReachesThePermissionCardAndKeepsTheSilentRecording() async throws {
        let (viewModel, inbox, directory) = try makeViewModel(
            core: FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100)),
            probe: PermissionProbeStub(.blocked)
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        XCTAssertEqual(viewModel.recordingState, .permissionNeeded)
        XCTAssertTrue(viewModel.savedRecordingIsSilentFromBlockedCapture)
        let items = try inbox.listItems()
        XCTAssertEqual(items.count, 1)
        let saved = try XCTUnwrap(items.first?.fileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(viewModel.lastRecordedURL, saved)
    }

    @MainActor
    func testSilenceWithNothingPlayingDoesNotReachThePermissionCard() async throws {
        let (viewModel, inbox, directory) = try makeViewModel(
            core: FakeRecorderBackend(identity: .coreAudio, behavior: .healthy(sampleRate: 44_100)),
            probe: PermissionProbeStub(.authorized)
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        XCTAssertEqual(viewModel.recordingState, .idle)
        XCTAssertEqual(try inbox.listItems().count, 1)
    }

    @MainActor
    func testGenuineAudioIsSavedEvenWhenTheProbeWouldBlock() async throws {
        let probe = PermissionProbeStub(.blocked)
        let (viewModel, inbox, directory) = try makeViewModel(
            core: FakeRecorderBackend(identity: .coreAudio, behavior: .audible(sampleRate: 44_100)),
            probe: probe
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        try await recordAndStop(viewModel)

        XCTAssertEqual(viewModel.recordingState, .idle)
        XCTAssertEqual(try inbox.listItems().count, 1)
        XCTAssertEqual(probe.callCount, 0)
    }

    @MainActor
    private func makeViewModel(
        core: FakeRecorderBackend,
        probe: PermissionProbeStub,
        writerFactory: RecorderPCMWriterFactory? = nil
    ) throws -> (AudioRecorderViewModel, RecordingInboxStore, URL) {
        let session = makeSession(core: [core], fallback: [], probe: probe, writerFactory: writerFactory)
        let adapter = CoreAudioTapAdapter(sessionFactory: { session })
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("permission-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let inbox = RecordingInboxStore()
        let viewModel = AudioRecorderViewModel(
            capturePort: adapter,
            useCase: RecordSystemAudioUseCase(capturePort: adapter),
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

    private func makeSession(
        core: [FakeRecorderBackend],
        fallback: [FakeRecorderBackend],
        timeout: Duration = .milliseconds(20),
        debounce: Duration = .milliseconds(5),
        probe: PermissionProbeStub = PermissionProbeStub(.authorized),
        writerFactory: RecorderPCMWriterFactory? = nil
    ) -> ResilientSystemAudioRecordingSession {
        let coreQueue = BackendFactoryQueue(backends: core)
        let fallbackQueue = BackendFactoryQueue(backends: fallback)
        return ResilientSystemAudioRecordingSession(
            configuration: RecorderRecoveryConfiguration(startupTimeout: timeout, routeDebounce: debounce),
            coreAudioFactory: { coreQueue.next(identity: .coreAudio) },
            screenCaptureKitFactory: { fallbackQueue.next(identity: .screenCaptureKit) },
            permissionProbe: { probe.run() },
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
    private var backends: [FakeRecorderBackend]

    init(backends: [FakeRecorderBackend]) { self.backends = backends }

    func next(identity: RecorderCaptureBackendIdentity) -> any RecorderCaptureBackend {
        lock.lock()
        defer { lock.unlock() }
        if !backends.isEmpty { return backends.removeFirst() }
        return FakeRecorderBackend(identity: identity, behavior: .startFailure)
    }
}

private final class FakeRecorderBackend: @unchecked Sendable, RecorderCaptureBackend {
    enum Behavior {
        case healthy(sampleRate: Double, frames: AVAudioFrameCount = 256)
        case audible(sampleRate: Double, frames: AVAudioFrameCount = 256)
        case twoBuffers(sampleRate: Double)
        case structuralNoData
        case waitForExternalPCM
        case startFailure
        case permissionDenied
    }

    let identity: RecorderCaptureBackendIdentity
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
        identity: RecorderCaptureBackendIdentity,
        behavior: Behavior,
        onStart: @escaping @Sendable () -> Void = {},
        onPCM: @escaping @Sendable () -> Void = {},
        onStop: @escaping @Sendable () async -> Void = {}
    ) {
        self.identity = identity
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
        case .permissionDenied:
            throw RecorderError.permissionDenied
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
            outputDeviceUID: identity.rawValue,
            sourceSampleRate: sampleRate,
            sourceChannelCount: 2
        ))
        _ = callbacks.onPCM(snapshot.0, format, buffer, bytes)
    }
}

/// Stands in for the live tap probe; counts how often the session asks.
final class PermissionProbeStub: @unchecked Sendable {
    private let lock = NSLock()
    private let verdict: SystemAudioCapturePermissionVerdict
    private var calls = 0

    init(_ verdict: SystemAudioCapturePermissionVerdict) { self.verdict = verdict }

    var callCount: Int { lock.withLock { calls } }

    func run() -> SystemAudioCapturePermissionVerdict {
        lock.withLock {
            calls += 1
            return verdict
        }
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

private actor StreamLifetimeProbe {
    private(set) var valueCount = 0
    private(set) var finished = false
    func recordValue() { valueCount += 1 }
    func recordFinished() { finished = true }
}

private final class RecordingInboxStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [OutputInboxItem] = []
    func addItem(_ item: OutputInboxItem) throws { lock.withLock { items.append(item) } }
    func listItems() throws -> [OutputInboxItem] { lock.withLock { items } }
    func updateItem(_ item: OutputInboxItem) throws {
        lock.withLock {
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
            items[index] = item
        }
    }
    func refreshAvailability() throws {}
}
