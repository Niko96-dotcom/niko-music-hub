import AppCore
import AVFAudio
import Combine
import CoreTestSupport
import HubTestSupport
import XCTest
@testable import FeatureAudioRecorder

@MainActor
final class AudioRecorderViewModelTests: XCTestCase {
    func testStopDuringPermissionPromptExplainsWaitAndCancelledTake() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-prompt-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let startEntered = expectation(description: "startup reached permission prompt")
        let stopEntered = expectation(description: "stop waits for prompt")
        let port = PromptPendingCapturePort(onStart: { startEntered.fulfill() }, onStop: { stopEntered.fulfill() })
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port, useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: directory), outputInbox: OutputInboxModel(store: inbox)
        )
        await vm.startRecording()
        await fulfillment(of: [startEntered], timeout: 1)
        XCTAssertTrue(vm.captureStartupMessage?.contains("macOS") == true)
        let stop = Task { await vm.stopRecording() }
        await fulfillment(of: [stopEntered], timeout: 1)
        XCTAssertEqual(vm.recordingState, .stopping)
        XCTAssertTrue(vm.captureStartupMessage?.contains("finish stopping") == true)

        port.answerPrompt()
        await stop.value

        guard case .error(let error) = vm.recordingState,
              case .apiError(let message) = error else {
            return XCTFail("Expected an explicit cancelled-start explanation, got \(vm.recordingState)")
        }
        XCTAssertTrue(message.contains("start a new recording"))
        XCTAssertTrue(AudioRecorderView.cardFor(error, keptTake: nil).body.contains("start a new recording"))
        XCTAssertFalse(vm.isCaptureActive)
        XCTAssertNil(vm.captureStartupMessage)
        XCTAssertNil(vm.lastRecordedURL)
        XCTAssertTrue(try inbox.listItems().isEmpty)
    }

    func testStartingStatePersistsUntilCaptureReadiness() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-starting-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let startEntered = expectation(description: "capture start entered")
        let port = ReadinessControlledCapturePort(onStart: { startEntered.fulfill() })
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: InMemoryOutputInboxStore())
        )
        let recording = expectation(description: "recording only after readiness")
        var cancellable: AnyCancellable?
        cancellable = vm.$recordingState.sink { state in
            if state == .recording { recording.fulfill() }
        }

        await vm.startRecording()
        XCTAssertEqual(vm.recordingState, .starting)
        XCTAssertNil(vm.currentLevel)

        await fulfillment(of: [startEntered], timeout: 1)
        port.completeHealthyStart()
        await fulfillment(of: [recording], timeout: 1)
        XCTAssertEqual(vm.recordingState, .recording)
        await vm.stopRecording()
        cancellable?.cancel()
    }

    func testStartRecordingWhenPermissionDenied() async throws {
        let port = DenyingCapturePort()
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let outputInboxStore = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: outputInboxStore)
        )

        await vm.startRecording()

        if case .permissionNeeded = vm.recordingState {
            // pass
        } else {
            XCTFail("Expected .permissionNeeded but got \(vm.recordingState)")
        }
    }

    func testStartRecordingWhenIncompatibleMacOS() async throws {
        let port = IncompatibleCapturePort()
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let outputInboxStore = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: outputInboxStore)
        )

        await vm.startRecording()

        if case .incompatibleMacOS = vm.recordingState {
            // pass
        } else {
            XCTFail("Expected .incompatibleMacOS but got \(vm.recordingState)")
        }
    }

    // NMH-043: the Dismiss action on error cards must hide the card.
    func testDismissErrorReturnsToIdle() async throws {
        let port = StartFailingCapturePort(error: .writeError("disk full"))
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let outputInboxStore = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: outputInboxStore)
        )

        await vm.startRecording()

        // The capture failure surfaces from the recording task; wait for it.
        try await waitUntil("the capture failure to surface", on: vm) {
            if case .error = vm.recordingState { true } else { false }
        }
        guard case .error = vm.recordingState else {
            XCTFail("Expected .error but got \(vm.recordingState)")
            return
        }

        vm.dismissError()

        XCTAssertEqual(vm.recordingState, .idle)
    }

    // NMH-043: the Dismiss action on the incompatible-macOS card must hide it.
    func testDismissIncompatibleMacOSReturnsToIdle() async throws {
        let port = IncompatibleCapturePort()
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let outputInboxStore = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: outputInboxStore)
        )

        await vm.startRecording()

        guard case .incompatibleMacOS = vm.recordingState else {
            XCTFail("Expected .incompatibleMacOS but got \(vm.recordingState)")
            return
        }

        vm.dismissError()

        XCTAssertEqual(vm.recordingState, .idle)
    }

    // NMH-064: with an empty override the idle preview equals the name the
    // next take will use.
    func testProposedFilenameTracksUseCase() throws {
        let frozen = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )))
        let port = MockAudioCapturePort()
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: InMemoryOutputInboxStore()),
            now: { frozen }
        )

        XCTAssertTrue(vm.filenameOverride.isEmpty)
        XCTAssertEqual(vm.proposedFilename, useCase.generateOutputFilename(override: nil, now: { frozen }))
        XCTAssertEqual(vm.proposedFilename, "Recording 2020-01-02 03-04-05.wav")
    }

    func testInitialMaxDurationMinutesSeededFromSettingsValue() {
        let port = MockAudioCapturePort()
        let useCase = RecordSystemAudioUseCase(capturePort: port)
        let outputInboxStore = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: useCase,
            destination: .noProtectedRoots(at: URL(fileURLWithPath: "/tmp")),
            outputInbox: OutputInboxModel(store: outputInboxStore),
            initialMaxDurationMinutes: 90
        )

        XCTAssertEqual(vm.maxDurationMinutes, 90)
    }

    func testStopRecordingFinalizesAndAddsOutputInboxItem() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: true)
        // The real store at a temp path, so the row is read back from disk below.
        let inboxURL = tempDir.appendingPathComponent("output-inbox.json")
        let outputInbox = OutputInboxModel { onDidChange in
            JSONOutputInboxStore(storageURL: inboxURL, onDidChange: onDidChange)
        }
        let inbox = outputInbox.store
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: outputInbox
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        XCTAssertEqual(vm.recordingState, .idle)
        let items = try inbox.listItems()
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.tool, .audioRecorder)
        XCTAssertTrue(OutputHandoff.isDragReady(item), "the saved take must be a real file the inbox can hand off")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(vm.lastRecordedURL).path))
        XCTAssertTrue(vm.showSaveConfirmation)

        // The saved take tops the page's list: the store's change signal refreshed the model.
        try await waitUntil("the saved take listed", on: vm.outputInbox) {
            vm.recentOutputs.first?.fileURL.standardizedFileURL == vm.lastRecordedURL?.standardizedFileURL
        }

        // A second store on the same file (the next launch) reads the same one row back.
        let reread = try JSONOutputInboxStore(storageURL: inboxURL).listItems()
        XCTAssertEqual(reread.count, 1)
        let stored = try XCTUnwrap(reread.first)
        XCTAssertEqual(stored.sourceToolID.rawValue, "audio-recorder")
        XCTAssertTrue(OutputHandoff.isDragReady(stored), "the stored take must be a real file the inbox can hand off")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stored.fileURL.path))
        XCTAssertEqual(stored.fileURL.standardizedFileURL, try XCTUnwrap(vm.lastRecordedURL).standardizedFileURL)
    }

    func testRecentOutputsShowTheFiveNewestTakesOnAppear() async throws {
        let inbox = InMemoryOutputInboxStore()
        for second in 1...6 {
            try inbox.addItem(OutputInboxItem(
                fileURL: URL(fileURLWithPath: "/tmp/recorder-recent/take-\(second).wav"),
                sourceToolID: HubTool.audioRecorder,
                createdAt: Date(timeIntervalSince1970: TimeInterval(second)),
                status: .available
            ))
        }
        try inbox.addItem(OutputInboxItem(
            fileURL: URL(fileURLWithPath: "/tmp/recorder-recent/converted.wav"),
            sourceToolID: .wavConverter,
            createdAt: Date(timeIntervalSince1970: 100),
            status: .available
        ))
        let port = WritingCapturePort(writesAudioFrames: true)
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: FileManager.default.temporaryDirectory),
            outputInbox: OutputInboxModel(store: inbox)
        )

        vm.onAppear()
        await vm.outputInbox.waitForIdle()

        XCTAssertEqual(
            vm.recentOutputs.map(\.fileURL.lastPathComponent),
            ["take-6.wav", "take-5.wav", "take-4.wav", "take-3.wav", "take-2.wav"]
        )
    }

    func testDismissSaveConfirmationClearsBannerFlag() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-dismiss-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: true)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        XCTAssertTrue(vm.showSaveConfirmation)
        let recordedURL = try XCTUnwrap(vm.lastRecordedURL)

        vm.dismissSaveConfirmation()

        XCTAssertFalse(vm.showSaveConfirmation)
        XCTAssertEqual(vm.lastRecordedURL, recordedURL)
    }

    func testInboxAddFailureKeepsRecordingSuccessWithWarning() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: true)
        let inbox = ThrowingOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        let recordedURL = try XCTUnwrap(vm.lastRecordedURL)
        XCTAssertEqual(vm.recordingState, .idle)
        XCTAssertTrue(vm.showSaveConfirmation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordedURL.path))
        XCTAssertTrue(vm.handoffWarningMessage?.contains("Output Inbox") == true)
    }

    func testStartRecordingCreatesMissingOutputDirectoryAndAddsInboxItem() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-missing-parent-\(UUID().uuidString)", isDirectory: true)
        let missingOutputDirectory = tempRoot.appendingPathComponent("Nested", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let port = WritingCapturePort(writesAudioFrames: true)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: missingOutputDirectory),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: missingOutputDirectory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
        XCTAssertEqual(vm.recordingState, .idle)
        XCTAssertEqual(try inbox.listItems().count, 1)
        XCTAssertEqual(vm.lastRecordedURL?.pathExtension.lowercased(), "wav")
    }

    func testNaturalStreamEndFinalizesRecordingThroughViewModel() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-natural-end-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = NaturalEndCapturePort()
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await waitUntil("the take to be saved", on: vm) { vm.showSaveConfirmation }

        XCTAssertEqual(port.stopCallCount, 1)
        XCTAssertEqual(vm.recordingState, .idle)
        XCTAssertEqual(try inbox.listItems().count, 1)
        XCTAssertNotNil(vm.lastRecordedURL)
    }

    func testMaxDurationAutoFinishFinalizesWAVAndInboxItem() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-max-duration-deterministic-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = NaturalEndCapturePort()
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )
        vm.maxDurationMinutes = 1

        await vm.startRecording()
        try await waitUntil("the take to be saved", on: vm) { vm.showSaveConfirmation }

        let receivedMaxDuration = try XCTUnwrap(port.receivedMaxDuration)
        XCTAssertEqual(receivedMaxDuration, 60, accuracy: 0.001)
        XCTAssertEqual(port.stopCallCount, 1)
        XCTAssertEqual(vm.recordingState, .idle)
        let recordedURL = try XCTUnwrap(vm.lastRecordedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recordedURL.path))
        XCTAssertEqual(recordedURL.pathExtension.lowercased(), "wav")
        let item = try XCTUnwrap(try inbox.listItems().first)
        XCTAssertEqual(item.sourceToolID.rawValue, "audio-recorder")
        XCTAssertEqual(item.status, .available)
        XCTAssertEqual(item.fileURL.standardizedFileURL, recordedURL.standardizedFileURL)
    }

    /// T15 (ADR-019): a take is work quit must not cut off, but it is not a
    /// job, so it registers unlisted; quit's cancel stops and saves it.
    func testActiveTakeRegistersUnlistedBlockingWorkAndCancelFinalizesWAV() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-quit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: true)
        let inbox = InMemoryOutputInboxStore()
        let center = ShellJobStatusCenter(jobRunner: JobRunner())
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox),
            jobStatusCenter: center
        )
        XCTAssertTrue(center.quitBlockingWork.isEmpty)

        await vm.startRecording()
        try await port.started.wait("the capture to start")

        let work = center.quitBlockingWork
        XCTAssertEqual(work.count, 1)
        let take = try XCTUnwrap(work.first)
        XCTAssertEqual(take.id, ShellJobExtraSourceID.audioRecorder.rawValue)
        XCTAssertTrue(take.blocksQuit)
        XCTAssertFalse(take.listed)
        XCTAssertTrue(center.jobs.isEmpty, "A take is not shown in the jobs strip")
        guard case .ask = HubTerminationCoordinator(jobStatusCenter: center).decision() else {
            return XCTFail("Quit must ask while a take is recording")
        }

        center.cancelAllForQuit()
        try await waitUntil("the take to be saved", on: vm) { vm.showSaveConfirmation }

        XCTAssertFalse(port.recording)
        XCTAssertEqual(vm.recordingState, .idle)
        let recordedURL = try XCTUnwrap(vm.lastRecordedURL)
        XCTAssertEqual(recordedURL.pathExtension.lowercased(), "wav")
        XCTAssertGreaterThan(try AVAudioFile(forReading: recordedURL).length, 0)
        let item = try XCTUnwrap(try inbox.listItems().first)
        XCTAssertEqual(item.sourceToolID.rawValue, "audio-recorder")
        XCTAssertEqual(item.status, .available)
        XCTAssertEqual(item.fileURL.standardizedFileURL, recordedURL.standardizedFileURL)
        XCTAssertTrue(center.quitBlockingWork.isEmpty)
        XCTAssertFalse(center.hasUnfinishedQuitBlockingWork)
    }

    func testDuplicateStartsOnlyStartCaptureOnce() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-duplicate-start-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = DelayedStartCapturePort()
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        let first = Task { await vm.startRecording() }
        try await port.permissionChecked.wait("the first start to check permission")
        // The duplicate, while the first start is still in flight: the guard returns it at once.
        let duplicate = Task { await vm.startRecording() }
        do {
            try await waitFor("the duplicate start to return while the first is in flight", duplicate)
        } catch {
            // A broken guard parks the duplicate at the permission check too: release both.
            port.permissionAnswer.signal()
            throw error
        }
        port.permissionAnswer.signal()
        try await waitFor("the first start", first)

        try await port.started.wait("the capture to start")
        // Both starts have returned, so no other start of the capture can follow.
        XCTAssertEqual(port.startRecordingCallCount, 1)

        await vm.stopRecording()
    }

    func testStopErrorClearsRecordingStateAndPublishesError() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-stop-error-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = StopFailingOnceCapturePort()
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        XCTAssertEqual(vm.recordingState, .error(.apiError("forced stop failure")))
        XCTAssertFalse(vm.isRecording)
        XCTAssertEqual(try inbox.listItems().count, 0)

        await vm.startRecording()
        try await port.started.wait("the second capture to start", times: 2)
        XCTAssertEqual(port.startRecordingCallCount, 2)
        await vm.stopRecording()
        XCTAssertEqual(vm.recordingState, .idle)
    }

    func testNoAudioCapturedRemainsCaptureFailureWithoutClaimingPermissionDenied() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-no-audio-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: false, inputFrameCount: 0)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        guard case .error(.noAudioCaptured) = vm.recordingState else {
            return XCTFail("Expected a no-audio failure, got \(vm.recordingState)")
        }
        XCTAssertEqual(try inbox.listItems().count, 0)
    }

    func testPermissionClassAPIErrorMapsToPermissionNeeded() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-tcc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = StartFailingCapturePort(
            error: .apiError("AudioDeviceStart not authorized (TCC)")
        )
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: InMemoryOutputInboxStore())
        )

        await vm.startRecording()
        try await waitUntil("the permission card", on: vm) { vm.recordingState == .permissionNeeded }

        XCTAssertEqual(vm.recordingState, .permissionNeeded)
    }

    func testMentioningPrivacySettingsDoesNotEstablishDenial() {
        for message in [
            "No frames. Check Screen & System Audio Recording permission.",
            "Screen recording stream stopped unexpectedly",
            "TCC permission was granted but the audio device is unavailable"
        ] {
            XCTAssertEqual(RecordingDisplayState.presentation(for: .apiError(message)), .error(.apiError(message)))
        }
    }

    func testPresentationMapsNoAudioAndPermissionClassErrors() {
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .noAudioCaptured("no frames")),
            .error(.noAudioCaptured("no frames"))
        )
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .apiError("not authorized to capture system audio")),
            .permissionNeeded
        )
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .permissionDenied),
            .permissionNeeded
        )
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .apiError("forced stop failure")),
            .error(.apiError("forced stop failure"))
        )
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .writeError("disk full")),
            .error(.writeError("disk full"))
        )
        XCTAssertEqual(
            RecordingDisplayState.presentation(for: .verificationFailed("Recording contained no audio frames.")),
            .error(.verificationFailed("Recording contained no audio frames."))
        )
    }

    // L200: unusual stored durations are omitted instead of trapping or printing "0:-5".
    func testDurationLabelRejectsNonFiniteNegativeAndHugeValues() {
        XCTAssertEqual(AudioRecorderView.durationLabel(for: "125.4"), "2:05")
        XCTAssertEqual(AudioRecorderView.durationLabel(for: "0"), "0:00")
        XCTAssertNil(AudioRecorderView.durationLabel(for: "-5"))
        XCTAssertNil(AudioRecorderView.durationLabel(for: "nan"))
        XCTAssertNil(AudioRecorderView.durationLabel(for: "inf"))
        XCTAssertNil(AudioRecorderView.durationLabel(for: "1e20"))
        XCTAssertNil(AudioRecorderView.durationLabel(for: "abc"))
    }

    func testStopRecordingRejectsEmptyWAVHeader() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: false)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        guard case .error(.verificationFailed(let message)) = vm.recordingState else {
            XCTFail("Expected verification failure, got \(vm.recordingState)")
            return
        }
        XCTAssertTrue(message.hasPrefix("Recording contained no audio frames."))
        XCTAssertTrue(message.contains("callbacks=3"))
        XCTAssertTrue(message.contains("inputFrames=1024"))
        XCTAssertTrue(message.contains("writtenFrames=0"))
        XCTAssertEqual(try inbox.listItems().count, 0)
    }

    func testStopRecordingRejectsResultsWithWriteErrors() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-write-errors-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: true, writeErrorCount: 2)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        guard case .error(.writeError(let message)) = vm.recordingState else {
            XCTFail("Expected writeError, got \(vm.recordingState)")
            return
        }
        XCTAssertTrue(message.contains("write failed"))
        XCTAssertTrue(message.contains("writeErrors=2") || message.contains("2 errors"))
        XCTAssertEqual(try inbox.listItems().count, 0)
        // The written frames are kept for recovery, and the error says where.
        let recorded = try XCTUnwrap(port.recordedOutputURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorded.path))
        XCTAssertTrue(message.contains(recorded.path))
    }

    func testVerificationRejectingANonemptyTakeKeepsItOutOfTheInboxAndNamesItsPath() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-verify-keep-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // The file holds 512 written frames at 44.1 kHz; the result claims 48 kHz, so the
        // verifier (not the write-error diagnostics) is what rejects the take.
        let port = WritingCapturePort(writesAudioFrames: true, reportedSampleRate: 48_000)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        let recorded = try XCTUnwrap(port.recordedOutputURL)
        guard case .error(.verificationFailed(let message)) = vm.recordingState else {
            return XCTFail("Expected verification failure, got \(vm.recordingState)")
        }
        XCTAssertTrue(message.contains("Expected WAV sample rate 48000Hz, got 44100Hz."), message)
        XCTAssertTrue(message.contains(recorded.path), "the error says where the audio was kept")
        XCTAssertEqual(try inbox.listItems().count, 0, "an unverified take is never offered as a recording")
        XCTAssertNil(vm.lastRecordedURL)
        XCTAssertFalse(vm.showSaveConfirmation)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorded.path))
        let kept = try AVAudioFile(forReading: recorded)
        XCTAssertEqual(kept.length, 512, "every written frame survives the rejection")
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: kept.processingFormat, frameCapacity: 512))
        try kept.read(into: samples)
        let channel = try XCTUnwrap(samples.floatChannelData)[0]
        XCTAssertEqual((0..<512).map { channel[$0] }, (0..<512).map { Float($0 % 32) / 32.0 })

        XCTAssertEqual(vm.keptPartialTakeURL?.standardizedFileURL, recorded.standardizedFileURL)
        let card = AudioRecorderView.cardFor(.verificationFailed(message), keptTake: vm.keptPartialTakeURL)
        XCTAssertTrue(card.body.contains("kept as “\(recorded.lastPathComponent)”"), card.body)
        XCTAssertFalse(card.body.contains(recorded.deletingLastPathComponent().path), "the card names the file, not its folder path")
        XCTAssertEqual(card.recoveryActions.map(\.label), ["Show Kept Take", "Try Again"])
        vm.dismissError()
        XCTAssertNil(vm.keptPartialTakeURL)
    }

    func testFailedVerificationRemovesIncompleteOutput() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-vm-remove-failed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let port = WritingCapturePort(writesAudioFrames: false)
        let inbox = InMemoryOutputInboxStore()
        let vm = AudioRecorderViewModel(
            capturePort: port,
            useCase: RecordSystemAudioUseCase(capturePort: port),
            destination: .noProtectedRoots(at: tempDir),
            outputInbox: OutputInboxModel(store: inbox)
        )

        await vm.startRecording()
        try await port.started.wait("the capture to start")
        await vm.stopRecording()

        let failedURL = try XCTUnwrap(port.recordedOutputURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: failedURL.path))
        XCTAssertEqual(try inbox.listItems().count, 0)
        XCTAssertNil(vm.keptPartialTakeURL, "a removed empty take is not offered")
    }
}

