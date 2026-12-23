@testable import NikoMusicHubKit
import AppKit
import CoreTestSupport
import HubTestSupport
import NikoMusicCore
import os
import SwiftUI
import XCTest

/// The scan at launch: it runs once, also when the archive pane opens before the songs are there, and it
/// reads the folders only after the filesystem watcher is live, so no change falls between the two.
@MainActor
final class ArchiveLaunchScanTests: XCTestCase {
    func testAWatcherThatFailsAfterTheLaunchIsLoggedAndTheScanStillRuns() async throws {
        let launch = try Launch()
        launch.watcher.settle(0, started: false)
        try await waitUntil("the scan's result", on: launch.store) { launch.store.scanDiagnostics != nil && !launch.store.isScanning }
        XCTAssertEqual(launch.scans.count, 1)
        XCTAssertTrue((launch.context.diagnostics as? CapturingDiagnostics)?.lines.contains { $0.hasPrefix("Archive filesystem watcher could not start") } ?? false)
        XCTAssertEqual(launch.store.statusBaseMessage, launch.store.scanDiagnostics?.compactSummaryLine)
    }

    func testARootChangeWhileTheWatcherStartsScansOnlyTheNewRootsAfterTheirWatcher() async throws {
        let launch = try Launch()
        try await waitUntil("the launch scan", on: launch.store) { launch.store.isScanning }
        await drainMainQueue()
        let added = try launch.makeRoot()
        launch.store.addRoots([added])
        await drainMainQueue()
        XCTAssertTrue(launch.store.isScanning)
        launch.watcher.settle(0, started: true)
        await drainMainQueue()
        XCTAssertEqual(launch.scans.count, 0, "the new scan waits for the new roots' watcher")

        launch.watcher.settle(1, started: true)
        try await waitUntil("the scan's result", on: launch.store) { launch.store.scanDiagnostics != nil && !launch.store.isScanning }
        XCTAssertEqual(launch.scans.roots.map { $0.map(\.lastPathComponent) },
                       [[launch.root, added].map(\.lastPathComponent)])
    }
}

/// A returning user's launch: one stored root, a watcher whose start the test settles, a counted scan.
@MainActor
private final class Launch {
    let base: URL
    let root: URL
    let context: ToolContext
    let watcher = HeldArchiveRootWatcher()
    let scans = ScanLog()
    let store: ArchiveLibraryStore

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("launch-scan-\(UUID())", isDirectory: true)
        root = base.appendingPathComponent("Root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        context = TestToolContext.make()
        try context.settingsStore.updateSettings { [root] settings in
            settings.musicRoots = [StoredMusicRoot(role: .scanOnly, url: root)]
            settings.archiveOnboardingCompleted = true
        }
        let song = Song(folderPath: root.appendingPathComponent("Song"), originalFolderName: "Song", displayTitle: "Song")
        store = ArchiveLibraryStore(context: context, archiveRootWatcher: watcher, scanOverride: { [scans] roots in
            scans.record(roots)
            return ScanResult(songs: [song])
        })
    }

    func makeRoot() throws -> URL {
        let url = base.appendingPathComponent("Added", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    deinit { try? FileManager.default.removeItem(at: base) }
}

private final class ScanLog: Sendable {
    private let calls = OSAllocatedUnfairLock<[[URL]]>(initialState: [])
    var roots: [[URL]] { calls.withLock { $0 } }
    var count: Int { roots.count }
    func record(_ roots: [URL]) { calls.withLock { $0.append(roots) } }
}

/// A watcher whose starts stay pending until the test settles each one.
private final class HeldArchiveRootWatcher: ArchiveRootWatching, Sendable {
    private struct Start: Sendable {
        let gate = TestGate()
        let answer = OSAllocatedUnfairLock(initialState: true)
    }
    private let starts = OSAllocatedUnfairLock<[Start]>(initialState: [])

    func setRoots(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> Bool { true }

    func startWatching(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> ArchiveRootWatchStart {
        let start = Start()
        starts.withLock { $0.append(start) }
        return .pending(Task {
            await start.gate.enterAndWait()
            return start.answer.withLock { $0 }
        })
    }

    func settle(_ index: Int, started: Bool) {
        let start = starts.withLock { $0[index] }
        start.answer.withLock { $0 = started }
        start.gate.open()
    }
}
