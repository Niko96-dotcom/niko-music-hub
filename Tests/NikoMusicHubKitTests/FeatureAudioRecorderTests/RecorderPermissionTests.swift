@testable import NikoMusicHubKit
import AVFAudio
import XCTest

final class RecorderPermissionTests: XCTestCase {
    // MARK: - Digital silence detection

    func testFloatSamplesThatRoundToZeroIn24BitAreDigitalSilence() throws {
        let lsb = Float(1) / Float(1 << 23)
        let buffer = try makeFloatBuffer(frames: 256)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        channels[0][10] = 0.49 * lsb
        channels[1][20] = -0.5 * lsb // rounds half up, to 0
        channels[0][30] = -0.0
        XCTAssertFalse(RecorderPCMWriterPipeline.storesNonZeroSample(buffer, bitDepth: 24))

        channels[1][40] = 0.5 * lsb // rounds half up, to 1
        XCTAssertTrue(RecorderPCMWriterPipeline.storesNonZeroSample(buffer, bitDepth: 24))
    }

    func testInterleavedInt16NonZeroSampleIsDetected() throws {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 64))
        buffer.frameLength = 64
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for index in 0..<128 { samples[index] = 0 }
        XCTAssertFalse(RecorderPCMWriterPipeline.storesNonZeroSample(buffer, bitDepth: 24))
        samples[127] = 1
        XCTAssertTrue(RecorderPCMWriterPipeline.storesNonZeroSample(buffer, bitDepth: 24))
    }

    private func makeFloatBuffer(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 2, interleaved: false))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<2 {
            for frame in 0..<Int(frames) { channels[channel][frame] = 0 }
        }
        return buffer
    }
}