private final class DenyingCapturePort: AudioCapturePort, @unchecked Sendable {
    var recording: Bool = false

    func checkPermission() async -> RecorderPermissionState {
        .denied(needsSettings: true)
    }

    func requestPermission() async -> RecorderPermissionState {
        .denied(needsSettings: true)
    }

    func isCompatibleMacOS() -> Bool {
        true
    }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        AsyncStream { _ in }
    }

    func stopRecording() async throws -> RecorderResult {
        RecorderResult(outputURL: URL(fileURLWithPath: "/tmp/test.wav"), duration: 0, sampleRate: 44100, bitDepth: 24, channelCount: 2)
    }
}

private final class IncompatibleCapturePort: AudioCapturePort, @unchecked Sendable {
    var recording: Bool = false

    func checkPermission() async -> RecorderPermissionState {
        .authorized
    }

    func requestPermission() async -> RecorderPermissionState {
        .authorized
    }

    func isCompatibleMacOS() -> Bool {
        false
    }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        AsyncStream { _ in }
    }

    func stopRecording() async throws -> RecorderResult {
        RecorderResult(outputURL: URL(fileURLWithPath: "/tmp/test.wav"), duration: 0, sampleRate: 44100, bitDepth: 24, channelCount: 2)
    }
}

private final class MockAudioCapturePort: AudioCapturePort, @unchecked Sendable {
    var recording: Bool = false

