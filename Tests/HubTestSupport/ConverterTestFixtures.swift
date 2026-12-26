import AVFoundation
import Foundation
import NikoMusicHubKit
import XCTest

/// Short PCM WAV sources for the converter tests.
package enum TestWAV {
    /// Writes `frameCount` frames of a repeating ramp to `url` in an integer (or, with `isFloat`, float)
    /// WAV of the given format.
    package static func write(
        to url: URL,
        sampleRate: Int,
        bitDepth: Int,
        channelCount: AVAudioChannelCount,
        isFloat: Bool = false,
        frameCount: AVAudioFrameCount = 512
    ) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: Int(channelCount),
            AVLinearPCMBitDepthKey: bitDepth,
            AVLinearPCMIsFloatKey: isFloat,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount),
            "Could not create test WAV buffer"
        )
        buffer.frameLength = frameCount
        // The buffer of an `AVAudioFile` is always Float32, whatever the file's bit depth.
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(channelCount) {
            for frame in 0..<Int(frameCount) {
                channels[channel][frame] = Float(frame % 32) / 32.0
            }
        }
        try file.write(from: buffer)
    }
}

/// The result a converter fake reports for `request`: a 44.1 kHz 24-bit WAV named after the source.
package func makeResult(
    for request: ConversionRequest,
    converterPath: AudioConverterPath = .native,
    channelCount: Int = 2
) -> ConversionResult {
    ConversionResult(
        sourceURL: request.sourceURL,
        outputURL: request.outputDirectory
            .appendingPathComponent(request.sourceURL.deletingPathExtension().lastPathComponent)
            .appendingPathExtension("wav"),
        spec: WAVOutputSpec(sampleRate: 44100, bitDepth: 24, channelCount: channelCount),
        converterPath: converterPath
    )
}
