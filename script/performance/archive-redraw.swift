import AppCore
import AppKit
import Combine
import Darwin
import Foundation
import NikoMusicCore
import QuartzCore
import SwiftUI
@testable import FeatureArchiveBrowser

// Main-thread cost of one full redraw of the archive pane: the view model announces a
// change (`objectWillChange`, as every owner's publish does through `forwardChanges(of:)`)
// and the hosted pane renders again. Reads a synthetic archive (script/bakeoff), scans it
// into a temporary database, and writes nothing else. Prints one line with the median and
// pass or fail against the frame budget, and exits 0 only when the median is below the target.
//
//   script/benchmark_archive_startup.sh redraw --archive <CubaseArchive> [--database <archive-index.sqlite>]
//       [--target-ms 8] [--samples 40] [--root pane|browser|board] [--layout board|list] [--filter <query>]
//       [--interactions] [--loop-seconds S] [--loop-kind redraw|selection|search] [--background]
// script/performance/redraw-10k.sh prepares the 10,000-song archive and its seeded database once and runs this.
// --database copies a prepared database (for example one written by script/bakeoff/seed-history.swift,
// which spreads the songs over the workflow stages) into the temporary folder before the scan; the
// original is not opened. --interactions also measures a selection change on the board and the
// main-thread run-loop pass that applies a debounced search result. --background leaves the app
// inactive and its window not key, so the run does not take the front from the app in use (a DAW,
// a remote session); compare only runs made the same way.

private struct SilentDiagnostics: Diagnostics {
    func log(_ level: DiagnosticLevel, _ message: String) {}
}

private struct NoFileActions: FileActions {
    func chooseOutputFolder() -> URL? { nil }
    func chooseDirectory(prompt: String) -> URL? { nil }
    func chooseExecutable(prompt: String) -> URL? { nil }
    func chooseAudioFile(prompt: String) -> URL? { nil }
    func revealInFinder(_ url: URL) {}
}

private func threadCPUTime() -> Double {
    var value = timespec()
    clock_gettime(CLOCK_THREAD_CPUTIME_ID, &value)
    return Double(value.tv_sec) + Double(value.tv_nsec) / 1e9
}

private func percentile(_ values: [Double], _ fraction: Double) -> Double {
    let sorted = values.sorted()
    guard !sorted.isEmpty else { return 0 }
    return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * fraction + 0.5))]
}