    func checkPermission() async -> RecorderPermissionState {
        .authorized
    }

    func requestPermission() async -> RecorderPermissionState {
        .authorized
    }

    func isCompatibleMacOS() -> Bool {
        true
    }

    /// No test in this file starts it; a started take would end by itself at once.
    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        AsyncStream { $0.finish() }
    }

    func stopRecording() async throws -> RecorderResult {
        RecorderResult(outputURL: URL(fileURLWithPath: "/tmp/test.wav"), duration: 0.1, sampleRate: 44100, bitDepth: 24, channelCount: 2)
    }
}

private final class StartFailingCapturePort: AudioCapturePort, @unchecked Sendable {
    var recording: Bool = false
    private let error: RecorderError

    init(error: RecorderError) {
        self.error = error
    }

    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        throw error
    }

    func stopRecording() async throws -> RecorderResult {
        throw RecorderError.apiError("No active recording")
    }
}

private final class WritingCapturePort: AudioCapturePort, @unchecked Sendable {
    private let writesAudioFrames: Bool
    private let writeErrorCount: Int
    private let inputFrameCount: Int64
    private let lock = NSLock()
    private var storedContinuation: AsyncStream<RecorderAudioLevel>.Continuation?
    private var storedOutputURL: URL?
    private var storedRecording = false
    private var continuation: AsyncStream<RecorderAudioLevel>.Continuation? {
        get { lock.withLock { storedContinuation } }
        set { lock.withLock { storedContinuation = newValue } }
    }
    private var outputURL: URL? {
        get { lock.withLock { storedOutputURL } }
        set { lock.withLock { storedOutputURL = newValue } }
    }
    var recordedOutputURL: URL? { outputURL }
    var recording: Bool {
        get { lock.withLock { storedRecording } }
        set { lock.withLock { storedRecording = newValue } }
    }
    /// Signals each start, once the port records.
    let started = TestEvent()

