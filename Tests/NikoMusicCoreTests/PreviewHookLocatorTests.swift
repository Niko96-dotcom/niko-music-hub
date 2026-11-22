import XCTest
@testable import NikoMusicCore

final class PreviewHookLocatorTests: XCTestCase {
    func testFindsHookInFixtureWav() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-fixture-\(UUID().uuidString).wav")
        try makeMono16BitWAV(seconds: 20, loudBurstAt: 6, at: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let hook = try XCTUnwrap(PreviewHookLocator.hookStartSecondsSync(for: url))
        XCTAssertGreaterThanOrEqual(hook, 0)
        XCTAssertLessThanOrEqual(hook, PreviewHookLocator.maxAnalysisSeconds)
    }

    func testSparseLocatorCompletesQuicklyOnLongSyntheticWav() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hook-long-\(UUID().uuidString).wav")
        // ~30s of silence + a loud burst near 8s — must not fully decode minutes of audio.
        try makeMono16BitWAV(seconds: 30, loudBurstAt: 8, at: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let started = Date()
        let hook = try XCTUnwrap(PreviewHookLocator.hookStartSecondsSync(for: url))
        let elapsed = Date().timeIntervalSince(started)

        XCTAssertLessThan(elapsed, 2.5, "Hook scan took \(elapsed)s — expected sparse/capped analysis")
        XCTAssertGreaterThan(hook, 4)
        XCTAssertLessThan(hook, 10)
    }

    private func makeMono16BitWAV(seconds: Int, loudBurstAt: Int, at url: URL) throws {
        let sampleRate = 8_000
        let totalSamples = seconds * sampleRate
        var samples = Array(repeating: Int16(0), count: totalSamples)
        let burstStart = loudBurstAt * sampleRate
        let burstEnd = min(totalSamples, burstStart + sampleRate)
        for index in burstStart..<burstEnd {
            samples[index] = index % 2 == 0 ? Int16.max : Int16.min
        }
        try TestAudio.wav(sampleRate: UInt32(sampleRate), samples: samples).write(to: url, options: .atomic)
    }
}
