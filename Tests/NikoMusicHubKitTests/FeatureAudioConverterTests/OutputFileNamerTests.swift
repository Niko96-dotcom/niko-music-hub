import AppCore
import FeatureAudioConverter
import XCTest

final class OutputFileNamerTests: XCTestCase {
    func testCubaseDefaultPreservesMonoStereo() {
        XCTAssertEqual(AudioPreset.cubaseDefault.sampleRate, 44100)
        XCTAssertEqual(AudioPreset.cubaseDefault.bitDepth, 24)
        XCTAssertEqual(AudioPreset.cubaseDefault.channelCount, 2)
        XCTAssertEqual(AudioPreset.cubaseDefault.channelMode, .preserveMonoStereo)
    }

    /// The preset suffix, and a counter when that name (and the next) is taken.
    func testPlannedNameAppendsPresetSuffixAndCounter() {
        let cases: [(name: String, existing: Set<String>, expected: String)] = [
            ("free name", [], "Kick Loop - 44100Hz 24bit.wav"),
            (
                "taken twice",
                [
                    "/tmp/outside-cubase/Kick Loop - 44100Hz 24bit.wav",
                    "/tmp/outside-cubase/Kick Loop - 44100Hz 24bit 2.wav"
                ],
                "Kick Loop - 44100Hz 24bit 3.wav"
            )
        ]
        for testCase in cases {
            let outputURL = OutputFileNamer().plannedOutputURL(
                for: URL(fileURLWithPath: "/tmp/outside-cubase"),
                sourceURL: URL(fileURLWithPath: "/tmp/sources/Kick Loop.m4a"),
                preset: .cubaseDefault,
                existingFileExists: { testCase.existing.contains($0.path) }
            )
            XCTAssertEqual(outputURL.lastPathComponent, testCase.expected, testCase.name)
        }
    }

    func testLongMultibyteStemLeavesRoomForTemporaryName() {
        let namer = OutputFileNamer()
        let outputDirectory = URL(fileURLWithPath: "/tmp/outside-cubase")
        let longTitle = String(repeating: "音", count: 80)
        let sourceURL = URL(fileURLWithPath: "/tmp/sources/\(longTitle).m4a")

        let outputURL = namer.plannedOutputURL(
            for: outputDirectory,
            sourceURL: sourceURL,
            preset: .cubaseDefault,
            existingFileExists: { _ in false }
        )

        let name = outputURL.lastPathComponent
        XCTAssertTrue(name.hasPrefix("音"))
        XCTAssertTrue(name.hasSuffix(" - 44100Hz 24bit.wav"))
        // The converters write "<stem>.<UUID>.tmp.wav" next to the final file.
        let temporaryName = "\(outputURL.deletingPathExtension().lastPathComponent).\(UUID().uuidString).tmp.wav"
        XCTAssertLessThanOrEqual(temporaryName.utf8.count, 255)
    }
}
