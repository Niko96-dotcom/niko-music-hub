import NikoMusicHubKit
import HubTestSupport
import XCTest

/// One probe for every helper. The cases come from the three checkers it
/// replaced (FFmpeg, yt-dlp, demucs-mlx); what they assert is unchanged.
final class HelperToolProbeTests: XCTestCase {
    private func locator(executables: Set<String>) -> HelperToolLocator {
        HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [URL(fileURLWithPath: "/fixture/bin", isDirectory: true)],
            isExecutable: { executables.contains($0) }
        )
    }

    private func probe(
        executables: Set<String>,
        runner: any ExternalProcessRunning = ScriptedProcessRunner(.failure(ProbeError.notCalled)),
        referenceDate: Date? = nil
    ) -> HelperToolProbe {
        HelperToolProbe(runner: runner, referenceDate: referenceDate, locator: locator(executables: executables))
    }

    private static func output(_ text: String, exitCode: Int32 = 0, error: String = "") -> ScriptedProcessRunner {
        ScriptedProcessRunner(output: text, exitCode: exitCode, error: error)
    }

    // MARK: - Missing

    func testMissingWhenNothingResolves() async {
        for tool in [HelperTool.ytDlp, .ffmpeg, .demucsMlx] {
            let status = await probe(executables: []).status(of: tool, settings: HelperToolSettings())
            XCTAssertEqual(status, .missing, "\(tool)")
        }
    }

    func testMissingWhenTheSavedPathIsNotOnDisk() async {
        let settings = HelperToolSettings(
            ffmpeg: URL(fileURLWithPath: "/missing/ffmpeg"),
            ytDlp: URL(fileURLWithPath: "/nonexistent/yt-dlp"),
            demucsMlx: URL(fileURLWithPath: "/deleted/demucs-mlx")
        )
        for tool in [HelperTool.ytDlp, .ffmpeg, .demucsMlx] {
            let status = await probe(executables: []).status(of: tool, settings: settings)
            XCTAssertEqual(status, .missing, "\(tool)")
        }
    }

    func testADeletedSavedPathFallsBackToTheSystemFolder() async {
        let fixture = "/fixture/bin/yt-dlp"
        let settings = HelperToolSettings(ytDlp: URL(fileURLWithPath: "/deleted/yt-dlp"))
        let runner = ScriptedProcessRunner(output: "2027.01.01\n")
        let probe = probe(executables: [fixture], runner: runner, referenceDate: Date(timeIntervalSince1970: 1_800_000_000))

        let status = await probe.status(of: .ytDlp, settings: settings)

        XCTAssertEqual(status, .ready(version: "2027.01.01"))
        XCTAssertEqual(runner.requests.first?.executableURL.path, fixture)
    }

    // MARK: - yt-dlp

    func testYtDlpReadyWithItsVersionAndAThirtySecondTimeout() async {
        let runner = ScriptedProcessRunner(output: "2027.01.01\n")
        let executable = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let probe = probe(executables: [executable.path], runner: runner, referenceDate: Date(timeIntervalSince1970: 1_800_000_000))

        let status = await probe.status(of: .ytDlp, settings: HelperToolSettings(ytDlp: executable))

        XCTAssertEqual(status, .ready(version: "2027.01.01"))
        XCTAssertEqual(runner.requests, [
            ExternalProcessRequest(executableURL: executable, arguments: ["--version"], timeoutSeconds: 30)
        ])
    }

    func testYtDlpOutdatedWhenOlderThan90Days() async {
        let executable = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let probe = probe(
            executables: [executable.path],
            runner: Self.output("2024.01.01\n"),
            referenceDate: Date(timeIntervalSince1970: 1_800_000_000)
        )

        let status = await probe.status(of: .ytDlp, settings: HelperToolSettings(ytDlp: executable))

        guard case let .outdated(current, minimumExpected) = status else {
            return XCTFail("Expected .outdated, got \(status)")
        }
        XCTAssertEqual(current, "2024.01.01")
        XCTAssertFalse(minimumExpected.isEmpty)
    }

    func testYtDlpOutdatedWhenOlderThanTheYouTubeCompatibilityRelease() async throws {
        let reference = try XCTUnwrap(Calendar(identifier: .gregorian).date(
            from: DateComponents(timeZone: TimeZone(secondsFromGMT: 0), year: 2026, month: 8, day: 24)
        ))
        let executable = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let probe = probe(executables: [executable.path], runner: Self.output("2026.07.04\n"), referenceDate: reference)

        let status = await probe.status(of: .ytDlp, settings: HelperToolSettings(ytDlp: executable))

        XCTAssertEqual(status, .outdated(current: "2026.07.04", minimumExpected: "2026.08.19"))
    }

    // MARK: - FFmpeg

    func testFFmpegReadyWithItsFirstLineAndAFifteenSecondTimeout() async {
        let runner = ScriptedProcessRunner(output: "ffmpeg version 8.1 Copyright\nconfiguration: test")
        let executable = URL(fileURLWithPath: "/fixture/bin/ffmpeg")
        let probe = probe(executables: [executable.path], runner: runner)

        let status = await probe.status(of: .ffmpeg, settings: HelperToolSettings(ffmpeg: executable))

        XCTAssertEqual(status, .ready(version: "ffmpeg version 8.1 Copyright"))
        XCTAssertEqual(runner.requests, [
            ExternalProcessRequest(executableURL: executable, arguments: ["-version"], timeoutSeconds: 15)
        ])
    }

    // MARK: - demucs-mlx

    func testDemucsReadyNamesItsFirstModelWithAThirtySecondTimeout() async {
        let runner = ScriptedProcessRunner(output: "htdemucs\tStandard 4-source HTDemucs\n")
        let configured = URL(fileURLWithPath: "/custom/demucs-mlx")
        let probe = probe(executables: [configured.path], runner: runner)

        let status = await probe.status(of: .demucsMlx, settings: HelperToolSettings(demucsMlx: configured))

        XCTAssertEqual(status, .ready(version: "demucs-mlx (htdemucs available)"))
        XCTAssertEqual(runner.requests, [
            ExternalProcessRequest(executableURL: configured, arguments: ["--list-models"], timeoutSeconds: 30)
        ])
    }

    // MARK: - Broken

    /// A helper that is found but fails its check is broken, with the failure in its own words.
    func testABrokenHelperReportsItsFailure() async {
        let ytDlp = URL(fileURLWithPath: "/usr/local/bin/yt-dlp")
        let ffmpeg = URL(fileURLWithPath: "/fixture/bin/ffmpeg")
        let demucs = URL(fileURLWithPath: "/fixture/bin/demucs-mlx")
        let cases: [(name: String, tool: HelperTool, executable: URL, settings: HelperToolSettings, runner: ScriptedProcessRunner, message: String)] = [
            ("yt-dlp process throws", .ytDlp, ytDlp, HelperToolSettings(ytDlp: ytDlp),
             ScriptedProcessRunner(.failure(ProbeError.expected)), "Expected process failure"),
            ("FFmpeg error output", .ffmpeg, ffmpeg, HelperToolSettings(ffmpeg: ffmpeg),
             Self.output("", exitCode: 1, error: "bad helper"), "bad helper"),
            ("FFmpeg runner throws", .ffmpeg, ffmpeg, HelperToolSettings(ffmpeg: ffmpeg),
             ScriptedProcessRunner(.failure(ProbeError.expected)), "Expected process failure"),
            // A failed run with no output names the helper and its exit code.
            ("FFmpeg silent exit", .ffmpeg, ffmpeg, HelperToolSettings(ffmpeg: ffmpeg),
             Self.output("", exitCode: 3), "FFmpeg exited with code 3."),
            ("demucs-mlx error output from the system folder", .demucsMlx, demucs, HelperToolSettings(),
             Self.output("", exitCode: 1, error: "Python module not found"), "Python module not found"),
        ]
        for testCase in cases {
            let status = await probe(executables: [testCase.executable.path], runner: testCase.runner)
                .status(of: testCase.tool, settings: testCase.settings)
            XCTAssertEqual(status, .broken(message: testCase.message), testCase.name)
        }
    }
}

private enum ProbeError: LocalizedError {
    case expected
    case notCalled

    var errorDescription: String? {
        switch self {
        case .expected: "Expected process failure"
        case .notCalled: "runner should not be called"
        }
    }
}
