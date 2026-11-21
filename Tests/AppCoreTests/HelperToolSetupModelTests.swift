@testable import AppCore
import CoreTestSupport
import CryptoKit
import Foundation
import XCTest

@MainActor
final class HelperToolSetupModelTests: XCTestCase {
    func testInitialStatesAreChecking() {
        let locator = HelperToolLocator(managedRoot: URL(fileURLWithPath: "/nonexistent-managed"), systemDirectories: [])
        let model = HelperToolSetupModel(
            locator: locator,
            installer: HelperToolInstaller(locator: locator, processRunner: ExtractingSetupRunner()),
            settingsProvider: { HelperToolSettings() }
        )

        XCTAssertEqual(model.states[.downloadAndConvert], .checking)
        XCTAssertEqual(model.states[.stemSeparation], .checking)
        XCTAssertEqual(model.installGeneration, 0)
        XCTAssertFalse(model.isInstalling)
        XCTAssertFalse(model.allInstalled)
    }

    func testRefreshMapsResolvableToolsToInstalled() throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let executables = ExecutablePathSet()
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: [],
            isExecutable: { executables.contains($0) }
        )
        let model = HelperToolSetupModel(
            locator: locator,
            installer: HelperToolInstaller(locator: locator, processRunner: ExtractingSetupRunner()),
            settingsProvider: { HelperToolSettings() }
        )

        model.refresh()
        XCTAssertEqual(model.states[.downloadAndConvert], .notInstalled)
        XCTAssertEqual(model.states[.stemSeparation], .notInstalled)

        for tool in HelperToolBundle.downloadAndConvert.tools {
            executables.insert(locator.managedExecutableURL(for: tool).path)
        }
        model.refresh()
        XCTAssertEqual(model.states[.downloadAndConvert], .installed)
        XCTAssertEqual(model.states[.stemSeparation], .notInstalled)
        XCTAssertFalse(model.allInstalled)

        executables.insert(locator.managedExecutableURL(for: .demucsMlx).path)
        model.refresh()
        XCTAssertEqual(model.states[.stemSeparation], .installed)
        XCTAssertTrue(model.allInstalled)
    }

    func testFailedInstallMapsToFailedWithoutBumpingGeneration() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: []
        )
        let installer = HelperToolInstaller(
            locator: locator,
            downloader: FailingSetupDownloader(),
            processRunner: SucceedingSetupRunner()
        )
        let model = HelperToolSetupModel(
            locator: locator,
            installer: installer,
            settingsProvider: { HelperToolSettings() }
        )
        model.refresh()
        XCTAssertEqual(model.states[.downloadAndConvert], .notInstalled)

        model.install(.downloadAndConvert)
        XCTAssertTrue(model.isInstalling)

        try await waitUntil("the install finishing", on: model) { !model.isInstalling }

        XCTAssertFalse(model.isInstalling)
        guard case .failed(let message) = model.states[.downloadAndConvert] else {
            return XCTFail("Expected .failed, got \(String(describing: model.states[.downloadAndConvert]))")
        }
        XCTAssertTrue(message.contains("Could not download"), "Unexpected message: \(message)")
        XCTAssertEqual(model.installGeneration, 0)
        XCTAssertEqual(model.states[.stemSeparation], .notInstalled)
    }

    func testCancelInstallsRefreshesWithoutBumpingGeneration() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: []
        )
        let installer = HelperToolInstaller(
            locator: locator,
            downloader: HangingSetupDownloader(),
            processRunner: SucceedingSetupRunner()
        )
        let model = HelperToolSetupModel(
            locator: locator,
            installer: installer,
            settingsProvider: { HelperToolSettings() }
        )
        model.refresh()

        model.install(.downloadAndConvert)
        XCTAssertTrue(model.isInstalling)
        model.cancelInstalls()

        try await waitUntil("the install finishing", on: model) { !model.isInstalling }

        XCTAssertFalse(model.isInstalling)
        XCTAssertEqual(model.states[.downloadAndConvert], .notInstalled)
        XCTAssertEqual(model.installGeneration, 0)
    }

    func testInstallStartedAfterCancelIsNotClearedByTheCancelledRun() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: []
        )
        let installer = HelperToolInstaller(
            locator: locator,
            downloader: HangingSetupDownloader(),
            processRunner: SucceedingSetupRunner()
        )
        let model = HelperToolSetupModel(
            locator: locator,
            installer: installer,
            settingsProvider: { HelperToolSettings() }
        )
        model.refresh()

        model.install(.downloadAndConvert)
        let cancelledRun = try XCTUnwrap(model.installTask)
        model.cancelInstalls()
        // Second run starts before the cancelled run has observed its cancellation.
        model.install(.downloadAndConvert)
        XCTAssertTrue(model.isInstalling)

        // The cancelled run's task returns after its last step; it must not reset the row
        // the new run owns.
        try await waitFor("the cancelled install run", cancelledRun)
        guard case .installing = model.states[.downloadAndConvert] else {
            return XCTFail("Cancelled run reset the newer install: \(String(describing: model.states[.downloadAndConvert]))")
        }
        XCTAssertTrue(model.isInstalling)

        model.cancelInstalls()
        try await waitUntil("the install finishing", on: model) { !model.isInstalling }
        XCTAssertEqual(model.states[.downloadAndConvert], .notInstalled)
        XCTAssertEqual(model.installGeneration, 0)

        // The model accepts a fresh install once the last run is really done.
        model.install(.downloadAndConvert)
        XCTAssertTrue(model.isInstalling)
        model.cancelInstalls()
        try await waitUntil("the install finishing", on: model) { !model.isInstalling }
    }

    func testSuccessfulInstallEndsReadyAndBumpsGeneration() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: []
        )
        let installer = HelperToolInstaller(
            locator: locator,
            pins: ChecksummedSetupDownloader.pins,
            downloader: ChecksummedSetupDownloader(),
            processRunner: ExtractingSetupRunner()
        )
        let model = HelperToolSetupModel(
            locator: locator,
            installer: installer,
            settingsProvider: { HelperToolSettings() }
        )
        model.refresh()
        XCTAssertEqual(model.states[.downloadAndConvert], .notInstalled)

        model.install(.downloadAndConvert)
        try await waitUntil("the install finishing", on: model) { !model.isInstalling }
        // Let any late progress hop run; it must not flip the row back. The hops are
        // main-actor tasks the install queued before its last step, so before this barrier.
        await drainMainQueue()

        XCTAssertEqual(model.states[.downloadAndConvert], .installed)
        XCTAssertEqual(model.installGeneration, 1)
    }

    /// Every surface reads helper status from `HelperToolHealth`; an install
    /// tells it, so a Downloader that showed "missing" sees the new yt-dlp.
    func testSuccessfulInstallTellsHelperHealth() async throws {
        let root = try makeTempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: []
        )
        let store = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "HelperToolSetupModelTests.\(UUID())")),
            key: "settings"
        )
        let health = HelperToolHealth(
            probe: HelperToolProbe(runner: VersionAnsweringRunner(), referenceDate: Date(timeIntervalSince1970: 1_800_000_000), locator: locator),
            appSettings: AppSettingsObserver(store: store)
        )
        health.check(.ytDlp)
        try await waitUntil("yt-dlp missing", on: health) { health.statuses[.ytDlp] == .missing }
        let model = HelperToolSetupModel(
            locator: locator,
            installer: HelperToolInstaller(locator: locator, pins: ChecksummedSetupDownloader.pins, downloader: ChecksummedSetupDownloader(), processRunner: ExtractingSetupRunner()),
            settingsProvider: { HelperToolSettings() },
            helperHealth: health
        )

        model.install(.downloadAndConvert)

        try await waitUntil("the installed yt-dlp ready", on: health) {
            health.statuses[.ytDlp] == .ready(version: "2027.01.01")
        }
    }

    func testStemCancellationAfterPublicationAndDuringWarmupIsRetryable() async throws {
        for phase in StemSetupGateRunner.Phase.allCases {
            let root = try makeTempRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let locator = HelperToolLocator(managedRoot: root, systemDirectories: [])
            let runner = StemSetupGateRunner(phase: phase)
            let installer = HelperToolInstaller(locator: locator, pins: ChecksummedSetupDownloader.pins, downloader: ChecksummedSetupDownloader(), processRunner: runner)
            let model = HelperToolSetupModel(locator: locator, installer: installer, settingsProvider: { HelperToolSettings() })
            model.refresh()
            model.install(.stemSeparation)
            await runner.waitUntilReached()
            model.cancelInstalls()
            await runner.release()
            try await waitUntil("the install finishing", on: model) { !model.isInstalling }
            XCTAssertFalse(installer.isInstalled(.stemSeparation))
            XCTAssertNil(locator.resolve(.demucsMlx, settings: HelperToolSettings()))
            XCTAssertEqual(model.states[.stemSeparation], .notInstalled)
            model.refresh()
            XCTAssertEqual(model.states[.stemSeparation], .notInstalled)
            XCTAssertEqual(model.installGeneration, 0)
            let staging = root.appendingPathComponent(".staging")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: staging.path), [])
            model.install(.stemSeparation)
            try await waitUntil("the install finishing", on: model) { !model.isInstalling }
            XCTAssertEqual(model.states[.stemSeparation], .installed)
            XCTAssertEqual(model.installGeneration, 1)
        }
    }

    // MARK: - Outdated and broken helpers

    /// Homebrew's yt-dlp resolves on disk but is too old: opening Set Up forces a fresh probe
    /// (showing `.checking` until it answers) and then offers Update instead of Ready.
    /// Opening the sheet asks for yt-dlp only; demucs-mlx is never probed there.
    func testOutdatedYtDlpMapsDownloadAndConvertToNeedsUpdate() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))

        fixture.model.refreshAndCheckYtDlp()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .checking, "Fresh yt-dlp probe is in flight")

        try await waitUntil("Download & Convert needs an update", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == fixture.outdatedYtDlp
        }
        XCTAssertEqual(fixture.model.states[.stemSeparation], .installed)
        XCTAssertFalse(fixture.model.allInstalled)
        XCTAssertTrue(fixture.model.hasActionableBundles)
        XCTAssertNil(fixture.model.bulkAction, "One actionable bundle uses its row button")
        XCTAssertEqual(fixture.runner.requestedPaths, [fixture.systemURL(.ytDlp).path])
    }

    /// Reopening Set Up always runs a fresh yt-dlp probe even when HelperToolHealth already
    /// holds a cached Ready or Outdated answer (e.g. crossing the 90-day cutoff or upgrading
    /// Homebrew in Terminal), and still exits `.checking` when the answer stays Ready.
    func testReopeningSetupForcesFreshYtDlpProbeEvenWithCachedAnswer() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.newVersion, at: fixture.systemURL(.ytDlp))

        // Prime cache with .ready
        await fixture.health.recheck(.ytDlp)
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)

        // Cached .ready still exits .checking cleanly when fresh probe stays .ready
        fixture.model.refreshAndCheckYtDlp()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .checking)
        try await waitUntil("still installed after fresh ready probe", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == .installed
        }

        // Now yt-dlp answers outdated (e.g. crossed the 90-day cutoff)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refreshAndCheckYtDlp()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .checking)
        try await waitUntil("fresh probe reports outdated", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == fixture.outdatedYtDlp
        }

        // Reverse: user upgrades Homebrew externally; reopening Set Up sees Ready again
        fixture.runner.answer(UpdateFixture.newVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refreshAndCheckYtDlp()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .checking)
        try await waitUntil("fresh probe reports ready after external upgrade", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == .installed
        }
    }

    func testBrokenHelperMapsItsBundleToNeedsUpdate() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.fail(at: fixture.systemURL(.ffmpeg), message: "dyld: Library not loaded")
        fixture.runner.fail(at: fixture.systemURL(.demucsMlx), message: "No module named demucs")
        fixture.model.refresh()

        fixture.health.check(.ffmpeg)
        fixture.health.check(.demucsMlx)

        try await waitUntil("both bundles need an update", on: fixture.model) {
            fixture.model.states[.downloadAndConvert]
                == .needsUpdate(tool: .ffmpeg, status: .broken(message: "dyld: Library not loaded"))
                && fixture.model.states[.stemSeparation]
                == .needsUpdate(tool: .demucsMlx, status: .broken(message: "No module named demucs"))
        }
        XCTAssertFalse(fixture.model.allInstalled)
        XCTAssertEqual(fixture.model.bulkAction, .updateAll)
    }

    /// The row follows `HelperToolHealth`: a newer answer turns Update back into Ready.
    func testStatusChangesMoveTheRowToNeedsUpdateAndBack() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperToolBundle.downloadAndConvert.tools)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)

        fixture.health.check(.ytDlp)
        try await waitUntil("the outdated yt-dlp", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == fixture.outdatedYtDlp
        }

        fixture.runner.answer(UpdateFixture.newVersion, at: fixture.systemURL(.ytDlp))
        fixture.health.helpersChanged()
        try await waitUntil("yt-dlp ready again", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == .installed
        }
        XCTAssertNil(fixture.model.bulkAction)
    }

    /// Install All replaces an outdated bundle and leaves a ready one alone.
    func testInstallMissingUpdatesNeedsUpdateBundles() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refreshAndCheckYtDlp()
        try await waitUntil("the outdated yt-dlp", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == fixture.outdatedYtDlp
        }

        fixture.model.installMissing()
        try await waitUntil("the update finishing", on: fixture.model) {
            fixture.model.installGeneration == 1 && !fixture.model.isInstalling
        }

        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)
        XCTAssertEqual(fixture.model.states[.stemSeparation], .installed)
        XCTAssertTrue(fixture.model.allInstalled)
        XCTAssertEqual(fixture.model.installGeneration, 1, "Only Download & Convert was installed")
        XCTAssertTrue(fixture.installer.isInstalled(.downloadAndConvert))
        XCTAssertFalse(fixture.installer.isInstalled(.stemSeparation))
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: UpdateFixture.newVersion))
    }

    /// The row stays installing until the new yt-dlp answered, so it never shows the old
    /// copy's Update between the install and the probe, and starts only one probe per tool.
    func testSuccessfulUpdateAwaitsTheFreshProbeWithoutShowingTheOldStatus() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperToolBundle.downloadAndConvert.tools)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refreshAndCheckYtDlp()
        try await waitUntil("the outdated yt-dlp", on: fixture.model) {
            fixture.model.states[.downloadAndConvert] == fixture.outdatedYtDlp
        }
        let probesBeforeClick = fixture.runner.requestedPaths.count
        var rowsAfterTheClick: [HelperToolSetupModel.BundleState] = []
        let recording = fixture.model.$states.sink { rowsAfterTheClick.append($0[.downloadAndConvert] ?? .checking) }
        defer { recording.cancel() }

        fixture.model.install(.downloadAndConvert)
        try await waitUntil("the update finishing", on: fixture.model) {
            fixture.model.installGeneration == 1 && !fixture.model.isInstalling
        }
        await drainMainQueue()

        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: UpdateFixture.newVersion))
        let managedYtDlp = fixture.locator.managedExecutableURL(for: .ytDlp).path
        let postClickProbes = Array(fixture.runner.requestedPaths.dropFirst(probesBeforeClick))
        XCTAssertEqual(postClickProbes, [managedYtDlp], "Should start one fresh yt-dlp probe, not duplicates")
        let afterClick = rowsAfterTheClick.drop(while: { row in
            if case .installing = row { return false }
            return true
        })
        XCTAssertFalse(afterClick.isEmpty, "The install never showed its progress")
        XCTAssertFalse(afterClick.contains(fixture.outdatedYtDlp), "The row flashed the old copy's Update: \(rowsAfterTheClick)")
        XCTAssertEqual(afterClick.last, .installed)
    }

    /// A saved path outside the installer's exact managed executable path blocks installing:
    /// neither install(_:) nor installMissing() redownloads the bundle, settings stay as saved,
    /// and a blocked FFmpeg override is surfaced even when yt-dlp is also outdated.
    func testSavedPathBlockerExcludesBundleFromInstallAndInspectsAllHelpers() async throws {
        let fixture = try UpdateFixture(savedYtDlp: true)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))

        fixture.model.refreshAndCheckYtDlp()
        try await waitUntil("saved-path blocker detected", on: fixture.model) {
            if case .blockedBySavedPath = fixture.model.states[.downloadAndConvert] { return true }
            return false
        }

        guard case .blockedBySavedPath(let tool, let path, let status) = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected .blockedBySavedPath, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }
        XCTAssertEqual(tool, .ytDlp)
        XCTAssertEqual(path, fixture.systemURL(.ytDlp))
        XCTAssertTrue(status.isOutdated)
        XCTAssertFalse(fixture.model.allInstalled)
        XCTAssertFalse(fixture.model.hasActionableBundles)
        XCTAssertNil(fixture.model.bulkAction)

        // Both install entry points must refuse to redownload a blocked bundle.
        fixture.model.install(.downloadAndConvert)
        XCTAssertFalse(fixture.model.isInstalling)
        XCTAssertNil(fixture.model.installTask)
        fixture.model.installMissing()
        XCTAssertFalse(fixture.model.isInstalling)
        XCTAssertNil(fixture.model.installTask)
        XCTAssertFalse(fixture.installer.isInstalled(.downloadAndConvert))
        XCTAssertEqual(fixture.model.installGeneration, 0)
        XCTAssertEqual(try fixture.store.loadSettings().helperTools.ytDlp, fixture.systemURL(.ytDlp))

        // A saved path inside the Tools root (not Tools/bin/ffmpeg) is ALSO a blocker,
        // and must not be hidden behind an outdated system yt-dlp.
        let customManagedSubdir = fixture.locator.managedRoot.appendingPathComponent("custom/ffmpeg")
        fixture.systemExecutables.insert(customManagedSubdir.path)
        try fixture.store.updateSettings {
            $0.helperTools.ytDlp = nil
            $0.helperTools.ffmpeg = customManagedSubdir
        }
        fixture.runner.fail(at: customManagedSubdir, message: "bad binary")
        await fixture.health.recheck(.ytDlp)
        await fixture.health.recheck(.ffmpeg)
        fixture.model.refresh()

        guard case .blockedBySavedPath(let blockedTool, let blockedPath, _) = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected FFmpeg saved-path blocker, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }
        XCTAssertEqual(blockedTool, .ffmpeg)
        XCTAssertEqual(blockedPath, customManagedSubdir)
    }

    /// Even when a sibling file (ffprobe) is missing or a broken FFmpeg override was not yet
    /// probed, Set Up detects the saved-path blocker before downloading anything.
    func testSavedPathBlockerPreventsDownloadEvenWhenUnprobedOrSiblingMissing() async throws {
        // Case 1: missing ffprobe + known outdated saved yt-dlp override -> blocked, not .notInstalled.
        let missingSibling = try UpdateFixture(savedYtDlp: true)
        defer { missingSibling.remove() }
        missingSibling.placeSystemCopies(of: [.ytDlp, .ffmpeg])
        missingSibling.runner.answer(UpdateFixture.oldVersion, at: missingSibling.systemURL(.ytDlp))
        missingSibling.model.refreshAndCheckYtDlp()
        try await waitUntil("outdated yt-dlp override blocks even with missing ffprobe", on: missingSibling.model) {
            if case .blockedBySavedPath(let tool, _, _) = missingSibling.model.states[.downloadAndConvert] {
                return tool == .ytDlp
            }
            return false
        }
        missingSibling.model.install(.downloadAndConvert)
        XCTAssertFalse(missingSibling.model.isInstalling)
        XCTAssertFalse(missingSibling.installer.isInstalled(.downloadAndConvert))

        // Case 2: unprobed broken FFmpeg override + outdated system yt-dlp -> install() probes
        // the override before downloading and transitions to .blockedBySavedPath with no download.
        let unprobedOverride = try UpdateFixture()
        defer { unprobedOverride.remove() }
        unprobedOverride.placeSystemCopies(of: HelperTool.allCases)
        let customFfmpeg = unprobedOverride.locator.managedRoot.appendingPathComponent("custom/ffmpeg")
        unprobedOverride.systemExecutables.insert(customFfmpeg.path)
        try unprobedOverride.store.updateSettings { $0.helperTools.ffmpeg = customFfmpeg }
        unprobedOverride.runner.answer(UpdateFixture.oldVersion, at: unprobedOverride.systemURL(.ytDlp))
        unprobedOverride.runner.fail(at: customFfmpeg, message: "bad binary")

        // Only yt-dlp was probed (not ffmpeg yet).
        await unprobedOverride.health.recheck(.ytDlp)
        unprobedOverride.model.refresh()
        XCTAssertEqual(unprobedOverride.model.states[.downloadAndConvert], unprobedOverride.outdatedYtDlp)

        unprobedOverride.model.install(.downloadAndConvert)
        try await waitUntil("install detects broken FFmpeg override before downloading", on: unprobedOverride.model) {
            !unprobedOverride.model.isInstalling && unprobedOverride.model.installTask == nil
        }
        guard case .blockedBySavedPath(let tool, let path, _) = unprobedOverride.model.states[.downloadAndConvert] else {
            return XCTFail("Expected .blockedBySavedPath, got \(String(describing: unprobedOverride.model.states[.downloadAndConvert]))")
        }
        XCTAssertEqual(tool, .ffmpeg)
        XCTAssertEqual(path, customFfmpeg)
        XCTAssertFalse(unprobedOverride.installer.isInstalled(.downloadAndConvert), "Must abort before downloading")
        XCTAssertEqual(unprobedOverride.model.installGeneration, 0)
    }

    /// Update All must update both Download & Convert and Stem Separation even when demucs-mlx
    /// was previously probed (Download & Convert's post-install check must not leave Stem Separation
    /// skipped on `.checking`).
    func testUpdateAllDoesNotSkipStemSeparationWhenBothNeedUpdate() async throws {
        let fixture = try UpdateFixture()
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.runner.fail(at: fixture.systemURL(.demucsMlx), message: "broken stems")
        await fixture.health.recheck(.ytDlp)
        await fixture.health.recheck(.demucsMlx)
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.bulkAction, .updateAll)

        let probesBefore = fixture.runner.requestedPaths.count
        fixture.model.installMissing()
        try await waitUntil("Update All finishes both bundles", on: fixture.model) {
            fixture.model.installTask == nil && !fixture.model.isInstalling
        }

        // Download & Convert succeeded AND Stem Separation was attempted (not skipped on .checking).
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)
        XCTAssertNotEqual(
            fixture.model.states[.stemSeparation],
            .needsUpdate(tool: .demucsMlx, status: .broken(message: "broken stems")),
            "Update All must not skip Stem Separation"
        )
        // Download & Convert's post-install check should only probe Download & Convert's tools,
        // not re-probe demucs-mlx on Download & Convert's behalf.
        let systemDemucs = fixture.systemURL(.demucsMlx).path
        let postProbes = Array(fixture.runner.requestedPaths.dropFirst(probesBefore))
        XCTAssertFalse(postProbes.contains(systemDemucs), "Download & Convert install should not re-probe system demucs-mlx")
    }

    /// An unrelated probe (demucs-mlx) must not clear a genuine install failure on Download & Convert.
    func testUnrelatedProbeDoesNotClearInstallFailure() async throws {
        let fixture = try UpdateFixture(failingDownload: true)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: [.demucsMlx])
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .notInstalled)

        fixture.model.install(.downloadAndConvert)
        try await waitUntil("install fails", on: fixture.model) { !fixture.model.isInstalling }
        guard case .failed(let message) = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected .failed, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }

        // Now probe the unrelated bundle (demucs-mlx).
        await fixture.health.recheck(.demucsMlx)
        await drainMainQueue()

        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .failed(message))
    }

    /// If another change supersedes the post-install probe while Set Up is waiting, the row stays
    /// installing until the superseding probe answers rather than finishing on the discarded probe.
    func testPostInstallWaitsForSupersedingProbeBeforeFinishing() async throws {
        let gatedRunner = GatedProbeRunner()
        let fixture = try UpdateFixture(customRunner: gatedRunner)
        defer { fixture.remove() }
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .notInstalled)

        fixture.model.install(.downloadAndConvert)
        // Wait for post-install probe #1 to start.
        try await gatedRunner.waitForStart(call: 1)

        // Supersede probe #1 with a fresh helpersChanged() (probe #2).
        fixture.health.helpersChanged()
        try await gatedRunner.waitForStart(call: 2)

        // Release probe #1 (already superseded). Model must NOT finish yet.
        gatedRunner.complete(call: 1, version: UpdateFixture.oldVersion)
        await drainMainQueue()
        XCTAssertTrue(fixture.model.isInstalling, "Superseded probe #1 must not finish the install wait")
        XCTAssertEqual(fixture.model.installGeneration, 0)

        // Release probe #2 with the fresh version. Now the install finishes cleanly.
        gatedRunner.complete(call: 2, version: UpdateFixture.newVersion)
        try await waitUntil("install finishes after superseding probe", on: fixture.model) {
            fixture.model.installGeneration == 1 && !fixture.model.isInstalling
        }
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)
        XCTAssertEqual(fixture.health.statuses[.ytDlp], .ready(version: UpdateFixture.newVersion))
    }

    /// Cancelling an install during its post-install probe cancels the probe, exits immediately,
    /// does not bump installGeneration, and does not poison HelperToolHealth with `.broken`.
    func testCancellingDuringPostInstallProbeCancelsProbeWithoutBumpingGeneration() async throws {
        let gatedRunner = GatedProbeRunner()
        let fixture = try UpdateFixture(customRunner: gatedRunner)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperToolBundle.downloadAndConvert.tools)
        fixture.model.refresh()

        fixture.model.install(.downloadAndConvert)
        try await gatedRunner.waitForStart(call: 1)

        fixture.model.cancelInstalls()
        try await waitUntil("cancelled install unwinds", on: fixture.model) {
            !fixture.model.isInstalling && fixture.model.installTask == nil
        }

        XCTAssertTrue(gatedRunner.wasCancelled(call: 1), "Cancelled install should cancel its in-flight probe")
        XCTAssertEqual(fixture.model.installGeneration, 0)
        XCTAssertNil(fixture.health.statuses[.ytDlp], "Cancelled probe must not record .broken")
        XCTAssertFalse(fixture.health.probing.contains(.ytDlp))
    }

    /// Replacing an in-flight post-install probe and then cancelling the install must also
    /// cancel the replacement probe instead of leaving it running.
    func testCancellingAfterProbeReplacementCancelsReplacementProbe() async throws {
        let gatedRunner = GatedProbeRunner()
        let fixture = try UpdateFixture(customRunner: gatedRunner)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperToolBundle.downloadAndConvert.tools)
        fixture.model.refresh()

        fixture.model.install(.downloadAndConvert)
        try await gatedRunner.waitForStart(call: 1)

        // Replace probe #1 with probe #2 while install is awaiting post-install verification.
        fixture.health.helpersChanged()
        try await gatedRunner.waitForStart(call: 2)

        fixture.model.cancelInstalls()
        try await waitUntil("cancelled install unwinds after replacement", on: fixture.model) {
            !fixture.model.isInstalling && fixture.model.installTask == nil
        }

        XCTAssertTrue(gatedRunner.wasCancelled(call: 1), "Original probe should be cancelled")
        XCTAssertTrue(gatedRunner.wasCancelled(call: 2), "Replacement probe should also be cancelled")
        XCTAssertEqual(fixture.model.installGeneration, 0)
        XCTAssertFalse(fixture.health.probing.contains(.ytDlp))
    }

    /// Preflight with a cached-Ready yt-dlp override and an unprobed FFmpeg override must
    /// await and re-evaluate BOTH overrides before downloading, catching a yt-dlp override
    /// that became outdated.
    func testPreflightCatchesCachedReadyYtDlpOverrideThatBecameOutdated() async throws {
        let fixture = try UpdateFixture(savedYtDlp: true)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        let customFfmpeg = fixture.locator.managedRoot.appendingPathComponent("custom/ffmpeg")
        fixture.systemExecutables.insert(customFfmpeg.path)
        try fixture.store.updateSettings { $0.helperTools.ffmpeg = customFfmpeg }

        // Prime yt-dlp override as Ready; leave FFmpeg override unprobed.
        fixture.runner.answer(UpdateFixture.newVersion, at: fixture.systemURL(.ytDlp))
        await fixture.health.recheck(.ytDlp)
        fixture.model.refresh()
        XCTAssertEqual(fixture.model.states[.downloadAndConvert], .installed)

        // Now yt-dlp override turns outdated while FFmpeg override is healthy.
        fixture.runner.answer(UpdateFixture.oldVersion, at: fixture.systemURL(.ytDlp))
        fixture.runner.answer(UpdateFixture.newVersion, at: customFfmpeg)

        fixture.model.install(.downloadAndConvert)
        try await waitUntil("preflight detects outdated yt-dlp override", on: fixture.model) {
            !fixture.model.isInstalling && fixture.model.installTask == nil
        }
        guard case .blockedBySavedPath(let tool, let path, let status) = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected .blockedBySavedPath for yt-dlp, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }
        XCTAssertEqual(tool, .ytDlp)
        XCTAssertEqual(path, fixture.systemURL(.ytDlp))
        XCTAssertTrue(status.isOutdated)
        XCTAssertFalse(fixture.installer.isInstalled(.downloadAndConvert), "Must not download when yt-dlp override is outdated")
        XCTAssertEqual(fixture.model.installGeneration, 0)
    }

    /// Install All must retry a `.failed` bundle even when system copies make every helper
    /// resolve on disk, instead of discarding the failure as `.installed`.
    func testInstallMissingRetriesFailedBundleEvenWhenSystemCopiesResolve() async throws {
        let fixture = try UpdateFixture(failingDownload: true)
        defer { fixture.remove() }
        fixture.placeSystemCopies(of: HelperTool.allCases)
        fixture.runner.answer(UpdateFixture.newVersion, at: fixture.systemURL(.ytDlp))
        fixture.model.refresh()

        // First install fails (simulating partial failure while system copies exist).
        fixture.model.install(.downloadAndConvert)
        try await waitUntil("first install fails", on: fixture.model) {
            !fixture.model.isInstalling && fixture.model.installTask == nil
        }
        guard case .failed = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected .failed, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }

        // installMissing() must still retry the failed bundle (not clear it to .installed).
        fixture.model.installMissing()
        try await waitUntil("installMissing retries failed bundle", on: fixture.model) {
            !fixture.model.isInstalling && fixture.model.installTask == nil
        }
        guard case .failed = fixture.model.states[.downloadAndConvert] else {
            return XCTFail("Expected failed bundle to be retried and remain .failed, got \(String(describing: fixture.model.states[.downloadAndConvert]))")
        }
        XCTAssertEqual(fixture.model.installGeneration, 0)
    }

    // MARK: - Helpers

    private func makeTempRoot() throws -> URL {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("HelperToolSetupModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

}

private final class ExecutablePathSet: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: Set<String> = []

    func insert(_ path: String) {
        lock.withLock { _ = paths.insert(path) }
    }

    func contains(_ path: String) -> Bool {
        lock.withLock { paths.contains(path) }
    }
}

