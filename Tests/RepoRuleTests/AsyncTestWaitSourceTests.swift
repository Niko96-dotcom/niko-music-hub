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

    /// A time wait that stays: the function it counts in (`waitAnchors(in:)`), and why it stays.
    struct StayingWait: Sendable {
        let anchor: String
        let reason: String

        init(_ anchor: String, _ reason: String) {
            self.anchor = anchor
            self.reason = reason
        }
    }

    /// The time waits that stay, per file, one entry per site, bound to the function the site counts
    /// in. A file may lose sites, never gain them: remove the entry of a site that went. A new site
    /// needs a reason that time is the subject (a debounce, backoff, timeout or real-device duration
    /// under test) or that no event exists yet; prefer adding the event.
    static let sitesThatStay: [String: [StayingWait]] = [
        "Tests/AppCoreTests/EventWaits.swift": [
            .init("blockUntil", "a failure bound, not a pace: the event signals the semaphore, and the timeout only ends a broken run"),
        ],
        "Tests/AppCoreTests/ExternalProcessRunningTests.swift": [
            .init("testTimeoutKillsDescendantProcessGroup",
                  "the kernel posts a grandchild's exit before it leaves its group and the process table, and nothing announces the reap"),
            .init("testReapLiveProcessGroupsKillsRunningHelperAndItsChildren",
                  "the same kernel gap for the TERM-ignoring descendant and its group after the reap"),
        ],
        "Tests/AppCoreTests/FSEventsArchiveRootWatcherTests.swift": [
            .init("testContinuousChangesDoNotPostponeDeliveryIndefinitely",
                  "time is the subject: changes arrive faster than the coalescing window, and the watcher takes no clock"),
            .init("testContinuousChangesDoNotPostponeDeliveryIndefinitely",
                  "time is the subject: a delivery must come before a trailing debounce would deliver, and the watcher takes no clock"),
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveKeyboardFocusTests.swift": [
            .init("testEscClosesADetailOpenedWithoutAClick", "spin(): SwiftUI's first render of the hosted archive has no event to wait on"),
            .init("testEscClosesADetailOpenedWithoutAClick", "spin(): the focus settling after the detail opens has no event to wait on"),
            .init("testHiddenArchiveGivesTheKeyboardUpAndTakesItBackWhenShown",
                  "spin(): SwiftUI's first render of the hosted archive has no event to wait on"),
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveMetadataEditingOwnerTests.swift": [
            .init("testRootResetSerializesBehindHeldOlderWrite",
                  "proves a negative with no barrier: the newer index write parks in the coordinator's private task chain, and nothing signals that"),
        ],
        "Tests/FeatureArchiveBrowserTests/ArchiveMiniPlayerMetadataCacheTests.swift": [
            .init("testLateValidatedCachedHookSeeksForTheStillActivePlayRequest",
                  "possible product race: seekToHook sets the position to the hook, and a time-observer tick queued before the seek lands sets it back; an event wait reads the older time"),
        ],
        "Tests/FeatureArchiveBrowserTests/ProjectVaultQueueLivePhaseTests.swift": [
            .init("testLiveArchivePhaseMessageTracksPersistedSnapshotsWhilePerformGated",
                  "time is the subject: no snapshot poll across twice the production 750 ms phase cadence, which takes no clock"),
        ],
        "Tests/FeatureAudioRecorderTests/MutedSelfProcessTapTests.swift": [
            .init("startDelivering", "a fake device's 10 ms clock: the probe measures real-time windows and takes no clock"),
        ],
        "Tests/FeatureAudioRecorderTests/RecorderHardwareUATTests.swift": [
            .init("testLiveRouteProducesAudibleVerifiedWAV", "opt-in hardware acceptance: records real system audio for a set length"),
            .init("testLiveScreenCaptureKitFallbackProducesAudibleVerifiedWAV",
                  "opt-in hardware acceptance: records five seconds of real ScreenCaptureKit audio"),
        ],
        "Tests/FeatureAudioRecorderTests/ResilientSystemAudioRecordingSessionTests.swift": [
            .init("testStopDuringRouteRebuildTeardownStartsNoNewBackend",
                  "proves a negative with no barrier: after the held teardown the route rebuild resumes on the session actor and only returns"),
        ],
        "Tests/FeatureAudioRecorderTests/SystemAudioCapturePermissionProbeTests.swift": [
            .init("start", "a fake tap's 10 ms buffer clock: the probe's tap-ready and observation windows are real time with no clock seam"),
            .init("start", "a fake tone's first render tick, against the probe's real-time observation window"),
            .init("start", "a fake tone's 10 ms render clock, against the probe's real-time observation window"),
        ],
        "Tests/FeatureAudioRecorderTests/WAVRecorderWriterTests.swift": [
            .init("testCurrentTimeCountsWrittenAudioNotWallTime",
                  "time is the subject: wall time passes to prove currentTime counts written frames only; the writer reads Date() and takes no clock"),
        ],
        "Tests/FeatureDownloaderTests/DownloaderViewModelTests.swift": [
            .init("testCanceledDebounceNeverProbesYtDlp",
                  "time is the subject: outlasts the 40 ms debounce under test; the view model takes a duration, not a clock"),
            .init("testSlowURLAResultCannotOverwriteURLB",
                  "proves a negative with no barrier: the canceled URL check drops the late answer without a trace"),
            .init("testViewModelCanDeallocateWithPendingDebounce",
                  "a release has no event: twenty main-actor turns let queued work that holds the view model end"),
            .init("testQuitDuringPendingDownloadStartCancelsLookupAndUnregisters",
                  "ShellJobStatusCenter does not publish the removal of an unlisted entry, and the start task that removes it is private"),
        ],
        "Tests/NikoMusicCoreTests/ParallelMapTests.swift": [
            .init("testRunsOnSeveralThreadsForLargeInput",
                  "a failure bound, not a pace: the second thread signals the semaphore, and the timeout only ends a broken run"),
            .init("testThreadBudgetIsNotExceeded",
                  "a transform that models slow work so worker threads overlap; a thread beyond the budget has no event to wait for"),
        ],
        "Tests/ProjectVaultRuntimeTests/LiveProjectVaultRuntimeTests.swift": [
            .init("testConcurrentRuntimeRecoveryUsesOneLeaseAndOneProviderAttempt",
                  "proves a negative with no barrier: no event marks that the second launch caller joined the blocked recovery"),
        ],
    ]

    /// Every way a test waits for time: `Task.sleep` (also on a specialized `Task`), `Thread.sleep`,
    /// the C sleeps, a clock's `sleep(for:)`/`sleep(until:)`, `asyncAfter`, a run loop run until a date
    /// or for good (one pass `before: .distantPast` waits for no time), `CFRunLoopRun`, a semaphore,
    /// group or condition waited on until a deadline, an inverted expectation (it passes only by waiting
    /// out its timeout), and a loop of `Task.yield()`.
    static let timeWait = [
        #"\bTask\s*(?:<[^>]*>)?\s*\.\s*sleep\s*\("#,
        #"\bThread\s*\.\s*sleep\s*\("#,
        #"(?<![\w.])(?<!func\s)(?:u|nano)?sleep\s*\("#,
        #"\.sleep\s*\(\s*(?:for|until)\s*:"#,
        #"\basyncAfter\s*\("#,
        #"\bRunLoop\s*\.\s*(?:main|current)\s*\.\s*run\s*\(\s*\)"#,
        #"\.run\s*\(\s*(?:mode\s*:[^,)]*,\s*)?(?:until|before)\s*:(?!\s*\.distantPast\b)"#,
        #"\bCFRunLoopRun(?:InMode)?\s*\("#,
        #"\.wait\s*\(\s*(?:timeout|until)\s*:"#,
        #"\bisInverted\s*=\s*true\b"#,
        #"\b(?:for|while)\b[^{};]*\{\s*(?:try\s+)?await\s+Task\s*\.\s*yield\s*\(\s*\)"#,
        #"\brepeat\s*\{\s*(?:try\s+)?await\s+Task\s*\.\s*yield\s*\(\s*\)"#,
    ].joined(separator: "|")

    /// Words one of those shapes needs; a file without any of them is not read as code.
    static let timeWaitWords = ["sleep", "asyncAfter", "RunLoop", ".run(", "wait(", "isInverted", "Task.yield"]

    /// A polling helper copied into a test file. A target keeps its waits in its `EventWaits.swift`.
    static let copiedWaitHelper = #"\bfunc\s+(?:waitUntil|waitFor)\s*[<(]"#

    /// The shared part of a target's `EventWaits.swift`: from this line to the next marker.
    static let sharedPartStart = "// This target's one place for waits"
    static let sharedPartEnd = "// MARK: - This target"
    /// The copy the self-tests prove (`EventWaitsTests`); every other copy must match it.
    static let provenEventWaits = "Tests/FeatureArchiveBrowserTests/EventWaits.swift"
    /// Test targets with async functions that need no copy, each with its reason.
    static let targetsWithoutEventWaits: [String: String] = [
        "RepoRuleTests": "reads source text; its async functions wait for nothing",
    ]

    private static var testFiles: [String] {
        SourceTree.swiftFiles(under: "Tests/", atLeast: 300)
    }

    /// Only files whose raw text holds one of `words` are read as code; the rest cannot match.
    private static func files(mentioning words: [String]) -> [String] {
        testFiles.filter { path in
            let raw = SourceTree.read(path)
            return words.contains { raw.contains($0) }
        }
    }

    func testNoTestWaitsForTime() {
        let sites = Self.files(mentioning: Self.timeWaitWords).flatMap { Self.waitAnchors(in: $0) }
        let found = Dictionary(grouping: sites, by: \.match.path)
        for file in Set(found.keys).union(Self.sitesThatStay.keys).sorted() {
            var listed = (Self.sitesThatStay[file] ?? []).map(\.anchor)
            var unlisted: [AnchoredWait] = []
            for site in found[file] ?? [] {
                if let index = listed.firstIndex(of: site.anchor) {
                    listed.remove(at: index)
                } else {
                    unlisted.append(site)
                }
            }
            Self.rule.check(unlisted.map { "\($0.match) waits for time in \($0.anchor), and sitesThatStay lists no such site there" })
            Self.rule.check(listed.map { "\(file) lists a time wait in \($0) that is no longer there; remove its entry from sitesThatStay" })
        }
    }

    func testWaitHelpersLiveInEventWaits() {
        let candidates = Self.files(mentioning: ["func waitUntil", "func waitFor"]).filter { !$0.hasSuffix("/EventWaits.swift") }
        let copies = SourceTree.matches(Self.copiedWaitHelper, in: candidates)
        Self.rule.check(copies, "declares its own wait helper; use or extend the target's EventWaits.swift")
    }

    func testEveryTargetThatWaitsHasTheSameEventWaits() {
        let proven = Self.sharedPart(of: SourceTree.read(Self.provenEventWaits))
        XCTAssertFalse(proven.isEmpty, "\(Self.provenEventWaits) has no shared part between its markers")
        let asyncFunction = SourceTree.regex(#"\)\s*(?:async|async\s+throws|throws\s+async)\b"#)
        let targets = Dictionary(grouping: Self.testFiles) { String($0.split(separator: "/")[1]) }
        for (target, files) in targets.sorted(by: { $0.key < $1.key }) {
            let copy = "Tests/\(target)/EventWaits.swift"
            guard files.contains(copy) else {
                let waits = files.contains { !SourceTree.matches(asyncFunction, in: SourceTree.read($0, .code)).isEmpty }
                Self.rule.require(!waits || Self.targetsWithoutEventWaits[target] != nil,
                                  "\(target) has async functions and no \(copy); copy \(Self.provenEventWaits) there")
                continue
            }
            let text = SourceTree.read(copy)
            if text.contains("import Testing") {
                // Swift Testing has no XCTFail and no file/line: its copy keeps the API, not the text.
                Self.rule.require(Self.api(of: Self.sharedPart(of: text)) == Self.api(of: proven),
                                  "\(copy) declares a different API above `\(Self.sharedPartEnd)` than \(Self.provenEventWaits); keep the same names, labels and sections")
            } else {
                Self.rule.require(Self.sharedPart(of: text) == proven,
                                  "\(copy) differs from \(Self.provenEventWaits) above `\(Self.sharedPartEnd)`; copy the shared part and keep target waits below the marker")
            }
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
            "        try await Task<Never, Never>.sleep(for: .milliseconds(5))",
            "        Thread.sleep(forTimeInterval: 0.05)",
            "            usleep(10_000)",
            "        sleep(1)",
            "        try await ContinuousClock().sleep(for: .milliseconds(20))",
            "        try await clock.sleep(until: deadline, tolerance: nil)",
            "            eventQueue.asyncAfter(deadline: .now() + 0.05) { queued.signal() }",
            "        RunLoop.main.run(until: Date().addingTimeInterval(0.25))",
            "            RunLoop.current.run(until: Date().addingTimeInterval(0.02))",
            "        runLoop.run(mode: .default, before: Date().addingTimeInterval(0.1))",
            "        RunLoop.main.run()",
            "        CFRunLoopRunInMode(.defaultMode, 0.1, false)",
            "        _ = pause.wait(timeout: .now() + 0.1)",
            "        _ = condition.wait(until: Date().addingTimeInterval(0.1))",
            "        stale.isInverted = true",
            "        for _ in 0..<20 where weakViewModel != nil {\n            await Task.yield()\n        }",
            "        while !done { await Task.yield() }",
            "        repeat { await Task.yield() } while !done",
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
            "    func sleep(_ duration: Duration) async {",
            "        HubTerminationCoordinator(jobStatusCenter: center, sleep: { _ in await clock.tick() })",
            "        RunLoop.current.run(mode: .default, before: .distantPast)",
            "        let result = await XCTWaiter().fulfillment(of: [expectation], timeout: timeout)",
            "        semaphore.wait()",
            "        await Task.yield()",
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

    /// A wait counts in the function it is in, and a helper that waits counts once per call.
    func testWaitAnchorsCountEachCallOfAWaitingHelper() {
        let planted = """
        final class PlantedTests: XCTestCase {
            func testOne() async throws {
                try await Task.sleep(for: .milliseconds(5))
                spin()
                self.spin(0.1)
            }

            func testTwo() {
                spin()
                other.spin()
            }

            private func spin(_ seconds: TimeInterval = 0.2) {
                RunLoop.main.run(until: Date().addingTimeInterval(seconds))
            }
        }

        final class FakeTap {
            func start() async {
                while running { try? await Task.sleep(for: .milliseconds(10)) }
            }
        }
        """
        let anchors = Self.anchors(of: SourceTree.regex(Self.timeWait), in: SourceLex.stripped(planted), path: "Planted.swift")
        XCTAssertEqual(anchors.map(\.anchor), ["testOne", "testOne", "testOne", "testTwo", "start"])
    }

    /// The Swift Testing copy is compared by its API: a changed label, name or section shows.
    func testSharedPartAPIComparesNamesLabelsAndSections() {
        let xctest = """
        // MARK: - A task under test
        let eventWaitTimeout: TimeInterval = 10
        @discardableResult
        func waitFor<Value: Sendable>(
            _ what: String,
            _ task: Task<Value, Never>,
            timeout: TimeInterval = eventWaitTimeout,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> Value {
            let finished = TestEvent()
        }
        private func waitForExpectation(_ expectation: XCTestExpectation) async {}
        """
        let swiftTesting = """
        // MARK: - A task under test
        let eventWaitTimeout: TimeInterval = 10
        @discardableResult
        func waitFor<Value: Sendable>(
            _ what: String,
            _ task: Task<Value, Never>,
            timeout: TimeInterval = eventWaitTimeout,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Value {
            let finished = TestEvent()
        }
        """
        XCTAssertEqual(Self.api(of: xctest), ["// MARK: - A task under test", "let eventWaitTimeout", "func waitFor(_,_,timeout)"])
        XCTAssertEqual(Self.api(of: xctest), Self.api(of: swiftTesting))
        XCTAssertNotEqual(Self.api(of: xctest), Self.api(of: swiftTesting.replacingOccurrences(of: "timeout:", with: "bound:")))
    }

    /// A time wait and the function it counts in.
    struct AnchoredWait: CustomStringConvertible {
        let anchor: String
        let match: SourceTree.Match
        var description: String { "\(match) in \(anchor)" }
    }

    /// Where each time wait in `path` counts, named by the function it is in. A wait inside a function
    /// that is not a test counts once per unqualified call of that function in the file, under the
    /// caller's name, so a helper that sleeps cannot hide its callers; a function the file never calls
    /// (a fake's method that the code under test calls) counts once under its own name.
    static func waitAnchors(in path: String) -> [AnchoredWait] {
        anchors(of: SourceTree.regex(timeWait), in: SourceTree.read(path, .code), path: path)
    }

    static func anchors(of pattern: NSRegularExpression, in code: String, path: String) -> [AnchoredWait] {
        let text = code as NSString
        let whole = NSRange(location: 0, length: text.length)
        let declarations = functionDeclaration.matches(in: code, range: whole).map {
            (location: $0.range.location, name: text.substring(with: $0.range(at: 1)))
        }
        func function(at location: Int) -> String {
            declarations.last { $0.location < location }?.name ?? "<file scope>"
        }
        return pattern.matches(in: code, range: whole).flatMap { found -> [AnchoredWait] in
            let site = SourceTree.Match(path: path, line: SourceTree.lineNumber(of: found.range.location, in: text),
                                        text: text.substring(with: found.range))
            let helper = function(at: found.range.location)
            guard !helper.hasPrefix("test") else { return [AnchoredWait(anchor: helper, match: site)] }
            let call = SourceTree.regex(#"(?<![\w.])(?<!func\s)(?:self\.)?"# + NSRegularExpression.escapedPattern(for: helper) + #"\s*\("#)
            let callers = call.matches(in: code, range: whole).map { function(at: $0.range.location) }
            guard !callers.isEmpty else { return [AnchoredWait(anchor: helper, match: site)] }
            return callers.map { AnchoredWait(anchor: $0, match: site) }
        }
    }

    private static let functionDeclaration = SourceTree.regex(#"\bfunc\s+([A-Za-z_]\w*)"#)

    /// The text from the shared part's first line up to its end marker; empty without both.
    static func sharedPart(of text: String) -> String {
        guard let start = text.range(of: sharedPartStart), let end = text.range(of: sharedPartEnd, range: start.upperBound..<text.endIndex)
        else { return "" }
        return String(text[start.lowerBound..<end.lowerBound])
    }

    /// A shared part's API: its section markers, its top-level constants, and each type, function and
    /// initializer that is not private, a function with its argument labels. The source-location
    /// parameters (`file:` and `line:` in XCTest, `sourceLocation:` in Swift Testing) are left out:
    /// only they may differ.
    static func api(of sharedPart: String) -> [String] {
        var api = sharedPart.split(separator: "\n").filter { $0.hasPrefix("// MARK: - ") }.map(String.init)
        let code = SourceLex.stripped(sharedPart)
        let text = code as NSString
        let whole = NSRange(location: 0, length: text.length)
        api += topLevelConstant.matches(in: code, range: whole).map { "let " + text.substring(with: $0.range(at: 1)) }
        for found in apiDeclaration.matches(in: code, range: whole) where found.range(at: 1).location == NSNotFound {
            let kind = text.substring(with: found.range(at: 2))
            let name = text.substring(with: found.range(at: 3))
            guard kind == "func" || kind == "init", let end = Range(found.range, in: code)?.upperBound,
                  let open = code[end...].firstIndex(of: "(") else {
                api.append("\(kind) \(name)")
                continue
            }
            let parameters = SourceTree.balanced(code, from: code.index(after: open), open: "(", close: ")")
            let labels = topLevelParts(of: parameters).compactMap { part -> String? in
                let label = String(part.trimmingCharacters(in: .whitespacesAndNewlines).prefix { !$0.isWhitespace && $0 != ":" })
                return label.isEmpty || ["file", "line", "sourceLocation"].contains(label) ? nil : label
            }
            api.append("\(kind) \(name)(\(labels.joined(separator: ",")))")
        }
        return api
    }

    private static let topLevelConstant = SourceTree.regex(#"^let\s+(\w+)"#, options: [.anchorsMatchLines])
    /// A type, function or initializer at the start of a line. Group 1 is a `private` or `fileprivate`
    /// modifier, group 2 the kind, group 3 the name.
    private static let apiDeclaration = SourceTree.regex(
        #"^[ \t]*(?:@\w+(?:\([^)\n]*\))?[ \t]+)*(?:(private|fileprivate)[ \t]+)?(?:final[ \t]+)?(func|init|class|struct|enum|actor)\b[ \t]*(\w*)"#,
        options: [.anchorsMatchLines]
    )

    /// `parameters` split at its top-level commas: commas inside parentheses, brackets or a generic
    /// clause (`Task<Value, Never>`) stay; the `>` of `->` closes nothing.
    private static func topLevelParts(of parameters: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var previous: Character = " "
        for character in parameters {
            switch character {
            case "(", "[", "<": depth += 1
            case ")", "]": depth -= 1
            case ">" where previous != "-": depth -= 1
            case "," where depth == 0:
                parts.append(current)
                current = ""
                previous = character
                continue
            default: break
            }
            current.append(character)
            previous = character
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(current) }
        return parts
    }
}
