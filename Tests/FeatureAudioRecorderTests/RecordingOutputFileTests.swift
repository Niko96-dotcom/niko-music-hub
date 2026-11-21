import AppCore
import XCTest
@testable import FeatureAudioRecorder

final class RecordingOutputFileTests: XCTestCase {
    func testGenerateOutputFilenameWithOverride() throws {
        let filename = RecordingOutputFile.generateOutputFilename(override: "Custom Name.wav")
        XCTAssertEqual(filename, "Custom Name.wav")
    }

    func testGenerateOutputFilenameNormalizesMP3OverrideToWAV() throws {
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.mp3"), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "my.session.take.01.MP3"), "my.session.take.01.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take"), "Take.wav")
    }

    func testGenerateOutputFilenamePreservesWAVCasing() throws {
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.WAV"), "Take.WAV")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav"), "Take.wav")
    }

    func testGenerateOutputFilenameStripsTrailingDotsBeforeWAVDecision() throws {
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav."), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.WAV..."), "Take.WAV")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.mp3."), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.mp3..."), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take."), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take..."), "Take.wav")
    }

    func testGenerateOutputFilenameTrailingDotsWhitespaceAndPlainDotsStaySafeWAV() throws {
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "  Take.wav.  "), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "  Take.mp3.  "), "Take.wav")
        for dotOnly in [".", "..", "...", ".....", "/"] {
            let filename = RecordingOutputFile.generateOutputFilename(override: dotOnly)
            XCTAssertTrue(filename.hasPrefix("Recording "), "dot-only override must use default, got: \(filename)")
            XCTAssertTrue(filename.hasSuffix(".wav"), "default must end in .wav, got: \(filename)")
        }
    }

    func testGenerateOutputFilenameWhitespaceOnlyFallsBackToDefault() throws {
        for override in ["   ", "\t\n ", ""] {
            let filename = RecordingOutputFile.generateOutputFilename(override: override)
            XCTAssertTrue(filename.hasPrefix("Recording "), "whitespace override must use default, got: \(filename)")
            XCTAssertTrue(filename.hasSuffix(".wav"), "default must end in .wav, got: \(filename)")
        }
    }

    func testGenerateOutputFilenameKeepsHiddenAndMultidotNamesMeaningful() throws {
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".take"), "take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "my.session.01"), "my.session.01.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "my.session.take.mp3"), "my.session.take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "  spaced take  "), "spaced take.wav")
    }

    func testResolvedOutputURLNormalizesTraversalMP3InsideDirectory() throws {
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-safe-\(UUID().uuidString)", isDirectory: true)

        let resolved = RecordingOutputFile.resolvedOutputURL(config: .init(
            outputURL: outputDirectory,
            preset: .cubaseDefault,
            filenameOverride: "../Outside.mp3",
            outputGuard: ToolOutputGuard(settings: .default)
        ))

        XCTAssertEqual(resolved.deletingLastPathComponent().standardizedFileURL, outputDirectory.standardizedFileURL)
        XCTAssertEqual(resolved.lastPathComponent, "Outside.wav")
    }

    func testResolvedOutputURLResolvesCollisionWithNumericSuffix() throws {
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-collision-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDirectory) }
        try Data("existing".utf8).write(to: outputDirectory.appendingPathComponent("Take.wav"))

        let resolved = RecordingOutputFile.resolvedOutputURL(config: .init(
            outputURL: outputDirectory,
            preset: .cubaseDefault,
            filenameOverride: "Take.mp3",
            outputGuard: ToolOutputGuard(settings: .default)
        ))

        XCTAssertEqual(resolved.lastPathComponent, "Take (1).wav")
        XCTAssertEqual(resolved.deletingLastPathComponent().standardizedFileURL, outputDirectory.standardizedFileURL)
    }

    func testFilenameOverrideCannotEscapeOutputDirectory() throws {
        let outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-safe-\(UUID().uuidString)", isDirectory: true)

        let resolved = RecordingOutputFile.resolvedOutputURL(config: .init(
            outputURL: outputDirectory,
            preset: .cubaseDefault,
            filenameOverride: "../Outside.wav",
            outputGuard: ToolOutputGuard(settings: .default)
        ))

        XCTAssertEqual(resolved.deletingLastPathComponent().standardizedFileURL, outputDirectory.standardizedFileURL)
        XCTAssertEqual(resolved.lastPathComponent, "Outside.wav")
    }

    func testEnsureOutputDirectoryCreatesMissingParent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recorder-ensure-dir-\(UUID().uuidString)", isDirectory: true)
        let outputDirectory = root.appendingPathComponent("Nested", isDirectory: true)
        let fileURL = outputDirectory.appendingPathComponent("Recording.wav")
        defer { try? FileManager.default.removeItem(at: root) }

        try RecordingOutputFile.ensureOutputDirectoryExists(for: fileURL, outputGuard: ToolOutputGuard(settings: .default))

        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testGenerateOutputFilenameWithoutOverride() throws {
        let filename = RecordingOutputFile.generateOutputFilename(override: nil)
        XCTAssertTrue(filename.hasPrefix("Recording "))
        XCTAssertTrue(filename.hasSuffix(".wav"))
    }

    func testGenerateOutputFilenameRejectsRelativeDotSegmentsLexically() throws {
        let frozen = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )))
        let expectedDefault = RecordingOutputFile.generateOutputFilename(override: nil, now: { frozen })
        XCTAssertEqual(expectedDefault, "Recording 2020-01-02 03-04-05.wav")
        for override in ["../..", "./.", "foo/..", "nested/...", "../", "./", "a/b/../.."] {
            XCTAssertEqual(
                RecordingOutputFile.generateOutputFilename(override: override, now: { frozen }),
                expectedDefault,
                "override \(override) must fall back without CWD resolution"
            )
        }
        // Positive basename contract still holds: path strings yield a basename.
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "../Outside.mp3"), "Outside.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "a/b/c/Take.mp3"), "Take.wav")
    }

    func testGenerateOutputFilenameHandlesRootAndTrailingSlashesLexically() throws {
        let frozen = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )))
        let expectedDefault = RecordingOutputFile.generateOutputFilename(override: nil, now: { frozen })
        for override in ["/", "///"] {
            XCTAssertEqual(
                RecordingOutputFile.generateOutputFilename(override: override, now: { frozen }),
                expectedDefault,
                "root \(override) must fall back"
            )
        }
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "foo/"), "foo.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "foo///"), "foo.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav/"), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav///"), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "nested/dir/Take.mp3/"), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "a/b/c"), "c.wav")
    }

    func testGenerateOutputFilenameDotfilesLexicalExtension() throws {
        // Leading dots are dropped so a take is never hidden in Finder, and
        // names never derive from the CWD.
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".mp3"), "mp3.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".WAV"), "WAV.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".wav"), "wav.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: " .wav"), "wav.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "..wav"), "wav.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ". take"), "take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".hiddenname"), "hiddenname.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: ".hidden.mp3"), "hidden.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav.mp3"), "Take.wav")
        for override in ["ok", ".take", ".wav", "..wav", ".hidden.mp3", "dir/.x"] {
            XCTAssertFalse(RecordingOutputFile.generateOutputFilename(override: override).hasPrefix("."), override)
        }
        // Normal cases alongside the dotfile contract.
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.wav"), "Take.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "Take.WAV..."), "Take.WAV")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "multidot.my.session.01"), "multidot.my.session.01.wav")
        XCTAssertEqual(RecordingOutputFile.generateOutputFilename(override: "my.session.take.01.MP3"), "my.session.take.01.wav")
    }

    // NMH-064: preview and write share one formatter; a frozen instant
    // renders the exact next-take name.
    func testPreviewNameMatchesGenerateOutputFilenameWithFrozenNow() throws {
        let frozen = try XCTUnwrap(Calendar.current.date(from: DateComponents(
            year: 2020, month: 1, day: 2, hour: 3, minute: 4, second: 5
        )))
        XCTAssertEqual(
            RecordingOutputFile.generateOutputFilename(override: nil, now: { frozen }),
            "Recording 2020-01-02 03-04-05.wav"
        )
    }
}
