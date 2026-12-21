import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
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

    /// The Helpers popover refreshes its helpers without waiting for one before the next.
    func testRefreshedHelpersAreProbedAtTheSameTime() async throws {
        let gate = TestGate()
        let runner = ScriptedProcessRunner { _ in
            await gate.enterAndWait()
            return ExternalProcessResult(exitCode: 0, standardOutput: "2027.01.01\n", standardError: "")
        }
        let health = HelperToolHealth(
            probe: HelperToolProbe(runner: runner, locator: HelperToolLocator(
                managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                systemDirectories: [URL(fileURLWithPath: "/fixture/bin", isDirectory: true)],
                isExecutable: { $0.hasPrefix("/fixture/bin/") }
            )),
            appSettings: AppSettingsObserver(store: FixedSettingsStore())
        )
        let tools: [HelperTool] = [.ytDlp, .ffmpeg, .demucsMlx]

        for tool in tools { health.refresh(tool) }
        try await gate.waitForEntry("all three probes, before any answer", times: 3)
        XCTAssertEqual(health.probing, Set(tools))
        XCTAssertTrue(health.statuses.isEmpty)

        gate.open()
        try await health.waitForProbes(of: tools)
        XCTAssertEqual(Set(health.statuses.keys), Set(tools))
    }

    /// The Helpers strip lists the three helpers in order and flags each one that is not ready.
    func testHealthStripFlagsEveryMissingHelperAndNoReadyOne() {
        let cases: [(name: String, status: HelperToolsHealthStripModel, needsSetup: Bool)] = [
            ("all missing", HelperToolsHealthStripModel.make(ytDlp: .missing, ffmpeg: .missing, demucsMLX: .missing), true),
            ("all ready", HelperToolsHealthStripModel.make(
                ytDlp: .available(version: "2024.01.01"),
                ffmpeg: .available(version: "7.0"),
                demucsMLX: .available(version: "demucs-mlx")
            ), false),
        ]
        for testCase in cases {
            XCTAssertEqual(testCase.status.items.map(\.label), ["yt-dlp", "FFmpeg", "demucs-mlx"], testCase.name)
            XCTAssertTrue(testCase.status.items.allSatisfy { $0.needsSetup == testCase.needsSetup }, testCase.name)
            XCTAssertEqual(testCase.status.anyNeedsSetup, testCase.needsSetup, testCase.name)
        }
    }
}

@MainActor
private struct HealthFixture {
    let store: UserDefaultsSettingsStore
    let runner = ScriptedProcessRunner(output: "2027.01.01\n")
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
