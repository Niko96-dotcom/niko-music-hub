import AVFAudio
@testable import NikoMusicHubKit
import XCTest

final class WAVRecorderWriterTests: XCTestCase {
    func testWAVWriterCreatesFileInThePresetFormat() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("test_writer_\(UUID().uuidString).wav")

        let writer = try WAVRecorderWriter(outputURL: outputURL, preset: .cubaseDefault)
        XCTAssertTrue(writer.isRecording)

        let result = try writer.finalize()
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputURL.path))
        XCTAssertEqual(result.sampleRate, 44100)
        XCTAssertEqual(result.bitDepth, 24)
        XCTAssertEqual(result.channelCount, 2)

        // The file on disk has the preset's format too.
        let audioFile = try AVAudioFile(forReading: outputURL)
        XCTAssertEqual(audioFile.fileFormat.sampleRate, 44100)
        XCTAssertEqual(Int(audioFile.fileFormat.streamDescription.pointee.mBitsPerChannel), 24)
        XCTAssertEqual(audioFile.fileFormat.channelCount, 2)

        try? FileManager.default.removeItem(at: outputURL)
    }

    func testWriteAfterFinalizeDoesNotChangeFrameCount() throws {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("test_write_after_finalize_\(UUID().uuidString).wav")

        let writer = try WAVRecorderWriter(outputURL: outputURL, preset: .cubaseDefault)
        let format = writer.processingFormat
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        buffer.frameLength = 256

        try writer.writeBuffer(buffer)
        let result = try writer.finalize()
        try writer.writeBuffer(buffer)

        XCTAssertFalse(writer.isRecording)
        XCTAssertEqual(writer.writtenFrameCount, result.frameCount)

        try? FileManager.default.removeItem(at: outputURL)
    }

    func testCurrentTimeCountsWrittenAudioNotWallTime() throws {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("test_current_time_\(UUID().uuidString).wav")
        let writer = try WAVRecorderWriter(outputURL: outputURL, preset: .cubaseDefault)
        defer { try? FileManager.default.removeItem(at: outputURL) }

        Thread.sleep(forTimeInterval: 0.2)
        XCTAssertEqual(writer.currentTime, 0)

        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 4_410))
        buffer.frameLength = 4_410
        try writer.writeBuffer(buffer)

        XCTAssertEqual(writer.currentTime, 0.1, accuracy: 0.000_001)
        let result = try writer.finalize()
        XCTAssertEqual(result.duration, 0.1, accuracy: 0.000_001)
    }

    func testRecorderDiagnosticsSummaryIncludesExactSourceAndOutputRates() {
        let diagnostics = RecorderDiagnostics(
            outputDeviceUID: "device",
            tapSampleRate: 48_000,
            tapChannelCount: 2,
            captureSampleRate: 48_000,
            outputSampleRate: 44_100
        )

        XCTAssertTrue(diagnostics.summary.contains("source=48000Hz/2ch"))
        XCTAssertTrue(diagnostics.summary.contains("output=44100Hz"))
    }
}