    private let reportedSampleRate: Int

    init(
        writesAudioFrames: Bool,
        writeErrorCount: Int = 0,
        inputFrameCount: Int64 = 1024,
        reportedSampleRate: Int = 44_100
    ) {
        self.reportedSampleRate = reportedSampleRate
        self.writesAudioFrames = writesAudioFrames
        self.writeErrorCount = writeErrorCount
        self.inputFrameCount = inputFrameCount
    }

    func checkPermission() async -> RecorderPermissionState {
        .authorized
    }

    func requestPermission() async -> RecorderPermissionState {
        .authorized
    }

    func isCompatibleMacOS() -> Bool {
        true
    }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        self.outputURL = outputURL
        let stream = AsyncStream<RecorderAudioLevel> { continuation in
            self.continuation = continuation
            continuation.yield(RecorderAudioLevel(peak: 0.5, average: 0.25, elapsedTime: 0.1))
        }
        recording = true
        started.signal()
        return stream
    }

    func stopRecording() async throws -> RecorderResult {
        guard let outputURL else {
            throw RecorderError.apiError("Missing output URL")
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        var file: AVAudioFile? = try AVAudioFile(forWriting: outputURL, settings: settings)
        if writesAudioFrames {
            let format = try XCTUnwrap(file?.processingFormat)
            let frameCount: AVAudioFrameCount = 512
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
            buffer.frameLength = frameCount
            if let channelData = buffer.floatChannelData {
                for channel in 0..<Int(format.channelCount) {
                    for frame in 0..<Int(frameCount) {
                        channelData[channel][frame] = Float(frame % 32) / 32.0
                    }
                }
            }
            try file!.write(from: buffer)
        }
        // AVAudioFile finalizes its WAV header when released. Drop the last
        // writer reference before AudioRecorderViewModel verifies/reopens it so
        // this fixture is independent of ARC lifetime optimization.
        file = nil

        recording = false
        continuation?.finish()
        return RecorderResult(
            outputURL: outputURL,
            duration: writesAudioFrames ? 0.1 : 0,
            sampleRate: reportedSampleRate,
            bitDepth: 24,
            channelCount: 2,
            frameCount: writesAudioFrames ? 512 : 0,
            diagnostics: RecorderDiagnostics(
                outputDeviceUID: "test-output",
                tapSampleRate: 44_100,
                tapChannelCount: 2,
                ioCallbackCount: 3,
                inputBufferCallbackCount: 3,
                inputFrameCount: inputFrameCount,
                convertedFrameCount: writesAudioFrames ? 512 : 0,
                writtenFrameCount: writesAudioFrames ? 512 : 0,
                writeErrorCount: writeErrorCount
            )
        )
    }
}

