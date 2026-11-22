import AVFoundation
import XCTest

/// Synthetic audio for scanner, preview and estimator tests: canonical mono 16-bit PCM WAV bytes and
/// mono files written through `AVAudioFile`. Every file lives in a temporary directory.
enum TestAudio {
    /// The 44-byte header of a mono 16-bit PCM WAV whose data chunk claims `frames` frames.
    static func wavHeader(sampleRate: UInt32, frames: Int) -> Data {
        func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func le16(_ value: UInt16) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let dataByteCount = UInt32(frames * 2)
        var data = Data("RIFF".utf8) + le32(36 + dataByteCount) + Data("WAVEfmt ".utf8) + le32(16)
        // PCM, mono, sample rate, byte rate, block align, bits per sample.
        data += le16(1) + le16(1) + le32(sampleRate) + le32(sampleRate * 2)
        data += le16(2) + le16(16)
        return data + Data("data".utf8) + le32(dataByteCount)
    }

    /// A complete mono 16-bit WAV of `frames` frames of silence.
    static func silentWAV(sampleRate: UInt32, frames: Int) -> Data {
        wavHeader(sampleRate: sampleRate, frames: frames) + Data(count: frames * 2)
    }

    /// A complete mono 16-bit WAV holding `samples`.
    static func wav(sampleRate: UInt32, samples: [Int16]) -> Data {
        samples.reduce(into: wavHeader(sampleRate: sampleRate, frames: samples.count)) { data, sample in
            withUnsafeBytes(of: UInt16(bitPattern: sample).littleEndian) { data.append(contentsOf: $0) }
        }
    }

    /// The `AVAudioFile` settings of a mono 16-bit integer PCM file.
    static func pcm16Settings(sampleRate: Double) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
    }

    /// Writes `seconds` of mono audio to `url` in the format `settings` names; `sample` gives each
    /// frame's value. The sample rate comes from `settings`.
    static func writeMono(
        to url: URL, settings: [String: Any], seconds: Double, sample: (_ frame: Int, _ sampleRate: Double) -> Float
    ) throws {
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let sampleRate = file.processingFormat.sampleRate
        let frames = AVAudioFrameCount(sampleRate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0..<Int(frames) {
            samples[frame] = sample(frame, sampleRate)
        }
        try file.write(from: buffer)
    }

    /// A new file URL in the temporary directory; the caller removes it.
    static func temporaryURL(_ prefix: String, extension pathExtension: String = "wav") -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString).\(pathExtension)")
    }
}
