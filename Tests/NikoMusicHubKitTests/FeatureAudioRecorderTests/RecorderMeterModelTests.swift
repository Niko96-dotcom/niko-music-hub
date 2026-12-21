@testable import NikoMusicHubKit
import AVFAudio
import Combine
import CoreTestSupport
import HubTestSupport
import XCTest

/// The level and the clock of a take reach the meter, and the page's view model stays silent.
@MainActor
final class RecorderMeterModelTests: XCTestCase {
    func testLevelsPublishOnTheMeterOnlyAndTheClockOncePerSecond() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-meter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let port = LevelFeedCapturePort()
        let viewModel = AudioRecorderViewModel(
            capturePort: port,
            destination: .noProtectedRoots(at: directory),
            outputInbox: OutputInboxModel(store: RecordingOutputInboxStore())
        )
        await viewModel.startRecording()
        try await waitUntil("the take to run", on: viewModel) { viewModel.isRecording }
        var pagePublishes = 0
        var shownSeconds: [Int] = []
        let subscriptions = [
            viewModel.objectWillChange.sink { pagePublishes += 1 },
            viewModel.meter.$elapsedSeconds.dropFirst().sink { shownSeconds.append($0) },
        ]
        defer { subscriptions.forEach { $0.cancel() } }

        for elapsedTime in [0.2, 0.99, 1.0, 1.5, 1.99, 2.1, 61.3] {
            port.levels.yield(RecorderAudioLevel(peak: Float(elapsedTime / 100), average: 0, elapsedTime: elapsedTime))
            try await waitUntil("the level at \(elapsedTime) s", on: viewModel.meter) {
                viewModel.currentLevel?.elapsedTime == elapsedTime
            }
            XCTAssertEqual(viewModel.meter.level?.peak, Float(elapsedTime / 100))
            XCTAssertEqual(viewModel.meter.elapsedSeconds, Int(elapsedTime))
        }

        XCTAssertEqual(pagePublishes, 0, "a level must not redraw the recorder page")
        XCTAssertEqual(shownSeconds, [1, 2, 61])

        await viewModel.stopRecording()

        XCTAssertTrue(viewModel.showSaveConfirmation)
        XCTAssertNil(viewModel.meter.level)
        XCTAssertEqual(viewModel.meter.elapsedSeconds, 0)
    }
}

/// The test yields every level; stop saves a short valid take.
private final class LevelFeedCapturePort: AudioCapturePort, @unchecked Sendable {
    /// `outputURL` is written by `startRecording` and read by `stopRecording`, never at once.
    private var outputURL: URL?
    private let stream: AsyncStream<RecorderAudioLevel>
    let levels: AsyncStream<RecorderAudioLevel>.Continuation
    var recording: Bool { outputURL != nil }

    init() {
        (stream, levels) = AsyncStream.makeStream()
    }

    func checkPermission() async -> RecorderPermissionState { .authorized }
    func requestPermission() async -> RecorderPermissionState { .authorized }
    func isCompatibleMacOS() -> Bool { true }

    func startRecording(outputURL: URL, preset: AudioPreset, maxDuration: TimeInterval?) async throws -> AsyncStream<RecorderAudioLevel> {
        self.outputURL = outputURL
        return stream
    }

    func stopRecording() async throws -> RecorderResult {
        guard let outputURL else { throw RecorderError.apiError("Missing output URL") }
        levels.finish()
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: outputURL, settings: settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 512)!
        buffer.frameLength = 512
        try file.write(from: buffer)
        return RecorderResult(outputURL: outputURL, duration: 0.1, sampleRate: 44_100, bitDepth: 24, channelCount: 2, frameCount: 512)
    }
}