private final class PromptPendingCapturePort: AudioCapturePort, @unchecked Sendable {
    private let lock = NSLock()
    private var start: CheckedContinuation<AsyncStream<RecorderAudioLevel>, any Error>?
    private var stop: CheckedContinuation<Void, Never>?
    private let onStart: @Sendable () -> Void
    private let onStop: @Sendable () -> Void
    var recording: Bool { false }

    init(onStart: @escaping @Sendable () -> Void, onStop: @escaping @Sendable () -> Void) {
        self.onStart = onStart
        self.onStop = onStop
    }

    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { start = continuation }
            onStart()
        }
    }

    func stopRecording() async throws -> RecorderResult {
        await withCheckedContinuation { continuation in
            lock.withLock { stop = continuation }
            onStop()
        }
        throw CancellationError()
    }

    func answerPrompt() {
        let pending = lock.withLock { () -> (CheckedContinuation<AsyncStream<RecorderAudioLevel>, any Error>?, CheckedContinuation<Void, Never>?) in
            defer { start = nil; stop = nil }
            return (start, stop)
        }
        pending.0?.resume(throwing: CancellationError())
        pending.1?.resume()
    }
}

private final class ReadinessControlledCapturePort: AudioCapturePort, @unchecked Sendable {
    private let lock = NSLock()
    private var startContinuation: CheckedContinuation<AsyncStream<RecorderAudioLevel>, any Error>?
    private var levelContinuation: AsyncStream<RecorderAudioLevel>.Continuation?
    private var outputURL: URL?
    private var _recording = false
    private let onStart: @Sendable () -> Void