private final class FailingSetupDownloader: HelperDownloading, @unchecked Sendable {
    func download(
        _ url: URL,
        to destinationFile: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> URL {
        throw HelperInstallError.downloadFailed("test-checksums")
    }

    func fetchText(_ url: URL) async throws -> String {
        throw HelperInstallError.downloadFailed("test-checksums")
    }
}

private final class HangingSetupDownloader: HelperDownloading, @unchecked Sendable {
    func download(
        _ url: URL,
        to destinationFile: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> URL {
        try await runUntilCancelled()
        throw CancellationError()
    }

    func fetchText(_ url: URL) async throws -> String {
        try await runUntilCancelled()
        throw CancellationError()
    }
}

private final class SucceedingSetupRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
    }
}

/// Serves fixed bytes for every link, a yt-dlp release whose signed checksum list names them, and `pins` that pin them.
final class ChecksummedSetupDownloader: HelperDownloading, @unchecked Sendable {
    private static let payload = Data("payload".utf8)
    private static var hash: String {
        SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
    }

    static var pins: HelperToolPins {
        let pinned = { (name: String) in PinnedDownload(url: URL(string: "https://pins.example/\(name)")!, sha256: hash) }
        return HelperToolPins(
            ffmpeg: pinned("ffmpeg.zip"), ffprobe: pinned("ffprobe.zip"), uv: pinned("uv.tar.gz"),
            demucsRequirements: "demucs-mlx==1.6.1 --hash=sha256:\(hash)\n",
            ytDlpSigningKey: TestYtDlpSigner.key
        )
    }