private func report(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// The archive pane as the shell stacks it: the browser over the persistent player bar.
private struct PaneRoot: View {
    let context: ToolContext
    let model: ArchiveBrowserViewModel
    var body: some View {
        VStack(spacing: 0) {
            ArchiveBrowserView(context: context, viewModel: model)
            ArchivePersistentPlayerView(viewModel: model) {}
        }
        .frame(minWidth: 900, minHeight: 600)
    }
}

private struct BrowserRoot: View {
    let context: ToolContext
    let model: ArchiveBrowserViewModel
    var body: some View {
        ArchiveBrowserView(context: context, viewModel: model)
            .frame(minWidth: 900, minHeight: 600)
    }
}

/// The board alone, with its own projection cache, to split the pane's cost.
private struct BoardRoot: View {
    let model: ArchiveBrowserViewModel
    @StateObject private var cache: ArchiveBoardProjectionCache
    @FocusState private var focus: ArchiveKeyboardFocus?
    init(model: ArchiveBrowserViewModel) {
        self.model = model
        _cache = StateObject(wrappedValue: ArchiveBoardProjectionCache(songs: model.browse.filteredSongs))
    }
    var body: some View {
        ArchiveBoardView(viewModel: model, projectionCache: cache, onChooseRoot: {}, keyboardFocus: $focus)
            .frame(minWidth: 900, minHeight: 600)
    }
}

/// Main-thread CPU of each run-loop pass, and whether a change was sent in it.
@MainActor
private final class RunLoopPassMeter {
    private var passStart = 0.0
    private var observer: CFRunLoopObserver?
    var sentInPass = false
    private(set) var sendPasses: [Double] = []
    private(set) var quietPasses: [Double] = []
    var allPasses: [Double] { sendPasses + quietPasses }

    func reset() {
        sendPasses.removeAll()
        quietPasses.removeAll()
    }

    func start() {
        passStart = threadCPUTime()
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, Int.max) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = threadCPUTime()
                if activity == .afterWaiting {
                    self.passStart = now
                } else {
                    let cost = (now - self.passStart) * 1000
                    if self.sentInPass { self.sendPasses.append(cost) } else { self.quietPasses.append(cost) }
                    self.sentInPass = false
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    func stop() {
        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
        observer = nil
    }
}

@main
struct ArchiveRedrawBenchmark {
    @MainActor
    static func main() {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
        do {
            // `exit` skips `defer`: `measure()` returns, so its cleanup runs first.
            exit(try measure())
        } catch {
            report("redraw benchmark failed: \(error)")
            exit(2)
        }
    }

    /// 0: the median is below the target; 1: it is not; 2 and 64: the run could not measure.
    @MainActor
    private static func measure() throws -> Int32 {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var archivePath: String?
        var databasePath: String?
        var interactions = false
        var samples = 40
        var targetMs = 8.0
        var minimumSongs = 10_000
        var rootKind = "pane"
        var layout = "board"
        var filter: String?
        var loopSeconds = 0.0
        var background = false
        var loopKind = "redraw"
        while !arguments.isEmpty {
            let argument = arguments.removeFirst()
            func value() -> String { arguments.isEmpty ? "" : arguments.removeFirst() }
            switch argument {
            case "--archive": archivePath = value()
            case "--database": databasePath = value()
            case "--interactions": interactions = true
            case "--samples": samples = Int(value()) ?? samples
            case "--target-ms": targetMs = Double(value()) ?? targetMs
            case "--min-songs": minimumSongs = Int(value()) ?? minimumSongs
            case "--root": rootKind = value()
            case "--layout": layout = value()
            case "--filter": filter = value()
            case "--loop-seconds": loopSeconds = Double(value()) ?? loopSeconds
            case "--background": background = true
            case "--loop-kind": loopKind = value()
            default:
                report("unknown argument \(argument)")
                return 64
            }
        }
        guard let archivePath, ["pane", "browser", "board"].contains(rootKind), ["board", "list"].contains(layout),
              ["redraw", "selection", "search"].contains(loopKind) else {
            report("usage: archive-redraw --archive <dir> [--database <sqlite>] [--target-ms 8] [--samples 40] [--min-songs 10000] [--root pane|browser|board] [--layout board|list] [--filter <query>] [--interactions] [--loop-seconds S] [--loop-kind redraw|selection|search] [--background]")
            return 64
        }

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("NMH-Redraw-Bench-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let suite = "NMH.Redraw.Performance.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        // Removing the domain leaves an empty plist behind; remove that too.
        let suitePlist = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences/\(suite).plist")
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? fm.removeItem(at: suitePlist)
            try? fm.removeItem(at: work)
        }
        let archive = URL(fileURLWithPath: archivePath, isDirectory: true).standardizedFileURL
        let settingsStore = UserDefaultsSettingsStore(userDefaults: defaults, key: "settings")
        try settingsStore.updateSettings {
            $0.musicRoots = [StoredMusicRoot(role: .scanOnly, displayName: "Redraw Archive", pathFallback: archive.path)]
            $0.archiveOnboardingCompleted = true
            $0.outputFolder = StoredFolderLocation(url: work.appendingPathComponent("Output"))
        }
        let jobRunner = JobRunner()
        let context = ToolContext(
            settingsStore: settingsStore,
            preferences: UserDefaultsPreferenceStore(userDefaults: defaults),
            outputInboxStore: JSONOutputInboxStore(storageURL: work.appendingPathComponent("inbox.json")),
            jobRunner: jobRunner,
            fileActions: NoFileActions(),
            diagnostics: SilentDiagnostics(),
            processRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry()),
            jobStatusCenter: ShellJobStatusCenter(jobRunner: jobRunner),
            navigationHistory: HubNavigationHistory(),
            appSettings: AppSettingsObserver(store: settingsStore),
            router: QuickAccessRouter(),
            settingsRepair: SettingsRepairModel(store: settingsStore, backupDirectory: nil),
            audioCaptureActivity: AudioCaptureActivity()
        )
        let runtime = MusicHubRuntimeEnvironment(environment: [MusicHubRuntimeEnvironment.dryRunOpenKey: "1"])

        NSApplication.shared.setActivationPolicy(background ? .accessory : .regular)
        NSApplication.shared.finishLaunching()

        let databaseURL = work.appendingPathComponent("archive-index.sqlite")
        if let databasePath {
            // With SQLite's side files, which can hold rows not yet written into the database file.
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: databasePath + suffix) {
                try fm.copyItem(at: URL(fileURLWithPath: databasePath + suffix),
                                to: URL(fileURLWithPath: databaseURL.path + suffix))
            }
        }
        let database = try SQLiteArchiveDatabase(databaseURL: databaseURL)
        let model = ArchiveBrowserViewModel(
            context: context,
            archiveIndexStore: try SQLiteArchiveIndexStore(database: database),
            songMetadataStore: try SQLiteSongUserMetadataStore(database: database),
            archiveRootWatcher: NoopArchiveRootWatcher(),
            collaboratorStore: try SQLiteCollaboratorStore(database: database),
            runtime: runtime
        )

        var cancellables = Set<AnyCancellable>()
        var scanStarted = false
        var scanFinished = false
        model.library.$isScanning.sink { scanning in
            if scanning { scanStarted = true }
            if !scanning, scanStarted { scanFinished = true }
        }.store(in: &cancellables)

        let window = NSWindow(
            contentRect: NSRect(x: 80, y: 80, width: 1440, height: 900),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = "Niko Music Hub — Redraw Benchmark"
        let host: NSView
        switch rootKind {
        case "board": host = NSHostingView(rootView: BoardRoot(model: model))
        case "browser": host = NSHostingView(rootView: BrowserRoot(context: context, model: model))
        default: host = NSHostingView(rootView: PaneRoot(context: context, model: model))
        }
        window.contentView = host
        if background {
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate()
        }

        func run(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        func render() {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }

        let scanStart = CACurrentMediaTime()
        Task { await model.scan() }
        while !scanFinished && CACurrentMediaTime() - scanStart < 900 { run(0.005) }
        guard scanFinished else { report("scan did not finish"); return 2 }
        let scanSeconds = CACurrentMediaTime() - scanStart
        run(2.0)
        render()
        if let filter {
            model.browse.setSearchQuery(filter, immediate: true)
            run(1.0)
            render()
        }
        if layout == "list" {
            model.setBrowseLayout(list: true)
            run(1.0)
            render()
        }
        let songCount = model.songs.count
        let shownCount = model.browse.filteredSongs.count
        let lanes = ArchiveBoardProjection.columns(from: model.browse.filteredSongs, preservingOrder: false)
            .map { "\($0.title)=\($0.songs.count)" }.joined(separator: " ")
        report("songs=\(songCount) shown=\(shownCount) mode=\(model.page.viewMode) root=\(rootKind) scan_s=\(String(format: "%.1f", scanSeconds))")
        report("lanes: \(lanes)")
        guard songCount >= minimumSongs else {
            report("the archive holds \(songCount) songs; this measurement needs at least \(minimumSongs)")
            return 2
        }

        // 1. A send and a synchronous render, against the same render without a change.
        var redraw: [Double] = []
        var idleRender: [Double] = []
        for index in 0...samples {
            run(0.05)
            render()
            let base = threadCPUTime()
            render()
            let baseCost = (threadCPUTime() - base) * 1000
            run(0.02)
            let start = threadCPUTime()
            model.objectWillChange.send()
            render()
            let cost = (threadCPUTime() - start) * 1000
            if index > 0 { redraw.append(cost); idleRender.append(baseCost) }
        }

        // 2. The same change through the run loop, as the app sees it: the main-thread CPU of
        //    each run-loop pass that carried a send (timer fire, SwiftUI update, commit).
        let meter = RunLoopPassMeter()
        meter.start()
        let sendTimer = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                meter.sentInPass = true
                model.objectWillChange.send()
            }
        }
        RunLoop.main.add(sendTimer, forMode: .common)
        run(Double(samples) * 0.1 + 0.5)
        sendTimer.invalidate()
        meter.stop()

        // 3. Interactions: a click that selects a song in another lane, and the run-loop pass that
        //    applies a debounced search result (typing in the board's search field).
        var selection: [Double] = []
        var searchResult: [Double] = []
        if interactions {
            let columns = ArchiveBoardProjection.columns(from: model.browse.filteredSongs, preservingOrder: false)
                .filter { !$0.songs.isEmpty }
            if columns.count >= 2 {
                let songs = [columns[0].songs[0], columns[1].songs[0]]
                for index in 0...samples {
                    run(0.05)
                    render()
                    let start = threadCPUTime()
                    model.selectSongOnBoard(songs[index % 2])
                    render()
                    let cost = (threadCPUTime() - start) * 1000
                    if index > 0 { selection.append(cost) }
                }
                model.clearSelection(stopPlayback: false)
                run(0.2)
            }
            let searchMeter = RunLoopPassMeter()
            searchMeter.start()
            let queries = ["amber", "moth", "neon tide", "velvet"]
            for index in 0..<max(4, samples / 4) {
                searchMeter.reset()
                model.browse.setSearchQuery(queries[index % queries.count])
                run(0.8)
                if let longest = searchMeter.allPasses.max() { searchResult.append(longest) }
            }
            searchMeter.stop()
            model.browse.clearSearch()
            run(0.5)
        }

        if loopSeconds > 0 {
            // For a profiler attached to the pid: back-to-back redraws, selections in two lanes, or
            // debounced search results, with markers before and after.
            let columns = ArchiveBoardProjection.columns(from: model.browse.filteredSongs, preservingOrder: false)
                .filter { !$0.songs.isEmpty }
            let queries = ["amber", "moth", "neon tide", "velvet"]
            report("LOOP_START pid=\(getpid()) kind=\(loopKind)")
            let end = CACurrentMediaTime() + loopSeconds
            var index = 0
            while CACurrentMediaTime() < end {
                switch loopKind {
                case "selection" where columns.count >= 2:
                    model.selectSongOnBoard(columns[index % 2].songs[0])
                    render()
                    run(0.001)
                case "search":
                    model.browse.setSearchQuery(queries[index % queries.count])
                    run(0.8)
                default:
                    model.objectWillChange.send()
                    render()
                    run(0.001)
                }
                index += 1
            }
            report("LOOP_END")
        }

        let median = percentile(redraw, 0.5)
        let summary: [String: Any] = [
            "songs": songCount,
            "shown": shownCount,
            "root": rootKind,
            "background": background,
            "samples": redraw.count,
            "redraw_median_ms": median,
            "redraw_p90_ms": percentile(redraw, 0.9),
            "redraw_min_ms": redraw.min() ?? 0,
            "redraw_max_ms": redraw.max() ?? 0,
            "render_without_change_median_ms": percentile(idleRender, 0.5),
            "runloop_send_pass_median_ms": percentile(meter.sendPasses, 0.5),
            "runloop_send_pass_p90_ms": percentile(meter.sendPasses, 0.9),
            "runloop_send_passes": meter.sendPasses.count,
            "runloop_quiet_pass_median_ms": percentile(meter.quietPasses, 0.5),
            "target_ms": targetMs,
            "selection_median_ms": percentile(selection, 0.5),
            "selection_p90_ms": percentile(selection, 0.9),
            "search_result_pass_median_ms": percentile(searchResult, 0.5),
            "search_result_pass_max_ms": searchResult.max() ?? 0,
        ]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
        let passes = median < targetMs
        let verdict = String(
            format: "REDRAW %d songs (%d shown, root %@): median %.1f ms, p90 %.1f ms, run-loop pass %.1f ms. Target %.1f ms: %@. 16 ms minimum: %@.",
            songCount, shownCount, rootKind, median, percentile(redraw, 0.9), percentile(meter.sendPasses, 0.5),
            targetMs, passes ? "PASS" : "FAIL", median < 16 ? "PASS" : "FAIL"
        )
        print(verdict)
        if interactions {
            print(String(format: "INTERACTIONS: selection median %.1f ms, p90 %.1f ms; debounced search result pass median %.1f ms, max %.1f ms.",
                         percentile(selection, 0.5), percentile(selection, 0.9),
                         percentile(searchResult, 0.5), searchResult.max() ?? 0))
        }
        window.close()
        return passes ? 0 : 1
    }
}