    init(onStart: @escaping @Sendable () -> Void) {
        self.onStart = onStart
    }

    var recording: Bool { lock.withLock { _recording } }
    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(
        outputURL: URL,
        preset: AudioPreset,
        maxDuration: TimeInterval?
    ) async throws -> AsyncStream<RecorderAudioLevel> {
        lock.withLock { self.outputURL = outputURL }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { startContinuation = continuation }
            onStart()
        }
    }

    func completeHealthyStart() {
        let stream = AsyncStream<RecorderAudioLevel> { continuation in
            lock.withLock { levelContinuation = continuation }
            continuation.yield(RecorderAudioLevel(peak: 0, average: 0, elapsedTime: 0.01))
        }
        let pending = lock.withLock { () -> CheckedContinuation<AsyncStream<RecorderAudioLevel>, any Error>? in
            _recording = true
            let value = startContinuation
            startContinuation = nil
            return value
        }
        pending?.resume(returning: stream)
    }

    func stopRecording() async throws -> RecorderResult {
        guard let url = lock.withLock({ outputURL }) else {
            throw RecorderError.apiError("Missing output URL")
        }
        try NaturalEndCapturePort.writeValidWAV(to: url)
        lock.withLock { _recording = false }
        levelContinuation?.finish()
        return RecorderResult(
            outputURL: url,
            duration: 0.1,
            sampleRate: 44_100,
            bitDepth: 24,
            channelCount: 2,
            frameCount: 512
        )
    }
}