    func download(
        _ url: URL,
        to destinationFile: URL,
        progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> URL {
        let sums = Data("\(Self.hash)  yt-dlp_macos\n".utf8)
        switch url.lastPathComponent {
        case "SHA2-256SUMS": try sums.write(to: destinationFile)
        case "SHA2-256SUMS.sig": try TestYtDlpSigner.signature(of: sums).write(to: destinationFile)
        default: try Self.payload.write(to: destinationFile)
        }
        progress(1)
        return url
    }

    func fetchText(_ url: URL) async throws -> String {
        TestYtDlpSigner.releaseJSON()
    }
}

/// ditto "extracts" an executable named after the zip; every other call succeeds.
private final class ExtractingSetupRunner: StreamingExternalProcessRunning, @unchecked Sendable {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        if request.executableURL.path == "/usr/bin/ditto", request.arguments.count == 4 {
            let name = URL(fileURLWithPath: request.arguments[2]).deletingPathExtension().lastPathComponent
            let target = URL(fileURLWithPath: request.arguments[3]).appendingPathComponent(name)
            FileManager.default.createFile(atPath: target.path, contents: Data("bin".utf8))
        }
        return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
    }

    func run(
        _ request: ExternalProcessRequest,
        onStandardOutput: @escaping @Sendable (String) -> Void,
        onStandardError: @escaping @Sendable (String) -> Void
    ) async throws -> ExternalProcessResult {
        try await run(request)
    }
}

