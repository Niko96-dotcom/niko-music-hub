import XCTest

/// A test waits for the event it needs (the job started, the model announced its change, the fake reached
/// its gate), never for time. A sleep guesses how long the work takes: on a loaded Mac the guess is short
/// and the test flakes, everywhere else it is long and the suite waits for nothing. 289 sleeps had piled up
/// under Tests/ by 2026-11-09, with 117 private polling helpers copied between files.
/// AGENTS.md row "Async tests"; each target's `EventWaits.swift`.
final class AsyncTestWaitSourceTests: XCTestCase {
    static let rule = RepoRule(
        name: "Async tests",
        why: "A sleep guesses how long the work takes: on a loaded Mac the test flakes, elsewhere the suite waits for nothing",
        see: "AGENTS.md row \"Async tests\"; the target's EventWaits.swift",
        fix: "Wait for the event with the target's EventWaits.swift: waitUntil on the model that changes, a TestEvent the fake signals, or the task under test. A site where time is the subject goes in sitesThatStay with its reason"
    )

    /// The time waits that stay, per file, one reason per site. A file may lose sites, never gain them:
    /// lower its list when a site goes, remove the file at zero. A new site needs a reason that time is
    /// the subject (a debounce, backoff, timeout or real-device duration under test) or that no event
    /// exists yet; prefer adding the event.
    static let sitesThatStay: [String: [String]] = [
        "Tests/AppCoreTests/ExternalProcessRunningTests.swift": [
            "the kernel posts a grandchild's exit before it leaves its group and the process table, and nothing announces the reap (timeout kill)",
            "the same kernel gap for the TERM-ignoring descendant and its group after the reap (reap at quit)",
        ],
        "Tests/AppCoreTests/FSEventsArchiveRootWatcherTests.swift": [
            "time is the subject: changes arrive faster than the coalescing window, and the watcher takes no clock",
            "time is the subject: a delivery must come before a trailing debounce would deliver, and the watcher takes no clock",
        ],
        "Tests/AppCoreTests/HelperToolSetupModelTests.swift": [
            "proves a negative with no barrier: the replaced cancelled run ends with no effect a test can await",
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveKeyboardFocusTests.swift": [
            "SwiftUI's first render of the hosted archive and its focus settling have no event to wait on",
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveMetadataEditingOwnerTests.swift": [
            "proves a negative with no barrier: the newer index write parks in the coordinator's private task chain, and nothing signals that",
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveMiniPlayerMetadataCacheTests.swift": [
            "possible product race: seekToHook sets the position to the hook, and a time-observer tick queued before the seek lands sets it back; an event wait reads the older time",
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveWorkflowUndoWiringTests.swift": [
            "one run-loop pass that waits for no time: only the run loop's observer may close UndoManager's event group",
        ],
        "Tests/FeatureArchiveBrowserTests/ProjectVaultQueueLivePhaseTests.swift": [
            "time is the subject: no snapshot poll across twice the production 750 ms phase cadence, which takes no clock",
        ],
        "Tests/FeatureAudioConverterTests/AudioConverterCancelTests.swift": [
            "kill(pid, 0) fails only after the runner reaps the child on its private wait queue, and nothing announces the reap",
        ],
        "Tests/FeatureAudioRecorderTests/MutedSelfProcessTapTests.swift": [
            "a fake device's 10 ms clock: the probe measures real-time windows and takes no clock",
        ],
        "Tests/FeatureAudioRecorderTests/RecorderHardwareUATTests.swift": [
            "opt-in hardware acceptance: records real system audio for a set length",
            "opt-in hardware acceptance: records five seconds of real ScreenCaptureKit audio",
        ],
        "Tests/FeatureAudioRecorderTests/ResilientSystemAudioRecordingSessionTests.swift": [
            "proves a negative with no barrier: after the held teardown the route rebuild resumes on the session actor and only returns",
        ],
        "Tests/FeatureAudioRecorderTests/SystemAudioCapturePermissionProbeTests.swift": [
            "a fake tap's 10 ms buffer clock: the probe's tap-ready and observation windows are real time with no clock seam",
            "a fake tone's first render tick, against the probe's real-time observation window",
            "a fake tone's 10 ms render clock, against the probe's real-time observation window",
        ],
        "Tests/FeatureAudioRecorderTests/WAVRecorderWriterTests.swift": [
            "time is the subject: wall time passes to prove currentTime counts written frames only; the writer reads Date() and takes no clock",
        ],
        "Tests/FeatureDownloaderTests/DownloaderViewModelTests.swift": [
            "time is the subject: outlasts the 40 ms debounce under test; the view model takes a duration, not a clock",
            "proves a negative with no barrier: the canceled URL check drops the late answer without a trace",
            "ShellJobStatusCenter does not publish the removal of an unlisted entry, and the start task that removes it is private",
        ],
        "Tests/FeatureStemSeparationTests/StemSeparationServiceTests.swift": [
            "JobRunner announces nothing when a canceled job's operation returns, so hasUnfinishedWork has no event here",
        ],
        "Tests/NikoMusicCoreTests/ParallelMapTests.swift": [
            "a transform that models slow work so worker threads overlap; a thread beyond the budget has no event to wait for",
        ],
        "Tests/ProjectVaultRuntimeTests/LiveProjectVaultRuntimeTests.swift": [
            "proves a negative with no barrier: no event marks that the second launch caller joined the blocked recovery",
        ],
    ]

