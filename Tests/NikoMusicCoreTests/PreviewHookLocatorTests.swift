import AVFoundation
import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class PreviewHookLocatorTests: XCTestCase {
    /// The search reads the file once; the answer is that of a search that seeks to every window.
    func testTheHookIsTheOneOfASearchThatSeeksToEveryWindow() throws {
        var random = SystemRandomNumberGenerator()
        for (rate, channels) in [(11_025.0, 2), (8_000, 1)] as [(Double, AVAudioChannelCount)] {
            let levels = (0..<14).map { _ in Float.random(in: 0.05...0.9, using: &random) }
            let url = try write(levels: levels, rate: rate, channels: channels, settings: [AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false], pathExtension: "wav")
            XCTAssertEqual(PreviewHookLocator.hookStartSecondsSync(for: url), try seekingSearch(url), "\(rate) Hz, levels \(levels)")
        }
    }

    func testTheLoudPartOfACompressedFileIsFound() throws {
        let url = try write(levels: [0.1, 0.1, 0.1, 0.1, 0.1, 0.1, 0.8, 0.8, 0.1, 0.1, 0.1], rate: 16_000, channels: 1,
                            settings: [AVFormatIDKey: kAudioFormatMPEG4AAC], pathExtension: "m4a")
        XCTAssertEqual(PreviewHookLocator.hookStartSecondsSync(for: url), 4.5)
        XCTAssertEqual(try seekingSearch(url), 4.5)
    }

    func testAShortFileAndACancelledSearchHaveNoHook() async throws {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM]
        let short = try write(levels: [0.5, 0.5], rate: 8_000, channels: 1, settings: settings, pathExtension: "wav")
        XCTAssertNil(PreviewHookLocator.hookStartSecondsSync(for: short))
        let long = try write(levels: [0.1, 0.5, 0.9, 0.1], rate: 8_000, channels: 1, settings: settings, pathExtension: "wav")
        let search = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PreviewHookLocator.hookStartSeconds(for: long)
        }
        let cancelled = await search.value
        XCTAssertNil(cancelled)
        let finished = await PreviewHookLocator.hookStartSeconds(for: long)
        XCTAssertNotNil(finished)
    }

    /// The search as it was before it kept the overlap of two windows.
    private func seekingSearch(_ url: URL) throws -> TimeInterval {
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        let window = AVAudioFrameCount(rate * 2), hop = AVAudioFramePosition(rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: window))
        var best = (energy: -Double.infinity, start: AVAudioFramePosition(0))
        for start in stride(from: 0, through: file.length - AVAudioFramePosition(window), by: AVAudioFramePosition.Stride(hop)) {
            file.framePosition = start
            try file.read(into: buffer, frameCount: window)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            let frames = stride(from: 0, to: Int(buffer.frameLength), by: max(1, Int(buffer.frameLength) / 512))
            var sum = 0.0, count = 0
            for channel in 0..<Int(buffer.format.channelCount) {
                for frame in frames { sum += Double(channels[channel][frame]) * Double(channels[channel][frame]); count += 1 }
            }
            if sum / Double(count) > best.energy { best = (sum / Double(count), start) }
        }
        return max(0, Double(best.start) / rate - 1.5)
    }

    /// Noise with one level per second.
    private func write(levels: [Float], rate: Double, channels: AVAudioChannelCount, settings: [String: Any], pathExtension: String) throws -> URL {
        let url = TestAudio.temporaryURL("hook", extension: pathExtension)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forWriting: url, settings: settings.merging([AVSampleRateKey: rate, AVNumberOfChannelsKey: channels]) { $1 })
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate) * AVAudioFrameCount(levels.count)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(buffer.frameLength) { samples[channel][frame] = levels[frame / Int(rate)] * Float.random(in: -1...1) }
        }
        try file.write(from: buffer)
        return url
    }
}