/// A Tools folder in a temporary root, a fake system folder whose helpers exist only for the
/// locator, and a probe whose answer per path the test sets.
@MainActor
private struct UpdateFixture {
    nonisolated static let oldVersion = "2026.08.19"
    nonisolated static let newVersion = "2027.01.01"
    nonisolated static let referenceDate = Date(timeIntervalSince1970: 1_800_000_000)

    let root: URL
    let systemBin = URL(fileURLWithPath: "/fixture/homebrew/bin", isDirectory: true)
    let systemExecutables = ExecutablePathSet()
    let runner = PathAnsweringRunner()
    let store: UserDefaultsSettingsStore
    let locator: HelperToolLocator
    let installer: HelperToolInstaller
    let health: HelperToolHealth
    let model: HelperToolSetupModel

    /// `savedYtDlp`: Settings → Helpers holds the system yt-dlp as a saved path.
    init(
        savedYtDlp: Bool = false,
        failingDownload: Bool = false,
        customRunner: (any ExternalProcessRunning)? = nil
    ) throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("HelperToolSetupModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = UserDefaultsSettingsStore(
            userDefaults: try XCTUnwrap(UserDefaults(suiteName: "HelperToolSetupModelTests.\(UUID())")),
            key: "settings"
        )
        let systemYtDlp = systemBin.appendingPathComponent("yt-dlp")
        if savedYtDlp {
            try store.updateSettings { $0.helperTools.ytDlp = systemYtDlp }
        }
        let systemExecutables = systemExecutables
        locator = HelperToolLocator(
            managedRoot: root.appendingPathComponent("Tools", isDirectory: true),
            systemDirectories: [systemBin],
            isExecutable: { path in
                systemExecutables.contains(path) || HelperExecutableValidation.validate(url: URL(fileURLWithPath: path)) == nil
            }
        )
        let downloader: any HelperDownloading = failingDownload ? FailingSetupDownloader() : ChecksummedSetupDownloader()
        installer = HelperToolInstaller(
            locator: locator,
            pins: ChecksummedSetupDownloader.pins,
            downloader: downloader,
            processRunner: ExtractingSetupRunner()
        )
        let appSettings = AppSettingsObserver(store: store)
        health = HelperToolHealth(
            probe: HelperToolProbe(runner: customRunner ?? runner, referenceDate: Self.referenceDate, locator: locator),
            appSettings: appSettings
        )
        model = HelperToolSetupModel(
            locator: locator,
            installer: installer,
            settingsProvider: { appSettings.settings.helperTools },
            helperHealth: health
        )
    }

    var outdatedYtDlp: HelperToolSetupModel.BundleState {
        .needsUpdate(
            tool: .ytDlp,
            status: .outdated(
                current: Self.oldVersion,
                minimumExpected: YtDlpVersionPolicy.minimumExpectedVersion(referenceDate: Self.referenceDate)
            )
        )
    }

    func systemURL(_ tool: HelperTool) -> URL {
        systemBin.appendingPathComponent(tool.executableName)
    }

    func placeSystemCopies(of tools: [HelperTool]) {
        for tool in tools {
            systemExecutables.insert(systemURL(tool).path)
        }
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Answers a version check with the version set for its path; every other path, the app's
/// new copies among them, answers the current version.
private final class PathAnsweringRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: ExternalProcessResult] = [:]
    private var paths: [String] = []

    var requestedPaths: [String] { lock.withLock { paths } }

    func answer(_ version: String, at url: URL) {
        lock.withLock {
            answers[url.path] = ExternalProcessResult(exitCode: 0, standardOutput: "\(version)\n", standardError: "")
        }
    }

    func fail(at url: URL, message: String) {
        lock.withLock {
            answers[url.path] = ExternalProcessResult(exitCode: 1, standardOutput: "", standardError: message)
        }
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock {
            paths.append(request.executableURL.path)
            return answers[request.executableURL.path]
                ?? ExternalProcessResult(exitCode: 0, standardOutput: "\(UpdateFixture.newVersion)\n", standardError: "")
        }
    }
}