private final class NaturalEndCapturePort: AudioCapturePort, @unchecked Sendable {
    private var outputURL: URL?
    var recording = false
    var stopCallCount = 0
    var receivedMaxDuration: TimeInterval?

    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        self.outputURL = outputURL
        receivedMaxDuration = maxDuration
        recording = true
        // One level, then the stream ends by itself, as at the duration limit.
        return AsyncStream { continuation in
            continuation.yield(RecorderAudioLevel(peak: 0.4, average: 0.2, elapsedTime: 0.1))
            continuation.finish()
        }
    }

    func stopRecording() async throws -> RecorderResult {
        stopCallCount += 1
        recording = false
        return try writeValidRecording()
    }

    private func writeValidRecording() throws -> RecorderResult {
        guard let outputURL else {
            throw RecorderError.apiError("Missing output URL")
        }
        try Self.writeValidWAV(to: outputURL)
        return RecorderResult(outputURL: outputURL, duration: 0.1, sampleRate: 44_100, bitDepth: 24, channelCount: 2, frameCount: 512)
    }

    static func writeValidWAV(to outputURL: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: outputURL, settings: settings)
        let format = file.processingFormat
        let frameCount: AVAudioFrameCount = 512
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buffer.frameLength = frameCount
        if let channelData = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                for frame in 0..<Int(frameCount) {
                    channelData[channel][frame] = Float(frame % 32) / 32.0
                }
            }
        }
        try file.write(from: buffer)
    }
}

