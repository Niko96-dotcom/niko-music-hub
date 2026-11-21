import AppCore
import CoreTestSupport
import Foundation
import XCTest

/// One owner of helper status: probes on first ask, after a saved path
/// changes and after an install, and never at launch.
@MainActor
final class HelperToolHealthTests: XCTestCase {
    func testNothingIsProbedUntilASurfaceAsks() async throws {
        let fixture = try HealthFixture(executables: ["/fixture/bin/yt-dlp"])

        XCTAssertTrue(fixture.health.statuses.isEmpty)
        XCTAssertEqual(fixture.runner.count, 0)

        fixture.health.check(.ytDlp)
        try await waitUntil("yt-dlp's status", on: fixture.health) { fixture.health.statuses[.ytDlp] != nil }

        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: "2027.01.01"))
        XCTAssertEqual(fixture.runner.count, 1)
    }

    func testCheckProbesOnceAndKeepsTheAnswer() async throws {
        let fixture = try HealthFixture(executables: ["/fixture/bin/yt-dlp"])

        fixture.health.check(.ytDlp)
        fixture.health.check(.ytDlp)
        try await waitUntil("yt-dlp's status", on: fixture.health) { fixture.health.statuses[.ytDlp] != nil }
        fixture.health.check(.ytDlp)

        XCTAssertEqual(fixture.runner.count, 1)
    }

    func testASavedHelperPathProbesAgain() async throws {
        let fixture = try HealthFixture(executables: ["/custom/yt-dlp"], ignoresFallback: true)
        fixture.health.check(.ytDlp)
        try await waitUntil("yt-dlp's status", on: fixture.health) { fixture.health.statuses[.ytDlp] != nil }
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .missing)

        try fixture.store.updateSettings { $0.helperTools.ytDlp = URL(fileURLWithPath: "/custom/yt-dlp") }

        try await waitUntil("yt-dlp ready at its saved path", on: fixture.health) {
            fixture.health.statuses[.ytDlp] == .ready(version: "2027.01.01")
        }
    }

    func testAFinishedInstallProbesAgainWhatWasAskedFor() async throws {
        let fixture = try HealthFixture(executables: ["/fixture/bin/yt-dlp"])
        fixture.health.check(.ytDlp)
        try await fixture.runner.ran.wait("the first yt-dlp probe")
        try await waitUntil("yt-dlp's status", on: fixture.health) { fixture.health.statuses[.ytDlp] != nil }
        XCTAssertEqual(fixture.runner.count, 1)

        fixture.health.helpersChanged()

        try await fixture.runner.ran.wait("the probe after the install", times: 2)
        XCTAssertEqual(fixture.runner.requestedPaths, ["/fixture/bin/yt-dlp", "/fixture/bin/yt-dlp"],
                       "FFmpeg and demucs-mlx were never asked for, so they are not probed")
    }

    func testRecheckReturnsTheFreshAnswer() async throws {
        let fixture = try HealthFixture(executables: ["/fixture/bin/ffmpeg"])

        let status = await fixture.health.recheck(.ffmpeg)

        XCTAssertEqual(status, .ready(version: "2027.01.01"))
        XCTAssertEqual(fixture.health.statuses[.ffmpeg], status)
    }

    func testHelpersChangedRecheckingStartsOneProbePerAffectedTool() async throws {
        let fixture = try HealthFixture(executables: ["/fixture/bin/yt-dlp", "/fixture/bin/ffmpeg"])
        fixture.health.check(.ytDlp)
        try await fixture.runner.ran.wait("initial yt-dlp probe")
        try await waitUntil("yt-dlp ready", on: fixture.health) {
            fixture.health.statuses[.ytDlp] != nil && !fixture.health.probing.contains(.ytDlp)
        }
        XCTAssertEqual(fixture.runner.count, 1)

        try await fixture.health.helpersChanged(rechecking: [.ytDlp])

        XCTAssertEqual(fixture.runner.count, 2, "Must start one probe for yt-dlp, not a duplicate")
        XCTAssertFalse(fixture.health.probing.contains(.ytDlp))
    }
}

@MainActor
private struct HealthFixture {
    let store: UserDefaultsSettingsStore
    let runner = CountingRunner()
    let health: HelperToolHealth

    /// `ignoresFallback`: the locator finds a helper only at its saved path.
    init(executables: Set<String>, ignoresFallback: Bool = false) throws {
        store = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "HelperToolHealthTests.\(UUID())")),
            key: "settings"
        )
        let locator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: ignoresFallback ? [] : [URL(fileURLWithPath: "/fixture/bin", isDirectory: true)],
            isExecutable: { executables.contains($0) }
        )
        health = HelperToolHealth(
            probe: HelperToolProbe(
                runner: runner,
                referenceDate: Date(timeIntervalSince1970: 1_800_000_000),
                locator: locator
            ),
            appSettings: AppSettingsObserver(store: store)
        )
    }
}

private final class CountingRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    /// Signalled after each probe run is recorded.
    let ran = TestEvent()

    var count: Int { lock.withLock { paths.count } }
    var requestedPaths: [String] { lock.withLock { paths } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { paths.append(request.executableURL.path) }
        ran.signal()
        return ExternalProcessResult(exitCode: 0, standardOutput: "2027.01.01\n", standardError: "")
    }
}