    /// Every way a test waits for time: `Task.sleep`, `Thread.sleep`, the C sleeps, a clock's
    /// `sleep(for:)`/`sleep(until:)`, `asyncAfter`, a spun run loop, and an inverted expectation (it
    /// passes only by waiting out its timeout).
    static let timeWait =
        #"\bTask\.sleep\s*\(|\bThread\.sleep\s*\(|(?<![\w.])(?:u|nano)?sleep\s*\(|\.sleep\s*\(\s*(?:for|until)\s*:|\basyncAfter\s*\(|\bRunLoop\s*\.\s*(?:main|current)\s*\.\s*run\s*\(|\bisInverted\s*=\s*true\b"#

    /// A polling helper copied into a test file. A target keeps its waits in its `EventWaits.swift`.
    static let copiedWaitHelper = #"\bfunc\s+(?:waitUntil|waitFor)\s*[<(]"#

    /// The shared part of an XCTest target's `EventWaits.swift`: from this line to the next marker.
    static let sharedPartStart = "// This target's one place for waits"
    static let sharedPartEnd = "// MARK: - This target"
    /// The copy the self-tests prove (`EventWaitsTests`); every other XCTest copy must match it.
    static let provenEventWaits = "Tests/FeatureArchiveBrowserTests/EventWaits.swift"

    private static var testFiles: [String] {
        SourceTree.swiftFiles(under: "Tests/", atLeast: 300)
    }

    /// Only files whose raw text holds a word of a time wait are read as code; the rest cannot match.
    private static func files(mentioning words: [String]) -> [String] {
        testFiles.filter { path in
            let raw = SourceTree.read(path)
            return words.contains { raw.contains($0) }
        }
    }

    func testNoTestWaitsForTime() {
        let candidates = Self.files(mentioning: ["sleep", "asyncAfter", "RunLoop", "isInverted"])
        let sites = Dictionary(grouping: SourceTree.matches(Self.timeWait, in: candidates), by: \.path)
        for file in Set(sites.keys).union(Self.sitesThatStay.keys).sorted() {
            let found = sites[file] ?? []
            let allowed = Self.sitesThatStay[file]?.count ?? 0
            Self.rule.require(found.count <= allowed,
                              "\(file) waits for time at \(found.count) sites, \(allowed) listed in sitesThatStay: \(found)")
            Self.rule.require(found.count >= allowed,
                              "\(file) waits for time at \(found.count) sites, below the \(allowed) listed; remove the reasons of the sites that went from sitesThatStay")
        }
    }

    func testWaitHelpersLiveInEventWaits() {
        let candidates = Self.files(mentioning: ["func waitUntil", "func waitFor"]).filter { !$0.hasSuffix("/EventWaits.swift") }
        let copies = SourceTree.matches(Self.copiedWaitHelper, in: candidates)
        Self.rule.check(copies, "declares its own wait helper; use or extend the target's EventWaits.swift")
    }