/// The permission check waits until the test signals `permissionAnswer`, so a second
/// start can arrive while the first one is in flight.
private final class DelayedStartCapturePort: AudioCapturePort, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<RecorderAudioLevel>.Continuation?
    private var outputURL: URL?
    private var storedRecording = false
    private var storedStartRecordingCallCount = 0
    var recording: Bool { lock.withLock { storedRecording } }
    var startRecordingCallCount: Int { lock.withLock { storedStartRecordingCallCount } }
    let permissionChecked = TestEvent()
    let permissionAnswer = TestEvent()
    let started = TestEvent()

    func checkPermission() async -> RecorderPermissionState {
        permissionChecked.signal()
        await permissionAnswer.parkUntilSignaled()
        return .authorized
    }

    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        let stream = lock.withLock {
            storedStartRecordingCallCount += 1
            self.outputURL = outputURL
            let stream = AsyncStream<RecorderAudioLevel> { continuation in
                self.continuation = continuation
                continuation.yield(RecorderAudioLevel(peak: 0.2, average: 0.1, elapsedTime: 0.1))
            }
            storedRecording = true
            return stream
        }
        started.signal()
        return stream
    }

    func stopRecording() async throws -> RecorderResult {
        let outputURL = try lock.withLock {
            guard let outputURL = self.outputURL else {
                throw RecorderError.apiError("Missing output URL")
            }
            return outputURL
        }
        try NaturalEndCapturePort.writeValidWAV(to: outputURL)
        lock.withLock {
            storedRecording = false
            continuation?.finish()
        }
        return RecorderResult(outputURL: outputURL, duration: 0.1, sampleRate: 44_100, bitDepth: 24, channelCount: 2, frameCount: 512)
    }
}

private final class StopFailingOnceCapturePort: AudioCapturePort, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<RecorderAudioLevel>.Continuation?
    private var outputURL: URL?
    private var shouldFailStop = true
    private var storedRecording = false
    private var storedStartRecordingCallCount = 0
    var recording: Bool { lock.withLock { storedRecording } }
    var startRecordingCallCount: Int { lock.withLock { storedStartRecordingCallCount } }
    let started = TestEvent()

    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        let stream = lock.withLock {
            storedStartRecordingCallCount += 1
            self.outputURL = outputURL
            let stream = AsyncStream<RecorderAudioLevel> { continuation in
                self.continuation = continuation
                continuation.yield(RecorderAudioLevel(peak: 0.3, average: 0.2, elapsedTime: 0.1))
            }
            storedRecording = true
            return stream
        }
        started.signal()
        return stream
    }

    func stopRecording() async throws -> RecorderResult {
        let outputURL = try lock.withLock {
            guard let outputURL = self.outputURL else {
                throw RecorderError.apiError("Missing output URL")
            }
            storedRecording = false
            continuation?.finish()
            if shouldFailStop {
                shouldFailStop = false
                throw RecorderError.apiError("forced stop failure")
            }
            return outputURL
        }
        try NaturalEndCapturePort.writeValidWAV(to: outputURL)
        return RecorderResult(outputURL: outputURL, duration: 0.1, sampleRate: 44_100, bitDepth: 24, channelCount: 2, frameCount: 512)
    }
}

/// Locked: `outputInbox` reads it off the main actor while the view model writes on it.
private final class InMemoryOutputInboxStore: OutputInboxStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [OutputInboxItem] = []

    func listItems() throws -> [OutputInboxItem] { lock.withLock { items } }
    func addItem(_ item: OutputInboxItem) throws { lock.withLock { items.append(item) } }
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}

private struct ThrowingOutputInboxStore: OutputInboxStore {
    func listItems() throws -> [OutputInboxItem] { [] }
    func addItem(_ item: OutputInboxItem) throws {
        throw FixtureOutputInboxError.forced
    }
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}

private enum FixtureOutputInboxError: LocalizedError {
    case forced

    var errorDescription: String? {
        "forced inbox failure"
    }
}
