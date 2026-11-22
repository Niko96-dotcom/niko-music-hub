import FeatureAudioConverter
import XCTest

final class AudioConverterHandoffTests: XCTestCase {
    /// Only a verified row whose WAV is still on disk is drag-ready.
    func testOnlyAVerifiedRowWithItsFileOnDiskIsDragReady() throws {
        let cases: [(name: String, state: AudioConverterRowState, file: String, onDisk: Bool, ready: Bool)] = [
            ("verified, file on disk", .verified, "Ready.WAV", true, true),
            ("failed", .failed, "Failed.wav", true, false),
            ("skipped", .skipped, "Skipped.wav", true, false),
            ("verified, file missing", .verified, "Missing.wav", false, false)
        ]
        for testCase in cases {
            let outputURL = testCase.onDisk
                ? try makeExistingFile(named: testCase.file)
                : temporaryDirectory().appendingPathComponent(testCase.file)
            let row = makeRow(state: testCase.state, outputURL: outputURL)

            XCTAssertEqual(row.isDragReady(), testCase.ready, testCase.name)
            XCTAssertEqual(row.verifiedOutputURLForDrag(), testCase.ready ? outputURL : nil, testCase.name)
        }
    }

    private func makeRow(
        state: AudioConverterRowState,
        outputURL: URL?
    ) -> AudioConverterRow {
        AudioConverterRow(
            sourceURL: temporaryDirectory().appendingPathComponent("Source.m4a"),
            sourceType: .m4a,
            plannedOutputName: "Source - 44100Hz 24bit.wav",
            state: state,
            statusText: state == .verified ? "Verified WAV ready" : "Not ready",
            progress: 1,
            outputURL: outputURL
        )
    }

    private func makeExistingFile(named name: String) throws -> URL {
        let url = temporaryDirectory().appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("audio".utf8).write(to: url)
        return url
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubHandoffTests")
            .appendingPathComponent(UUID().uuidString)
    }
}