    func testEveryXCTestTargetHasTheSameEventWaits() {
        let copies = Self.testFiles.filter { $0.hasSuffix("/EventWaits.swift") }
        XCTAssertTrue(copies.contains(Self.provenEventWaits), "The proven copy \(Self.provenEventWaits) is missing")
        let proven = Self.sharedPart(of: SourceTree.read(Self.provenEventWaits))
        XCTAssertFalse(proven.isEmpty, "\(Self.provenEventWaits) has no shared part between its markers")
        for copy in copies where copy != Self.provenEventWaits {
            let text = SourceTree.read(copy)
            // Swift Testing has no XCTWaiter or XCTFail; its copy keeps the names, not the text.
            guard text.contains("import XCTest"), !text.contains("import Testing") else { continue }
            Self.rule.require(Self.sharedPart(of: text) == proven,
                              "\(copy) differs from \(Self.provenEventWaits) above `\(Self.sharedPartEnd)`; copy the shared part and keep target waits below the marker")
        }
    }

    /// The detectors must catch the shipped mistakes, or they guard nothing.
    func testDetectorCatchesTheShippedMistakes() {
        func hits(_ pattern: String, _ line: String) -> Int {
            SourceTree.matches(SourceTree.regex(pattern), in: SourceLex.stripped(line)).count
        }
        let shipped = [
            "            try await Task.sleep(nanoseconds: 10_000_000)",
            "        try await Task.sleep(for: .milliseconds(50))",
            "                    try? await Task.sleep(for: .milliseconds(5))",
            "        Thread.sleep(forTimeInterval: 0.05)",
            "            usleep(10_000)",
            "        sleep(1)",
            "        try await ContinuousClock().sleep(for: .milliseconds(20))",
            "        try await clock.sleep(until: deadline, tolerance: nil)",
            "            eventQueue.asyncAfter(deadline: .now() + 0.05) { queued.signal() }",
            "        RunLoop.main.run(until: Date().addingTimeInterval(0.25))",
            "            RunLoop.current.run(until: Date().addingTimeInterval(0.02))",
            "        stale.isInverted = true",
        ]
        for line in shipped {
            XCTAssertEqual(hits(Self.timeWait, line), 1, "Detector misses: \(line)")
        }
        let allowed = [
            "        try await waitUntil(\"the scan\", on: viewModel) { !viewModel.isScanning }",
            "        try await gate.entered.wait(\"the scan parked at its gate\")",
            "        try await runUntilCancelled()",
            "        await sleeper.advance()",
            "        let sleep: @Sendable (Duration) async -> Void",
            "        HubTerminationCoordinator(jobStatusCenter: center, sleep: { _ in await clock.tick() })",
            "        XCTAssertFalse(expectation.isInverted)",
            "        // Task.sleep(for: .seconds(1)) in a comment",
            "        let line = \"try await Task.sleep(for: .seconds(1))\"",
        ]
        for line in allowed {
            XCTAssertEqual(hits(Self.timeWait, line), 0, "Detector flags allowed code: \(line)")
        }

        XCTAssertEqual(hits(Self.copiedWaitHelper, "private func waitUntil("), 1)
        XCTAssertEqual(hits(Self.copiedWaitHelper, "    private func waitFor(_ id: Job.ID) async throws {"), 1)
        XCTAssertEqual(hits(Self.copiedWaitHelper, "func waitUntil<Update>("), 1)
        XCTAssertEqual(hits(Self.copiedWaitHelper, "    func waitUntilDurable(_ location: URL) async throws -> VaultDurability {"), 0)
        XCTAssertEqual(hits(Self.copiedWaitHelper, "    func waitForRelease() async {"), 0)
        XCTAssertEqual(hits(Self.copiedWaitHelper, "        try await waitUntil(\"the scan\", on: viewModel) { true }"), 0)

        let planted = "import XCTest\n\n\(Self.sharedPartStart) …\nlet shared = 1\n\(Self.sharedPartEnd)\nlet local = 2\n"
        XCTAssertEqual(Self.sharedPart(of: planted), "\(Self.sharedPartStart) …\nlet shared = 1\n")
        XCTAssertEqual(Self.sharedPart(of: "let noMarkers = 1\n"), "")
    }

    /// The text from the shared part's first line up to its end marker; empty without both.
    static func sharedPart(of text: String) -> String {
        guard let start = text.range(of: sharedPartStart), let end = text.range(of: sharedPartEnd, range: start.upperBound..<text.endIndex)
        else { return "" }
        return String(text[start.lowerBound..<end.lowerBound])
    }
}