private extension HelperToolStatus {
    var isOutdated: Bool {
        if case .outdated = self { return true }
        return false
    }
}

/// Gated probe runner for testing supersession and cancellation without time waits.
private final class GatedProbeRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var callCount = 0
    private var continuations: [Int: CheckedContinuation<ExternalProcessResult, Error>] = [:]
    private var pendingResults: [Int: Result<ExternalProcessResult, Error>] = [:]
    private var cancelledCalls: Set<Int> = []
    private let started = TestEvent()

    func waitForStart(call: Int) async throws {
        try await started.wait("gated probe call \(call)", times: call)
    }

    func wasCancelled(call: Int) -> Bool {
        lock.withLock { cancelledCalls.contains(call) }
    }

    func complete(call: Int, version: String) {
        let result: Result<ExternalProcessResult, Error> = .success(
            ExternalProcessResult(exitCode: 0, standardOutput: "\(version)\n", standardError: "")
        )
        let cont: CheckedContinuation<ExternalProcessResult, Error>? = lock.withLock {
            if let existing = continuations.removeValue(forKey: call) {
                return existing
            }
            pendingResults[call] = result
            return nil
        }
        cont?.resume(with: result)
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        let id: Int = lock.withLock {
            callCount += 1
            return callCount
        }
        started.signal()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<ExternalProcessResult, Error>? = lock.withLock {
                    if let pending = pendingResults.removeValue(forKey: id) {
                        return pending
                    }
                    if cancelledCalls.contains(id) {
                        return .failure(CancellationError())
                    }
                    continuations[id] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let cont: CheckedContinuation<ExternalProcessResult, Error>? = lock.withLock {
                cancelledCalls.insert(id)
                return continuations.removeValue(forKey: id)
            }
            cont?.resume(throwing: CancellationError())
        }
    }
}

/// Answers every helper's version check with a current yt-dlp version.
private struct VersionAnsweringRunner: ExternalProcessRunning {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        ExternalProcessResult(exitCode: 0, standardOutput: "2027.01.01\n", standardError: "")
    }
}
