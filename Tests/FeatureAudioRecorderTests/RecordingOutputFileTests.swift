import AppCore
import XCTest
@testable import FeatureAudioRecorder

final class RecordingOutputFileTests: XCTestCase {
    /// An override keeps its WAV casing, becomes `.wav` otherwise (MP3 normalized, trailing dots and outer
    /// whitespace dropped before the WAV decision), keeps multi-dot names, and loses its leading dots so a take
    /// is never hidden in Finder and never named from the CWD.
    func testGenerateOutputFilenameFromOverride() throws {
        let cases: [(override: String, expected: String)] = [
            ("Custom Name.wav", "Custom Name.wav"),
            ("My Recording.wav", "My Recording.wav"),
            ("Take.mp3", "Take.wav"),
            ("my.session.take.01.MP3", "my.session.take.01.wav"),
            ("Take", "Take.wav"),
            ("Take.WAV", "Take.WAV"),
            ("Take.wav", "Take.wav"),
            ("Take.wav.", "Take.wav"),
            ("Take.WAV...", "Take.WAV"),
            ("Take.mp3.", "Take.wav"),
            ("Take.mp3...", "Take.wav"),
            ("Take.", "Take.wav"),
            ("Take...", "Take.wav"),
            ("  Take.wav.  ", "Take.wav"),
            ("  Take.mp3.  ", "Take.wav"),
            (".take", "take.wav"),
            ("my.session.01", "my.session.01.wav"),
            ("my.session.take.mp3", "my.session.take.wav"),
            ("  spaced take  ", "spaced take.wav"),
            (".mp3", "mp3.wav"),
            (".WAV", "WAV.wav"),
            (".wav", "wav.wav"),
            (" .wav", "wav.wav"),
            ("..wav", "wav.wav"),
            (". take", "take.wav"),
            (".hiddenname", "hiddenname.wav"),
            (".hidden.mp3", "hidden.wav"),
            ("Take.wav.mp3", "Take.wav"),
            ("multidot.my.session.01", "multidot.my.session.01.wav")
        ]
        for testCase in cases {
            XCTAssertEqual(
                RecordingOutputFile.generateOutputFilename(override: testCase.override), testCase.expected, testCase.override
            )
        }
        for override in ["ok", ".take", ".wav", "..wav", ".hidden.mp3", "dir/.x"] {
            XCTAssertFalse(RecordingOutputFile.generateOutputFilename(override: override).hasPrefix("."), override)
        }
    }

    /// No override, a dot-only or slash override and a whitespace-only override all use the default
    /// "Recording <timestamp>.wav" name.
    func testGenerateOutputFilenameFallsBackToTheDefaultName() throws {
        let overrides: [String?] = [nil, ".", "..", "...", ".....", "/", "   ", "\t\n ", ""]
        for override in overrides {
            let filename = RecordingOutputFile.generateOutputFilename(override: override)
            XCTAssertTrue(filename.hasPrefix("Recording "), "\(String(describing: override)) must use the default, got: \(filename)")
            XCTAssertTrue(filename.hasSuffix(".wav"), "\(String(describing: override)): default must end in .wav, got: \(filename)")
        }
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
