import Foundation
import XCTest

/// The hard invariants the compiler cannot check, read from the source text. FROZEN: never weaken a
/// check here; a lower allow-list count or a tighter pattern is fine, a wider one needs the owner.
///   #1 Real music archives stay read-only: tool output is admitted only through `ToolOutputGuard`.
///   #3 Dev, test and E2E launches never touch the person's real `UserDefaults` or music folders.
///   #4 Helpers install only pinned builds; Sparkle is pinned exactly, stays inside AppUpdates, and a
///      bundle with an update key requires a signed feed.
///   #5 Zero warnings: every target builds with -warnings-as-errors and ci.sh fails on the rest.
/// Files are found by content and basename, never by a target path, so moving folders keeps the
/// checks; each walk has a floor so a move cannot turn a check into a check of nothing. An owner or
/// allowance named by basename must match exactly one file, so a second file of that name cannot
/// take it over.
final class InvariantGuardTests: XCTestCase {
    // MARK: #1 Real archives stay read-only

    func testOnlyToolOutputGuardUsesOutputWriteGuard() {
        let all = Repo.files("Sources", "swift", atLeast: 100)
        let policy = Self.outputWriteGuardOwners(in: all), entry = all.filter { $0.name == "ToolOutputGuard.swift" }
        XCTAssertEqual(policy.count, 1, "Invariant #1: expected exactly one file under Sources/ that declares `struct OutputWriteGuard`, found \(policy.map(\.path))")
        XCTAssertEqual(entry.count, 1, "Invariant #1: expected exactly one ToolOutputGuard.swift under Sources/, found \(entry.map(\.path))")
        let exempt = Set((policy.count == 1 ? policy : []).map(\.path) + (entry.count == 1 ? entry : []).map(\.path))
        let files = all.filter { !exempt.contains($0.path) && !Self.isCLICarveOut($0) }
        report(files.flatMap { Repo.hits(Self.outputWriteGuardUse, in: $0.text, path: $0.path) }, "#1",
               "uses OutputWriteGuard directly, so its protected roots can miss the Vault roots",
               fix: "admit tool output with ToolOutputGuard(settings:) or ToolOutputDestination.load(from:)")
    }

    /// The files that build a `ToolOutputGuard` themselves, by basename, each with its reason. A tool run
    /// never does: it calls `ToolOutputDestination.load(from:)`, so its folder and guard share one read.
    static let toolOutputGuardBuilders: [String: String] = [
        "ToolOutputDestination.swift": "the owner: pairs a run's folder with its guard",
        "SettingsView.swift": "the output picker checks a candidate folder before it is saved, not a run",
        "ProjectVaultRecoveryService.swift": "the recovery bundle export writes to a folder the person chose, not the output folder",
    ]

    func testToolRunsGetTheirGuardFromToolOutputDestination() {
        let files = Repo.files("Sources", "swift", atLeast: 100)
        let builds = files.flatMap { Repo.hits(Self.toolOutputGuardConstruction, in: $0.text, path: $0.path) }
        report(builds.filter { Self.toolOutputGuardBuilders[($0.path as NSString).lastPathComponent] == nil }, "#1",
               "builds its own ToolOutputGuard, so a tool run can pair its folder with a guard from another settings read",
               fix: "call ToolOutputDestination.load(from:); a check outside a run goes in toolOutputGuardBuilders with its reason")
        for name in Self.toolOutputGuardBuilders.keys.sorted() {
            let same = files.filter { $0.name == name }
            XCTAssertEqual(same.count, 1, "Invariant #1: the builder allowance for \(name) needs exactly one file with that name under Sources/, found \(same.map(\.path))")
            XCTAssertTrue(builds.contains { ($0.path as NSString).lastPathComponent == name },
                          "\(name) no longer builds a ToolOutputGuard: remove it from toolOutputGuardBuilders")
        }
        report(files.flatMap { Repo.hits(Self.toolOutputGuardFromDefaults, in: $0.text, path: $0.path) }, "#1",
               "builds a ToolOutputGuard from default or literal settings, which protect no music root",
               fix: "build it from settings loaded with `try settingsStore.loadSettings()`")
    }

    func testNoWriterPassesTheBrowseListOrNothingAsProtection() {
        let files = Repo.files("Sources", "swift", atLeast: 100).filter { !Self.isCLICarveOut($0) }
        report(files.flatMap { Repo.hits(Self.browseListAsProtection, in: $0.text, path: $0.path) }, "#1",
               "passes the browse list (or nothing) as write protection, which leaves Vault roots writable while Vault is off",
               fix: "pass writeProtectedRoots() or go through ToolOutputGuard(settings:)")
    }

    /// `try? …loadSettings()` turns unreadable settings into defaults, and a guard built from them protects
    /// nothing. The sites that stay, by file basename, each with its reason. Lower a count when a site goes.
    static let tryOptionalSettingsLoadAllowed: [String: Int] = [
        "LiveProjectVaultRuntime+Recovery.swift": 1, // fails closed: unreadable settings skip launch recovery
        "AppSettingsObserver.swift": 1, // the display mirror itself; writes load with `try`
        "HubFirstLaunchSetupPolicy.swift": 1, // a damaged blob belongs to a returning user: no Set Up sheet
        "ArchiveBrowserViewModel+ProjectVault.swift": 2, // probe while the repair notice explains; card context
        "ArchiveLibraryModel.swift": 2, // first-run probe; access-failure check after a retry
        "ArchiveCatalogCoordinator.swift": 1, // exclusions only hide folders from a read-only scan
    ]

    func testNoNewTryOptionalSettingsLoads() {
        let all = Repo.files("Sources", "swift", atLeast: 100)
        for name in Self.notExactlyOne(Self.tryOptionalSettingsLoadAllowed.keys.sorted(), in: all) {
            XCTFail("Invariant #1: the `try?` allowance for \(name) needs exactly one file with that name under Sources/, found \(all.filter { $0.name == name }.map(\.path)). Fix: rename the new file; an allowance never covers two files")
        }
        let files = all.filter { !Self.isCLICarveOut($0) }
        let sites = Dictionary(grouping: files.flatMap { Repo.hits(Self.tryOptionalSettingsLoad, in: $0.text, path: $0.path) }) {
            ($0.path as NSString).lastPathComponent
        }
        for name in Set(sites.keys).union(Self.tryOptionalSettingsLoadAllowed.keys).sorted() {
            let count = sites[name]?.count ?? 0, allowed = Self.tryOptionalSettingsLoadAllowed[name] ?? 0
            XCTAssertLessThanOrEqual(count, allowed, "Invariant #1: \(name) has \(count) `try? …loadSettings()` (allowed \(allowed)): "
                + "\(sites[name] ?? []). Fix: load with `try` and refuse the write when it throws; display code reads ToolContext.appSettings")
            XCTAssertGreaterThanOrEqual(count, allowed, "\(name) has \(count) `try? …loadSettings()`, below its allowance \(allowed): lower it")
        }
    }

    // MARK: #3 Dev, test and E2E launches stay isolated

    func testOnlyTheCompositionRootReadsRealUserDefaults() {
        let owners: Set<String> = ["AppComposition.swift", "NikoMusicHubApp.swift"]
        let all = Repo.files("Sources", "swift", atLeast: 100) + Repo.files("Tests", "swift", atLeast: 50)
        for name in owners.sorted() {
            XCTAssertEqual(all.filter { $0.name == name }.count, 1, "Invariant #3: expected exactly one \(name) under Sources/ and Tests/, found \(all.filter { $0.name == name }.map(\.path))")
        }
        report(all.filter { !owners.contains($0.name) }.flatMap { Repo.hits(Self.realDefaults, in: $0.code, path: $0.path) }, "#3",
               "reaches the person's real UserDefaults; tests and harnesses that did wrote into the real app's preferences",
               fix: "take a UserDefaults or PreferenceStore parameter; tests use InMemoryPreferenceStore or UserDefaults(suiteName:)")
    }

    /// Scripts that may launch the app through LaunchServices, by basename, each with its reason. Every
    /// other script under script/ that launches the app runs the isolated binary directly, with a suite.
    /// install-local.sh and verify-installed-release.sh launch nothing today, so they need no entry.
    static let launchServicesScripts: [String: String] = [ // dev.sh check (updated with T2-2)
        "dev.sh": "the person's own dev run (`dev.sh run` runs build_and_run.sh); `dev.sh check` runs the strict smoke",
        "build_and_run.sh": "the person's own dev run of the real app; --verify-isolated opens the isolated copy",
        "capture_window_proof.sh": "`dev.sh proof`: screenshots the person's own dev run",
        "ui_review_tabs.sh": "exports a suite before each capture, so nmh_open_app opens the isolated copy",
        "app.sh": "script/bakeoff: opens the nmh_prepare_isolated_app copy with --env NIKO_MUSIC_HUB_SETTINGS_SUITE",
        "app_lifecycle.sh": "defines nmh_open_app, which opens the isolated copy whenever a suite is set",
    ]

    func testScriptsLaunchTheAppOnlyInAnIsolatedSuite() {
        let scripts = Repo.files("script", "sh", atLeast: 5)
        for name in Self.launchServicesScripts.keys.sorted() {
            let same = scripts.filter { $0.name == name }
            XCTAssertEqual(same.count, 1, "Invariant #3: the LaunchServices exemption for \(name) needs exactly one script with that name, found \(same.map(\.path))")
            XCTAssertTrue(same.allSatisfy { Self.launchesTheApp($0.text) }, "\(name) is exempt from the isolated-launch check but launches nothing: remove its exemption")
        }
        let checked = scripts.filter { Self.launchServicesScripts[$0.name] == nil }
        XCTAssertTrue(checked.contains { $0.name == "e2e_user_smoke.sh" && !Self.directLaunches(in: $0.text).isEmpty },
                      "The script walk found no direct app launch in e2e_user_smoke.sh")
        for script in checked {
            for problem in Self.scriptLaunchProblems(script.text) {
                XCTFail("Invariant #3: \(script.path) \(problem). Fix: run nmh_prepare_isolated_app \"$SUITE\", then launch \"$NMH_ISOLATED_APP_BINARY\" directly with NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$SUITE\" and keep its PID")
            }
        }
    }

    func testE2ESmokeLaunchesTheExactIsolatedBinaryAndProvesTheRealPreferencesUnchanged() {
        for problem in Self.smokeIsolationProblems(Repo.read("script/e2e_user_smoke.sh")) {
            XCTFail("Invariant #3: script/e2e_user_smoke.sh \(problem). Fix: launch the isolated binary directly by PID with its own suite and compare the production preferences digest before and after")
        }
    }

    func testDeveloperCheckRunsTheStrictSmoke() { // dev.sh check (updated with T2-2)
        XCTAssertFalse(Repo.hits(#"NMH_STRICT_UI_E2E=1\s+\./script/e2e_user_smoke\.sh"#, in: Repo.shellCode(Repo.read("script/dev.sh"))).isEmpty,
                       "script/dev.sh check no longer runs `NMH_STRICT_UI_E2E=1 ./script/e2e_user_smoke.sh`; a green check must not skip the isolated UI smoke")
    }

    // MARK: #4 Pinned helpers and verified updates

    func testHelperDownloadsUseNoMovingLink() {
        let files = Repo.files("Sources", "swift", atLeast: 100).filter { $0.path.split(separator: "/").contains("HelperTools") }
        XCTAssertGreaterThanOrEqual(files.count, 5, "The walk found \(files.count) Swift files in a HelperTools folder, expected at least 5")
        report(files.flatMap { Repo.hits(Self.movingLink, in: $0.text, path: $0.path) }, "#4",
               "downloads a helper through a moving link, which installs whatever the host serves today",
               fix: "pin the exact build with script/update-helper-pins.py (it writes HelperToolPins.release)")
    }

    /// Out of scope, on purpose: reaching Sparkle at run time through `canImport(Sparkle)` and
    /// `NSClassFromString("SPU…")`. The checks cover the manifest and every static `import`.
    func testSparkleIsPinnedExactlyAndOnlyAppUpdatesUsesIt() {
        let manifest = Repo.read("Package.swift")
        for problem in Self.sparklePinProblems(manifest) + Self.sparkleLinkProblems(manifest) {
            XCTFail("Invariant #4: Package.swift \(problem). Fix: one `.package(url: \"https://github.com/sparkle-project/Sparkle\", exact: \"x.y.z\")` in Package(dependencies:), linked only by AppUpdates; the appcast signature contract depends on that exact build")
        }
        let files = Repo.files("Sources", "swift", atLeast: 100)
        let (inside, outside) = (files.filter { Self.isAppUpdates($0) }, files.filter { !Self.isAppUpdates($0) })
        XCTAssertGreaterThanOrEqual(inside.filter { !Repo.hits(Self.sparkleImport, in: $0.code).isEmpty }.count, 1,
                                    "No file in an AppUpdates folder imports Sparkle: the walk is looking in the wrong place")
        report(outside.flatMap { Repo.hits(Self.sparkleImport, in: $0.code, path: $0.path) }, "#4", "imports Sparkle outside AppUpdates",
               fix: "go through the AppUpdates module")
    }

    func testABundleWithAnUpdateKeyRequiresASignedFeedAndNoKeyTurnsUpdatesOff() {
        let files = Repo.files("script", "sh", atLeast: 5) + Repo.files("script", "py", atLeast: 1) + Repo.files("Sources", "swift", atLeast: 100)
        let emitters = files.filter { $0.text.contains("<key>SUPublicEDKey</key>") }
        XCTAssertEqual(emitters.count, 1, "Invariant #4: expected exactly one file under script/ or Sources/ that writes <key>SUPublicEDKey</key> into the bundle's Info.plist, found \(emitters.map(\.path))")
        for emitter in emitters {
            for problem in Self.updateKeyProblems(emitter.text) {
                XCTFail("Invariant #4: \(emitter.path) \(problem). Fix: write SUVerifyUpdateBeforeExtraction and SURequireSignedFeed as <true/> beside SUPublicEDKey, and leave the keys out (updates disabled) when SPARKLE_PUBLIC_ED_KEY is empty")
            }
        }
    }

    // MARK: #5 Zero warnings

    func testEveryTargetBuildsWithWarningsAsErrors() {
        let manifest = Repo.read("Package.swift")
        for problem in Self.strictSettingsProblems(manifest) {
            XCTFail("Invariant #5: Package.swift \(problem). Fix: `let strictSwiftSettings: [SwiftSetting] = [.unsafeFlags([\"-warnings-as-errors\"])]`, for every configuration")
        }
        let (calls, targets) = Self.targets(in: manifest)
        XCTAssertGreaterThanOrEqual(targets.count, 4, "The Package.swift target walk found \(targets.count) targets, expected at least 4")
        XCTAssertEqual(targets.count, calls, "Invariant #5: Package.swift has \(calls) target calls but \(targets.count) with a literal `name: \"…\"`, so the check cannot see the rest. Fix: give every target a literal name")
        for target in targets where Repo.hits(#"\bswiftSettings\s*:\s*strictSwiftSettings\s*[,)]"#, in: target.code).isEmpty {
            XCTFail("Invariant #5: Package.swift:\(target.line) target \(target.name) lacks `swiftSettings: strictSwiftSettings`, so its warnings pass. Fix: add it")
        }
    }

    func testCIFailsOnAnyWarningInACleanBuild() {
        for problem in Self.ciWarningGateProblems(Repo.read("script/ci.sh")) {
            XCTFail("Invariant #5: script/ci.sh \(problem). -warnings-as-errors cannot promote warnings Swift downgraded itself; only a clean build's log shows them. Fix: build into a fresh `mktemp -d` scratch path, grep its log for `warning: ` into a variable, and `exit 1` inside `if [[ -n \"$WARNINGS\" ]]; then … fi`")
        }
    }

    // MARK: Swift detectors

    static let outputWriteGuardUse = #"\bOutputWriteGuard\b"#
    static let outputWriteGuardDeclaration = #"\bstruct\s+OutputWriteGuard\b(?![A-Za-z0-9_])"#
    static let toolOutputGuardConstruction = #"\bToolOutputGuard\s*(?:\.init\s*)?\("#
    static let toolOutputGuardFromDefaults =
        #"\bToolOutputGuard\s*(?:\.init\s*)?\(\s*settings\s*:\s*(?:\.default\b|\.init\s*\(|AppSettings\s*(?:\.init\s*)?\(|AppSettings\s*\.\s*default\b)"#
    static let browseListAsProtection =
        #"\b(?:archiveRoots|protectedRoots)\s*:\s*(?:try\s+)?(?:(?:[A-Za-z_][\w.]*\.)?roots\b(?:\(\))?|\[\]|[A-Za-z_][\w.]*\.(?:archiveRoots|effectiveScanRoots)\b)"#
    static let tryOptionalSettingsLoad = #"\btry\?\s*[A-Za-z_][\w.?]*\.loadSettings\(\)"#
    static let realDefaults = #"\bUserDefaults\s*\.\s*standard\b|\bUserDefaults\s*=\s*\.standard\b"#
    static let movingLink = #"https://[^"\s]*(?:latest/download|redirect/latest)[^"\s]*"#
    /// Attributes (`@testable`, `@_implementationOnly`, `@preconcurrency`, `@_spi(X)`) and access
    /// modifiers may stand before `import`.
    static let sparkleImport = #"^\s*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private|open)\s+)?(?:@\w+(?:\([^)\n]*\))?\s+)*import\s+(?:(?:struct|class|enum|protocol|typealias|func|var|let)\s+)?Sparkle\b"#
    static let targetFactory = #"\.(?:target|executableTarget|testTarget|macro|plugin|systemLibrary|binaryTarget)\s*\("#

    static func isCLICarveOut(_ file: SourceFile) -> Bool {
        file.path.split(separator: "/").contains("NikoMusicHubCLI") // CLI carve-out (removed with T1-5)
    }

    static func isAppUpdates(_ file: SourceFile) -> Bool { file.path.split(separator: "/").contains("AppUpdates") }

    /// The basenames among `names` that do not match exactly one file.
    static func notExactlyOne(_ names: [String], in files: [SourceFile]) -> [String] {
        names.filter { name in files.filter { $0.name == name }.count != 1 }
    }

    /// The files that declare the policy type itself (not a type whose name only starts with it).
    static func outputWriteGuardOwners(in files: [SourceFile]) -> [SourceFile] {
        files.filter { !Repo.hits(outputWriteGuardDeclaration, in: $0.code).isEmpty }
    }

    // MARK: Package.swift detectors

    /// A manifest with comments removed. `code` keeps string contents; `blank` turns them into spaces at the
    /// same offsets, so brackets and calls are found in `blank` and read in `code`.
    struct Manifest {
        let code: String
        let blank: String
        let units: [UInt16]

        init(_ source: String) {
            code = Repo.swiftCode(source)
            blank = Repo.swiftCode(source, blankingStrings: true)
            units = Array(blank.utf16)
        }

        func text(_ range: NSRange) -> String { (code as NSString).substring(with: range) }

        /// The bracket at `open` through the one that closes it.
        func span(from open: Int) -> NSRange? {
            var depth = 0
            for k in open..<units.count {
                switch units[k] {
                case 40, 91, 123: depth += 1 // ( [ {
                case 41, 93, 125: // ) ] }
                    depth -= 1
                    if depth == 0 { return NSRange(location: open, length: k - open + 1) }
                default: break
                }
            }
            return nil
        }

        /// Brackets opened and not closed in `start..<end`.
        func depth(from start: Int, to end: Int) -> Int {
            units[start..<end].reduce(0) { depth, unit in
                [40, 91, 123].contains(unit) ? depth + 1 : [41, 93, 125].contains(unit) ? depth - 1 : depth
            }
        }

        /// The `label: [ … ]` array passed directly to the one `Package(` call.
        func packageArray(_ label: String) -> NSRange? {
            let calls = Repo.hits(#"\bPackage\s*\("#, in: blank)
            guard calls.count == 1, let call = calls.first, let arguments = span(from: call.offset + call.length - 1) else { return nil }
            let labels = Repo.hits(#"\b\#(label)\s*:\s*\["#, in: blank).filter {
                NSLocationInRange($0.offset, arguments) && depth(from: arguments.location, to: $0.offset) == 1
            }
            guard labels.count == 1, let found = labels.first else { return nil }
            return span(from: found.offset + found.length - 1)
        }

        /// The calls matching `pattern` (ending in its open parenthesis) that sit directly in `array`.
        func entries(_ pattern: String, in array: NSRange) -> [String] {
            Repo.hits(pattern, in: blank).filter { NSLocationInRange($0.offset, array) && depth(from: array.location, to: $0.offset) == 1 }
                .compactMap { hit in span(from: hit.offset + hit.length - 1).map { text(NSRange(location: hit.offset, length: NSMaxRange($0) - hit.offset)) } }
        }
    }

    /// Every target factory call, and the ones with a literal name: each runs to the next call.
    static func targets(in source: String) -> (calls: Int, named: [(name: String, line: Int, code: String, blank: String)]) {
        let manifest = Manifest(source)
        let starts = Repo.hits(targetFactory, in: manifest.blank)
        let length = (manifest.code as NSString).length
        let named = starts.enumerated().compactMap { index, start -> (name: String, line: Int, code: String, blank: String)? in
            let end = index + 1 < starts.count ? starts[index + 1].offset : length
            let range = NSRange(location: start.offset, length: end - start.offset)
            let code = manifest.text(range)
            guard let name = Repo.groups(#"\A\.\w+\s*\(\s*name:\s*"([^"]+)""#, in: code).first?[1] else { return nil }
            return (name, start.line, code, (manifest.blank as NSString).substring(with: range))
        }
        return (starts.count, named)
    }

    static func strictSettingsProblems(_ source: String) -> [String] {
        let manifest = Manifest(source)
        let definitions = Repo.hits(#"\blet\s+strictSwiftSettings\b[^=\n]*=\s*\["#, in: manifest.blank)
        guard definitions.count == 1, let definition = definitions.first,
              let array = manifest.span(from: definition.offset + definition.length - 1) else {
            return ["does not define `let strictSwiftSettings = [ … ]` exactly once"]
        }
        let body = manifest.text(array)
        var problems: [String] = []
        if Repo.hits(#"\.unsafeFlags\(\s*\[[^\]]*"-warnings-as-errors"[^\]]*\]\s*\)"#, in: body).isEmpty {
            problems.append("no longer defines strictSwiftSettings with an unconditional `.unsafeFlags([\"-warnings-as-errors\"])`")
        }
        if !Repo.hits(#"\.when\s*\("#, in: body).isEmpty {
            problems.append("limits strictSwiftSettings with `.when(…)`, so some builds let warnings pass")
        }
        return problems
    }

    static func sparklePinProblems(_ source: String) -> [String] {
        let manifest = Manifest(source)
        guard let dependencies = manifest.packageArray("dependencies") else {
            return ["has no single `dependencies: [ … ]` argument in its one `Package(` call"]
        }
        let sparkle = manifest.entries(#"\.package\s*\("#, in: dependencies).filter { $0.contains("Sparkle") }
        guard sparkle.count == 1, let entry = sparkle.first else {
            return ["declares \(sparkle.count) Sparkle packages in Package(dependencies:), expected exactly one"]
        }
        let exact = #"\A\.package\(\s*url:\s*"https://github\.com/sparkle-project/Sparkle(?:\.git)?"\s*,\s*exact:\s*"\d+\.\d+\.\d+"\s*\)\z"#
        return Repo.hits(exact, in: entry).isEmpty ? ["no longer pins Sparkle with `exact:` (found `\(entry)`)"] : []
    }

    /// Exactly one target links Sparkle, and while a target is named AppUpdates, it is that one.
    static func sparkleLinkProblems(_ source: String) -> [String] {
        let targets = targets(in: source).named
        let linking = targets.filter { $0.code.contains(#""Sparkle""#) }.map(\.name)
        if linking.count != 1 { return ["has \(linking.count) targets that link Sparkle (\(linking)), expected exactly one"] }
        if targets.contains(where: { $0.name == "AppUpdates" }) && linking != ["AppUpdates"] {
            return ["target \(linking[0]) links Sparkle instead of AppUpdates"]
        }
        return []
    }

    // MARK: Shell detectors

    /// A command position in a shell line: its start, after `;`, `&`, `|`, `(`, or a keyword; then wrappers
    /// and `NAME=value` prefixes.
    static let command = #"(?:^|[;&|(]|\b(?:then|do|else|if|while|until)\b)\s*(?:(?:exec|env|nohup|command|time|sudo|xargs)\s+|[A-Za-z_]\w*=(?:"[^"]*"|'[^']*'|[^\s"'(]\S*)?\s+)*"#
    /// A command that runs a `…BINARY` variable: group 1 the variable, group 2 a `:-fallback`.
    static let binaryLaunch = command + #""\$\{?([A-Z_]*BINARY)(:-[^}"]*)?\}?"(?=[\s;)&|]|$)"#
    static let launchServicesLaunch: [(pattern: String, what: String)] = [
        (command + #"(?:/usr/bin/)?open\s"#, "runs `open`, which hands the launch to LaunchServices"),
        (#"\bnmh_open_app\b(?!\s*\(\))"#, "calls nmh_open_app, which launches through LaunchServices"),
        (command + #"(?:bash\s+|sh\s+)?["']?(?:\./|\$\{?\w+\}?/)(?:[\w.-]+/)*(?:build_and_run|capture_window_proof|ui_review_tabs|dev|bakeoff/app)\.sh\b"#,
         "runs a script that launches through LaunchServices"),
        (#"(?i)tell\s+application\s+(?:id\s+)?\\?["'](?:niko ?music ?hub|[\w.-]*nikomusichub)"#, "drives the app through AppleScript, which launches it through LaunchServices"),
    ]

    struct Launch {
        let index: Int // in the logical lines
        let line: Int
        let text: String
        let variable: String
        let hasFallback: Bool
    }

    static func directLaunches(in shell: String) -> [Launch] {
        Repo.logicalLines(shell).enumerated().compactMap { index, entry in
            guard let groups = Repo.groups(binaryLaunch, in: entry.text).first else { return nil }
            return Launch(index: index, line: entry.line, text: entry.text, variable: groups[1] ?? "", hasFallback: groups[2] != nil)
        }
    }

    static func launchesTheApp(_ shell: String) -> Bool {
        !directLaunches(in: shell).isEmpty || launchServicesLaunch.contains { !Repo.hits($0.pattern, in: shell).isEmpty }
    }

    /// `NAME=value` with a non-empty expansion as the value: `"$SUITE"`, `"${SUITE}"` or `$SUITE`.
    static func isExpansion(_ value: String?) -> Bool {
        value.map { !Repo.hits(#"\A(?:"\$\{?\w+\}?"|\$\{?\w+\}?)\z"#, in: $0).isEmpty } ?? false
    }

    static let assignedValue = #"=("[^"]*"|'[^']*'|[^\s;'"]*)"#

    /// The suite a launch runs with: on its own line, else from an `export` in the 8 lines before it.
    static func suite(of launch: Launch, in lines: [(line: Int, text: String)]) -> String? {
        if let value = Repo.groups(#"(?:^|[\s;(])(?:export\s+)?NIKO_MUSIC_HUB_SETTINGS_SUITE"# + assignedValue, in: launch.text).last?[1] { return value }
        for j in stride(from: launch.index - 1, through: max(0, launch.index - 8), by: -1) {
            if !Repo.hits(#"\bunset\s+[^;\n]*\bNIKO_MUSIC_HUB_SETTINGS_SUITE\b"#, in: lines[j].text).isEmpty { return nil }
            if let value = Repo.groups(#"(?:^|[\s;(])export\s+NIKO_MUSIC_HUB_SETTINGS_SUITE"# + assignedValue, in: lines[j].text).last?[1] { return value }
        }
        return nil
    }

    /// The launched variable is `$NMH_ISOLATED_APP_BINARY`, or was last set to exactly that.
    static func launchesIsolatedBinary(_ launch: Launch, in lines: [(line: Int, text: String)]) -> Bool {
        if launch.hasFallback { return false }
        if launch.variable == "NMH_ISOLATED_APP_BINARY" { return true }
        let assignment = #"(?:^|[\s;&|(])(?:(?:local|export|readonly|declare(?:\s+-\w+)*)\s+)?\#(launch.variable)"# + assignedValue
        for j in stride(from: launch.index - 1, through: 0, by: -1) {
            if let value = Repo.groups(assignment, in: lines[j].text).last?[1] {
                return !Repo.hits(#"\A"\$\{?NMH_ISOLATED_APP_BINARY\}?"\z"#, in: value).isEmpty
            }
        }
        return false
    }

    /// The one launch that may run the canonical binary: the probe that proves it refuses an
    /// isolated-suite launch, whose status the next line compares with 78.
    static func isRefusalProbe(_ launch: Launch, in lines: [(line: Int, text: String)]) -> Bool {
        guard let status = Repo.groups(#"\|\|\s*(\w+)=\$\?\s*$"#, in: launch.text).first?[1], launch.index + 1 < lines.count else { return false }
        return !Repo.hits(#"\[\[\s*"\$\{?\#(status)\}?"\s*(?:==|-eq)\s*78\s*\]\]"#, in: lines[launch.index + 1].text).isEmpty
    }

    static func unisolatedLaunches(in shell: String) -> [(line: Int, text: String, why: String)] {
        let lines = Repo.logicalLines(shell)
        return directLaunches(in: shell).compactMap { launch in
            var why: [String] = []
            if !isExpansion(suite(of: launch, in: lines)) { why.append("without a non-empty NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$SUITE\"") }
            if !launchesIsolatedBinary(launch, in: lines) && !isRefusalProbe(launch, in: lines) {
                why.append("from $\(launch.variable), which is not last set to \"$NMH_ISOLATED_APP_BINARY\"")
            }
            return why.isEmpty ? nil : (launch.line, launch.text, why.joined(separator: " and "))
        }
    }

    /// Problems of a script that is not exempt: any LaunchServices launch, and any direct launch that is
    /// not the isolated binary with a suite.
    static func scriptLaunchProblems(_ shell: String) -> [String] {
        var problems = launchServicesLaunch.flatMap { launch in Repo.hits(launch.pattern, in: shell).map { "line \($0.line) \(launch.what): `\($0.text)`" } }
        problems += unisolatedLaunches(in: shell).map { "line \($0.line) launches the app \($0.why): `\($0.text)`" }
        if !directLaunches(in: shell).isEmpty && Repo.hits(#"\bnmh_prepare_isolated_app\s+\S"#, in: shell).isEmpty {
            problems.append("launches the app but never prepares an isolated copy (nmh_prepare_isolated_app)")
        }
        return problems
    }

    static func smokeIsolationProblems(_ raw: String) -> [String] {
        let s = Repo.shellCode(raw), lines = Repo.logicalLines(s)
        var problems: [String] = []
        func need(_ pattern: String, _ problem: String) { if Repo.hits(pattern, in: s).isEmpty { problems.append(problem) } }
        if directLaunches(in: s).isEmpty { problems.append("launches the app binary nowhere (the walk lost the launch)") }
        problems += unisolatedLaunches(in: s).map { "line \($0.line) launches the app \($0.why): `\($0.text)`" }
        need(#"nmh_prepare_isolated_app\s+"\$\w+""#, "prepares no isolated app copy (nmh_prepare_isolated_app \"$SUITE\")")
        need(#"APP_BINARY="\$\{?NMH_ISOLATED_APP_BINARY\}?""#, "does not switch APP_BINARY to the isolated copy")
        let binary = #""\$\{?(?:APP_BINARY|NMH_ISOLATED_APP_BINARY)\}?""#
        let pids = Repo.captures(binary + #"[^\n]*&[ \t]*\n[ \t]*(\w+)=\$!"#, in: s)
        if pids.isEmpty { problems.append("keeps no PID of a background launch (`\"$APP_BINARY\" … &` then `PID=$!`)") }
        if !pids.contains(where: { !Repo.hits(#"--pid\s+"\$\{?\#($0)\}?""#, in: s).isEmpty }) { problems.append("drives no process by its kept PID (--pid)") }
        need(#"--binary-path\s+"# + binary, "does not bind the UI probe to the exact binary (--binary-path)")
        for (pattern, what) in [(#"(?:^|[\s;&|(])(?:/usr/bin/)?open\s+(?:-\w|"|\$)"#, "launches through open/LaunchServices"),
                                (#"\bnmh_open_app\b|build_and_run\.sh"#, "launches through LaunchServices"),
                                (#"\bpgrep\b"#, "picks a process by name, which can be the person's own app"),
                                (#"\bexport\s+HOME="#, "overrides $HOME, which isolates nothing"),
                                (#"\bscreencapture\b"#, "captures the whole desktop instead of the isolated window")] {
            problems += Repo.hits(pattern, in: s).map { "line \($0.line) \(what): `\($0.text)`" }
        }
        need(#"real_preferences_digest\(\)\s*\{[\s\S]*?/usr/bin/defaults"?,?\s*"?export\b"#, "no longer digests the whole production preferences domain (defaults export)")
        need(#"production_preferences_unchanged=true"#, "no longer reports production_preferences_unchanged=true")
        let comparisons = Repo.captures(#"(\w+)="\$\(real_preferences_digest\)""#, in: s).map {
            #""\$\(real_preferences_digest\)"\s*!=\s*"\$\{?\#($0)\}?"\s*\]\]"#
        }
        let compared = lines.indices.filter { i in comparisons.contains { !Repo.hits($0, in: lines[i].text).isEmpty } }
        let exits = compared.compactMap { i in comparisons.lazy.compactMap { exitingBranch(lines, i, condition: $0) }.first }
        let markers = lines.indices.filter { lines[$0].text.contains("production_preferences_unchanged=true") }
        if compared.isEmpty {
            problems.append("does not compare the production preferences digest after the launches with the one before")
        } else if exits.isEmpty {
            problems.append("does not `exit` non-zero inside the branch where the production preferences digest changed")
        } else if let first = exits.min(), !markers.allSatisfy({ $0 > first }) {
            problems.append("reports production_preferences_unchanged=true before the digest-mismatch exit")
        }
        if Repo.hits(#"\bnmh_stop_app true\b"#, in: s).count < 2 { problems.append("no longer force-stops an old app before the launch and the isolated app at cleanup") }
        need(#"\bnmh_forget_settings_suite\s+"\$\w+""#, "no longer removes its isolated settings suite")
        return problems
    }

    /// A `swift build` at a command position (an `echo "… swift build …"` is not one).
    static let swiftBuild = #"(?:^|[;&|(]|\b(?:then|do|else|if)\b)\s*(?:(?:exec|time|command|xcrun|env)\s+|[A-Za-z_]\w*=\S*\s+)*swift\s+build\b"#

    /// Every `swift build` in ci.sh must be a clean, warning-gated build: one ungated build is enough
    /// for a warning to ship, and a mode that skips the gate must not exist.
    static func ciWarningGateProblems(_ raw: String) -> [String] {
        let lines = Repo.logicalLines(Repo.shellCode(raw))
        let builds = lines.indices.filter { !Repo.hits(swiftBuild, in: lines[$0].text).isEmpty }
        if builds.isEmpty { return ["runs no clean `swift build --build-tests --scratch-path <fresh dir>`"] }
        return builds.flatMap { build in warningGateProblems(lines, build).map { "line \(lines[build].line): \($0)" } }
    }

    static func warningGateProblems(_ lines: [(line: Int, text: String)], _ b: Int) -> [String] {
        let build = lines[b].text
        guard build.contains("--build-tests"), build.contains("--scratch-path") else {
            return ["`swift build` is not a clean `--build-tests --scratch-path <fresh dir>` build"]
        }
        var problems: [String] = []
        if let scratch = Repo.groups(#"--scratch-path[=\s]\s*"?\$\{?(\w+)\}?"?(?=[\s;|&)]|$)"#, in: build).first?[1] {
            let fresh = #"(?:^|[\s;(])(?:local\s+|export\s+)?\#(scratch)="?\$\(\s*mktemp\s+(?:-\S+\s+)*-\w*d"#
            if !lines[..<b].contains(where: { !Repo.hits(fresh, in: $0.text).isEmpty }) {
                problems.append("builds into $\(scratch), which is not set to a fresh `$(mktemp -d …)` directory first")
            }
        } else {
            problems.append("builds into a literal --scratch-path, which keeps an earlier build that prints no warnings for unchanged files")
        }
        guard let log = Repo.groups(#"(?:\btee\s+(?:-a\s+)?|[^&\d]>\s*)"?\$\{?(\w+)\}?"#, in: build).first?[1] else {
            return problems + ["does not write the clean build's output to a log"]
        }
        let collected = lines.indices.filter { $0 > b }.lazy.compactMap { j -> (index: Int, name: String)? in
            let text = lines[j].text
            guard !Repo.hits(#"\$\{?\#(log)\}?\b"#, in: text).isEmpty,
                  let flags = Repo.groups(#"\bgrep\s+((?:-[A-Za-z]+\s+)*)(?:-e\s+)?['"]warning: "#, in: text).first,
                  (flags[1] ?? "").range(of: "[qcvlL]", options: .regularExpression) == nil,
                  let name = Repo.groups(#"^\s*(?:local\s+)?(\w+)="?\$\("#, in: text).first?[1] else { return nil }
            return (j, name)
        }.first
        guard let warnings = collected else { return problems + ["does not collect the `grep 'warning: '` lines of $\(log) into a variable"] }
        let test = #"\[\[\s*(?:-n\s+"\$\{?\#(warnings.name)\}?"|"\$\{?\#(warnings.name)\}?"(?:\s*!=\s*"")?)\s*\]\]"#
        guard let tested = lines.indices.first(where: { $0 > warnings.index && !Repo.hits(test, in: lines[$0].text).isEmpty }) else {
            return problems + ["never tests $\(warnings.name) with `[[ -n \"$\(warnings.name)\" ]]`, so warnings pass"]
        }
        if exitingBranch(lines, tested, condition: test) == nil {
            problems.append("does not `exit` non-zero inside the `[[ -n \"$\(warnings.name)\" ]]` branch")
        }
        return problems
    }

    /// The part `condition` on logical line `i` guards: the tail of `[[ … ]] && …` up to any `||`, or the
    /// `then` part of `if [[ … ]]; then … fi` (up to its `else`/`elif`), with the index of its last line.
    static func guardedBranch(_ lines: [(line: Int, text: String)], _ i: Int, condition: String) -> (body: String, end: Int)? {
        let text = lines[i].text as NSString
        guard let hit = Repo.hits(condition, in: lines[i].text).first,
              Repo.hits(#"!\s*(?:\[\[?\s*)?\z"#, in: text.substring(to: hit.offset)).isEmpty else { return nil }
        let rest = text.substring(from: hit.offset + hit.length)
        if let tail = Repo.groups(#"\A\s*&&\s*((?:(?!\|\|).)*)"#, in: rest).first?[1] { return (tail, i) }
        guard !Repo.hits(#"\A\s*if\s"#, in: lines[i].text).isEmpty, !Repo.hits(#"\A\s*;?\s*then\b"#, in: rest).isEmpty else { return nil }
        let region = (["if " + rest] + lines[(i + 1)...].map(\.text)).joined(separator: "\n") as NSString
        var depth = 0, thenStart = 0, thenEnd: Int? = nil
        for token in Repo.hits(#"\b(?:elif|else|then|if|fi)\b"#, in: Repo.maskingQuotes(region as String)) {
            switch token.text {
            case "if": depth += 1
            case "then": if depth == 1 && thenStart == 0 { thenStart = token.offset + token.length }
            case "elif", "else": if depth == 1 && thenEnd == nil { thenEnd = token.offset }
            default:
                depth -= 1
                guard depth == 0 else { continue }
                let end = thenEnd ?? token.offset
                let body = region.substring(with: NSRange(location: thenStart, length: max(0, end - thenStart)))
                return (body, i + region.substring(to: token.offset).components(separatedBy: "\n").count - 1)
            }
        }
        return nil
    }

    /// The last line of the branch `condition` guards when that branch exits non-zero.
    static func exitingBranch(_ lines: [(line: Int, text: String)], _ i: Int, condition: String) -> Int? {
        guard let branch = guardedBranch(lines, i, condition: condition),
              !Repo.hits(#"\bexit\s+[1-9]"#, in: Repo.maskingQuotes(branch.body)).isEmpty else { return nil }
        return branch.end
    }

    /// The Info.plist emitter: the heredoc with SUPublicEDKey also requires a signed feed, and an empty
    /// key leaves the function (updates disabled) before that heredoc.
    static func updateKeyProblems(_ shell: String) -> [String] {
        let heredoc = #"<<-?\s*['"]?(\w+)['"]?[^\n]*\n([\s\S]*?)\n\s*\1\s*$"#
        let docs = Repo.hits(heredoc, in: shell).filter { $0.text.contains("<key>SUPublicEDKey</key>") }
        guard docs.count == 1, let doc = docs.first, let body = Repo.groups(heredoc, in: doc.text).first?[2] else {
            return ["does not write SUPublicEDKey in exactly one heredoc"]
        }
        var problems = ["SUFeedURL", "SUEnableAutomaticChecks", "SUScheduledCheckInterval"].filter { !body.contains("<key>\($0)</key>") }
            .map { "omits <key>\($0)</key> beside SUPublicEDKey" }
        for key in ["SUVerifyUpdateBeforeExtraction", "SURequireSignedFeed"] where Repo.hits(#"<key>\#(key)</key>\s*<true\s*/>"#, in: body).isEmpty {
            problems.append("does not set <key>\(key)</key> to <true/> beside SUPublicEDKey, so Sparkle can accept an unsigned appcast")
        }
        guard let key = Repo.groups(#"<key>SUPublicEDKey</key>\s*<string>\$\{?(\w+)\}?</string>"#, in: body).first?[1] else {
            return problems + ["does not write SUPublicEDKey from a variable"]
        }
        let before = Repo.logicalLines((shell as NSString).substring(to: doc.offset))
        let empty = #"\[\[\s*-z\s+"\$\{?\#(key)\}?"\s*\]\]"#
        let disables = before.indices.contains { i in
            guard let branch = guardedBranch(before, i, condition: empty) else { return false }
            return branch.body.range(of: #"disabled[^"\n]*SPARKLE_PUBLIC_ED_KEY"#, options: .regularExpression) != nil
                && !Repo.hits(#"\b(?:return|exit)\b"#, in: branch.body).isEmpty
        }
        if !disables {
            problems.append("does not leave with \"disabled: no SPARKLE_PUBLIC_ED_KEY\" on `[[ -z \"$\(key)\" ]]` before writing the keys, so a bundle without a key could ship unverified updates")
        }
        return problems
    }

    // MARK: Detector self-tests: each detector flags a planted violation and passes allowed code

    func testSwiftDetectorsFlagPlantedViolations() {
        func flags(_ pattern: String, _ swift: String) -> Bool { !Repo.hits(pattern, in: Repo.swiftCode(swift)).isEmpty }
        XCTAssertTrue(flags(Self.outputWriteGuardUse, "try OutputWriteGuard().validateCanWriteOutput(to: folder, archiveRoots: settings.archiveRoots.map(\\.url))"))
        XCTAssertFalse(flags(Self.outputWriteGuardUse, "} catch let error as OutputWriteGuardError { // OutputWriteGuard()"))
        let owners = Self.outputWriteGuardOwners(in: [SourceFile(path: "A/Fixture.swift", source: "private struct OutputWriteGuardFixture {}", swift: true),
                                                      SourceFile(path: "B/Fake.swift", source: #"let s = "struct OutputWriteGuard {""#, swift: true),
                                                      SourceFile(path: "C/OutputWriteGuard.swift", source: "public struct OutputWriteGuard: Sendable {", swift: true)])
        XCTAssertEqual(owners.map(\.path), ["C/OutputWriteGuard.swift"], "only the real declaration makes a file the policy owner")
        XCTAssertTrue(flags(Self.toolOutputGuardConstruction, "let g = ToolOutputGuard(settings: settings)"))
        XCTAssertTrue(flags(Self.toolOutputGuardConstruction, "let g = ToolOutputGuard.init(settings: settings)"))
        XCTAssertFalse(flags(Self.toolOutputGuardConstruction, "let g: ToolOutputGuard = destination.outputGuard // ToolOutputGuard(settings:)"))
        for planted in ["try ToolOutputGuard(settings: .default).validate(folder)", "ToolOutputGuard(settings: AppSettings())",
                        "ToolOutputGuard(settings: AppSettings.default)", "ToolOutputGuard(\n  settings: .init(outputFolder: f))"] {
            XCTAssertTrue(flags(Self.toolOutputGuardFromDefaults, planted), planted)
        }
        XCTAssertFalse(flags(Self.toolOutputGuardFromDefaults, "ToolOutputGuard(settings: try store.loadSettings())"))
        for planted in ["policy.enforceNoWrite(at: destination, archiveRoots: roots)", "create(request: r, protectedRoots: library.roots)",
                        "archiveRoots: [])", "protectedRoots: settings.effectiveScanRoots)"] {
            XCTAssertTrue(flags(Self.browseListAsProtection, planted), planted)
        }
        XCTAssertFalse(flags(Self.browseListAsProtection, "archiveRoots: try host.writeProtectedRoots(),"))
        XCTAssertFalse(flags(Self.browseListAsProtection, "public init(folder: URL, protectedRoots: [URL]) {"))
        let named = ["X/ArchiveLibraryModel.swift", "Y/ArchiveLibraryModel.swift", "X/AppSettingsObserver.swift"].map { SourceFile(path: $0, source: "", swift: true) }
        XCTAssertEqual(Self.notExactlyOne(["AppSettingsObserver.swift", "ArchiveLibraryModel.swift", "Gone.swift"], in: named),
                       ["ArchiveLibraryModel.swift", "Gone.swift"], "a second file with an allowed basename cannot take the allowance over")
        XCTAssertTrue(flags(Self.tryOptionalSettingsLoad, "let settings = (try? context.settingsStore.loadSettings()) ?? .default"))
        XCTAssertTrue(flags(Self.tryOptionalSettingsLoad, "return/* note */try? store.loadSettings()"), "a removed block comment keeps the word boundary")
        XCTAssertFalse(flags(Self.tryOptionalSettingsLoad, "let settings = try settingsStore.loadSettings()"))
        let standard = "UserDefaults" + ".standard"
        XCTAssertTrue(flags(Self.realDefaults, "\(standard).set(data, forKey: key)"))
        XCTAssertTrue(flags(Self.realDefaults, "public init(userDefaults: UserDefaults = ." + "standard) {"))
        XCTAssertFalse(flags(Self.realDefaults, "let d = UserDefaults(suiteName: suite); let l: HelperToolLocator = .standard() // \(standard)"))
        XCTAssertEqual(Repo.hits(Self.realDefaults, in: Repo.swiftCode("let s = \"" + standard + "\"; x = \"a\\\"b\" + " + standard + ".bool(forKey: k)", blankingStrings: true)).count, 1)
        // A raw string ends only at a quote followed by its own number of hashes; a backslash in it is
        // literal unless the hashes follow. A wrong end would blank the next lines as a comment.
        for planted in [##"_ = #"quote " /*"#"## + "\nlet d = " + standard,
                        ###"_ = ##"a"# /* "##; let d = "### + standard,
                        "_ = #\"\"\"\n\" \"\"\" /*\n\"\"\"#\nlet d = " + standard,
                        ##"_ = #"\"#; let d = "## + standard,
                        ##"_ = #"\#("x") " /*"#; let d = "## + standard,
                        "return/* note */" + standard] {
            XCTAssertEqual(Repo.hits(Self.realDefaults, in: Repo.swiftCode(planted)).count, 1, planted)
            XCTAssertEqual(Repo.hits(Self.realDefaults, in: Repo.swiftCode(planted, blankingStrings: true)).count, 1, planted)
        }
        XCTAssertEqual(Repo.swiftCode("a\u{1F3B5}\"b\u{1F3B5}\"/* x */c", blankingStrings: true).utf16.count,
                       Repo.swiftCode("a\u{1F3B5}\"b\u{1F3B5}\"/* x */c").utf16.count, "blanking keeps every offset")
        XCTAssertTrue(flags(Self.movingLink, #"URL(string: "https://github.com/astral-sh/uv/releases/latest/download/uv.tar.gz")! // pinned"#))
        XCTAssertTrue(flags(Self.movingLink, #"let u = "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip""#))
        XCTAssertFalse(flags(Self.movingLink, #"URL(string: "https://github.com/astral-sh/uv/releases/download/0.13.6/uv.tar.gz")! // was https://x/latest/download/uv"#))
        for planted in ["@preconcurrency import Sparkle", "internal import Sparkle", "public import Sparkle", "@_implementationOnly import Sparkle",
                        "@testable import Sparkle", "@_spi(Private) public import Sparkle", "import class Sparkle.SPUUpdater"] {
            XCTAssertTrue(flags(Self.sparkleImport, "import Foundation\n\(planted)\n"), planted)
        }
        XCTAssertFalse(flags(Self.sparkleImport, "import SparkleKit\n// import Sparkle\n/* import Sparkle */\nlet s = \"import Sparkle\"\n"))
    }

    func testManifestDetectorsFlagPlantedViolations() {
        let targets = Self.targets(in: """
        .target(name: "A", swiftSettings: strictSwiftSettings), // .target(name: "Ghost")
        .testTarget(name: "B", dependencies: [.product(name: "Sparkle", package: "Sparkle")]),
        .target(name: someConstant, swiftSettings: strictSwiftSettings),
        .target(name: "C", path: ".target(name: \\"InAString\\")", swiftSettings: strictSwiftSettings)
        """)
        XCTAssertEqual(targets.named.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(targets.calls, 4, "a target without a literal name is still counted, so the count check fails")
        XCTAssertEqual(targets.named.filter { Repo.hits(#"\bswiftSettings\s*:\s*strictSwiftSettings\s*[,)]"#, in: $0.blank).isEmpty }.map(\.name), ["B"])

        let strict = "let strictSwiftSettings: [SwiftSetting] = [\n    .unsafeFlags([\"-warnings-as-errors\"])\n]\n"
        XCTAssertEqual(Self.strictSettingsProblems(strict), [])
        XCTAssertEqual(Self.strictSettingsProblems(strict.replacingOccurrences(of: "])\n", with: "], .when(configuration: .debug))\n")).count, 2)
        XCTAssertEqual(Self.strictSettingsProblems(strict.replacingOccurrences(of: "-warnings-as-errors", with: "-Onone")).count, 1)
        XCTAssertEqual(Self.strictSettingsProblems("// " + strict).count, 1)

        let manifest = """
        let note = ".package(url: \\"https://github.com/sparkle-project/Sparkle\\", exact: \\"2.9.6\\")"
        let package = Package(
            name: "X",
            dependencies: [
                // .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.5")
                .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6")
            ],
            targets: [
                .target(name: "AppCore", dependencies: ["NikoMusicCore"], swiftSettings: strictSwiftSettings),
                .target(name: "AppUpdates", dependencies: [.product(
                    name: "Sparkle", package: "Sparkle")], swiftSettings: strictSwiftSettings)
            ]
        )
        """
        XCTAssertEqual(Self.sparklePinProblems(manifest), [])
        XCTAssertEqual(Self.sparkleLinkProblems(manifest), [])
        let floating = manifest.replacingOccurrences(of: "exact: \"2.9.6\")\n    ],", with: "from: \"2.9.6\")\n    ],")
        XCTAssertNotEqual(floating, manifest)
        XCTAssertEqual(Self.sparklePinProblems(floating).count, 1, "a `from:` pin fails even with an exact example in a string")
        XCTAssertEqual(Self.sparklePinProblems(manifest.replacingOccurrences(of: "    ],\n    targets", with: "    .package(url: \"https://github.com/sparkle-project/Sparkle\", exact: \"2.9.7\")],\n    targets")).count, 1)
        let leaked = manifest.replacingOccurrences(of: #"dependencies: ["NikoMusicCore"]"#, with: "dependencies: [.product(\n        name: \"Sparkle\", package: \"Sparkle\")]")
        XCTAssertEqual(Self.sparkleLinkProblems(leaked).count, 1, "a second target that links Sparkle fails")
    }

    func testShellDetectorsFlagPlantedViolations() {
        let goodCI = """
        echo "== swift build (clean, fails on any warning) =="
        CLEAN="$(mktemp -d -t ci.XXXX)" # build here
        swift build --build-tests --scratch-path "$CLEAN" 2>&1 | tee "$LOG"
        W="$(grep 'warning: ' "$LOG" || true)"
        if [[ -n "$W" ]]; then
          exit 1
        fi
        """
        XCTAssertEqual(Self.ciWarningGateProblems(goodCI), [])
        XCTAssertEqual(Self.ciWarningGateProblems(goodCI.replacingOccurrences(of: "swift build --build-tests", with: "swift build \\\n  --build-tests")), [], "a continuation-split build line")
        for (planted, what) in [(goodCI.replacingOccurrences(of: "exit 1", with: "echo ok"), "no exit"),
                                (goodCI.replacingOccurrences(of: "W=\"$(grep", with: "# W=\"$(grep"), "no grep"),
                                ("swift build --build-tests 2>&1 | tee log", "no scratch path"),
                                (goodCI.replacingOccurrences(of: "\"$CLEAN\" 2>&1", with: ".build 2>&1"), "a literal scratch path"),
                                (goodCI.replacingOccurrences(of: "-n \"$W\"", with: "-z \"$W\""), "an inverted test"),
                                (goodCI.replacingOccurrences(of: "  exit 1\nfi", with: "  echo warnings\nfi\nexit 1"), "the exit outside the branch"),
                                (goodCI.replacingOccurrences(of: "  exit 1\nfi", with: "  echo warnings\nelse\n  exit 1\nfi"), "the exit in the else branch"),
                                (goodCI.replacingOccurrences(of: "grep 'warning: '", with: "grep -c 'warning: '"), "a count, never empty"),
                                (goodCI + "\nswift \\\n  build -c release\n", "a second, ungated build")] {
            XCTAssertEqual(Self.ciWarningGateProblems(planted).count, 1, what)
        }

        let goodSmoke = """
        real_preferences_digest() {
          /usr/bin/python3 - <<'PY'
        subprocess.run(["/usr/bin/defaults", "export", sys.argv[1], "-"])
        PY
        }
        BEFORE="$(real_preferences_digest)"
        nmh_stop_app true
        nmh_prepare_isolated_app "$SUITE"
        APP_BINARY="$NMH_ISOLATED_APP_BINARY"
        NIKO_MUSIC_HUB_SETTINGS_SUITE="$SUITE" \\
          "$APP_BINARY" >"$LOG" 2>&1 &
        UI_PID=$!
        swift script/ui_probe.swift --pid "$UI_PID" --binary-path "$APP_BINARY"
        nmh_stop_app true; nmh_forget_settings_suite "$SUITE"
        [[ "$(real_preferences_digest)" != "$BEFORE" ]] && exit 1
        echo "production_preferences_unchanged=true"
        """
        let probe = """
        APP_BINARY="$APP_BUNDLE/Contents/MacOS/NikoMusicHub"
        NIKO_MUSIC_HUB_SETTINGS_SUITE="$SUITE" "$APP_BINARY" >"$L" 2>&1 || STATUS=$?
        [[ "$STATUS" == 78 ]] || { echo "not refused" >&2; exit 1; }

        """
        let prepare = "nmh_prepare_isolated_app \"$SUITE\""
        let mismatch = "[[ \"$(real_preferences_digest)\" != \"$BEFORE\" ]] && exit 1"
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke), [])
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke.replacingOccurrences(of: prepare, with: probe + prepare)), [], "the exit-78 refusal probe")
        for (planted, what) in [(goodSmoke + "\n\"$APP_BINARY\" &\n", "a launch without a suite"),
                                (goodSmoke + "\nNIKO_MUSIC_HUB_SETTINGS_SUITE=\"\" \"$APP_BINARY\" &\n", "an empty suite"),
                                (goodSmoke + "\nAPP_BINARY=\"$APP_BUNDLE/Contents/MacOS/NikoMusicHub\"\nNIKO_MUSIC_HUB_SETTINGS_SUITE=\"$SUITE\" \"$APP_BINARY\" &\n", "the canonical binary"),
                                (goodSmoke + "\n(\n  export NIKO_MUSIC_HUB_SETTINGS_SUITE=\"\"\n  \"$APP_BINARY\"\n)\n", "an empty exported suite"),
                                (goodSmoke.replacingOccurrences(of: prepare, with: probe.replacingOccurrences(of: "== 78", with: "== 79") + prepare), "a canonical launch that is not the refusal probe"),
                                (goodSmoke + "\nopen -a \"$APP_BUNDLE\"\n", "a LaunchServices launch"),
                                (goodSmoke.replacingOccurrences(of: "!= \"$BEFORE\"", with: ""), "no digest comparison"),
                                (goodSmoke.replacingOccurrences(of: " && exit 1", with: ""), "no exit on a digest mismatch"),
                                (goodSmoke.replacingOccurrences(of: mismatch, with: "if [[ \"$(real_preferences_digest)\" != \"$BEFORE\" ]]; then\n  echo changed\nfi"), "no exit in the mismatch branch"),
                                ("echo \"production_preferences_unchanged=true\"\n" + goodSmoke, "the marker before the mismatch exit")] {
            XCTAssertEqual(Self.smokeIsolationProblems(planted).count, 1, what)
        }
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke.replacingOccurrences(of: mismatch, with: "if [[ \"$(real_preferences_digest)\" != \"$BEFORE\" ]]; then\n  echo changed >&2\n  exit 1\nfi")), [])
        XCTAssertEqual(Self.unisolatedLaunches(in: "(\n  export NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$S\"\n  \"$NMH_ISOLATED_APP_BINARY\"\n)").count, 0)

        for planted in ["nmh_prepare_isolated_app \"$S\"\n/usr/bin/open -n \"$NMH_ISOLATED_APP_BUNDLE\"", "nmh_open_app --env X=1",
                        "osascript -e 'tell application \"Niko Music Hub\" to activate'", "./script/build_and_run.sh --logs", "\"$ROOT/script/build_and_run.sh\"",
                        "NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$S\" \"$NMH_ISOLATED_APP_BINARY\" &",
                        "nmh_prepare_isolated_app \"$S\"\nNIKO_MUSIC_HUB_SETTINGS_SUITE=\"$S\" \"${NMH_ISOLATED_APP_BINARY:-$NMH_APP_BINARY}\" &"] {
            XCTAssertEqual(Self.scriptLaunchProblems(Repo.shellCode(planted)).count, 1, planted)
            XCTAssertTrue(Self.launchesTheApp(Repo.shellCode(planted)), planted)
        }
        let quiet = """
        with path.open("rb") as handle:
        capture_inbox_state open "$label"
        /usr/bin/osascript -e "tell application \\"System Events\\" to tell process \\"NikoMusicHub\\" to set frontmost to true"
        nmh_open_app() {
          :
        }
        nmh_stop_app_binary "$TARGET_APP_BINARY" true # open "$X"
        echo "Done (rebuild .app with ./script/build_and_run.sh)"
        [[ "$tool" == "launch" ]] && extra=(--scenarios open --runs 1)
        "$binary" --archive "$archive" >"$out"
        """
        XCTAssertEqual(Self.scriptLaunchProblems(Repo.shellCode(quiet)), [])
        XCTAssertFalse(Self.launchesTheApp(Repo.shellCode(quiet)))

        let emitter = """
        resolve() {
          if [[ -z "$key" ]]; then
            STATE="disabled: no SPARKLE_PUBLIC_ED_KEY"
            return 0
          fi
          FRAGMENT="$(cat <<KEYS
          <key>SUFeedURL</key>
          <string>$url</string>
          <key>SUPublicEDKey</key>
          <string>$key</string>
          <key>SUEnableAutomaticChecks</key>
          <true/>
          <key>SUScheduledCheckInterval</key>
          <integer>86400</integer>
          <key>SUVerifyUpdateBeforeExtraction</key>
          <true/>
          <key>SURequireSignedFeed</key>
          <true/>
        KEYS
        )"
        }
        """
        XCTAssertEqual(Self.updateKeyProblems(emitter), [])
        for (planted, what) in [(emitter.replacingOccurrences(of: "  <key>SURequireSignedFeed</key>\n  <true/>\n", with: ""), "no signed-feed requirement"),
                                (emitter.replacingOccurrences(of: "<key>SUVerifyUpdateBeforeExtraction</key>\n  <true/>", with: "<key>SUVerifyUpdateBeforeExtraction</key>\n  <false/>"), "verification off"),
                                (emitter.replacingOccurrences(of: "    return 0\n", with: ""), "no exit when the key is empty"),
                                (emitter.replacingOccurrences(of: "-z \"$key\"", with: "-n \"$key\""), "the key test inverted")] {
            XCTAssertEqual(Self.updateKeyProblems(planted).count, 1, what)
        }
    }

    // MARK: File walker

    struct SourceFile: Sendable {
        let path: String // relative to the package root
        let text: String // comments removed (Swift `//`, `/* */`; shell `#`), strings and newlines kept
        let code: String // as `text`, with Swift string contents blanked to spaces at the same offsets
        var name: String { (path as NSString).lastPathComponent }

        init(path: String, source: String, swift: Bool) {
            self.path = path
            text = swift ? Repo.swiftCode(source) : Repo.shellCode(source)
            code = swift ? Repo.swiftCode(source, blankingStrings: true) : text
        }
    }

    struct Hit: CustomStringConvertible, Sendable {
        var path = ""
        let line: Int
        let text: String
        var offset = 0 // UTF-16 offset in the text that was searched
        var length = 0 // UTF-16 length of the match
        var description: String { path.isEmpty ? "line \(line): `\(text)`" : "\(path):\(line): `\(text)`" }
    }

    func report(_ hits: [Hit], _ invariant: String, _ what: String, fix: String, file: StaticString = #filePath, line: UInt = #line) {
        for hit in hits { XCTFail("Invariant \(invariant): \(hit) \(what). Fix: \(fix)", file: file, line: line) }
    }

    enum Repo {
        /// The package root: the nearest folder above this file that holds Package.swift (this file may move).
        static let root: URL = {
            var url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            while url.path != "/" && !FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
                url.deleteLastPathComponent()
            }
            return url
        }()

        /// Every file with `ext` under `directory`, sorted; fails when the walk finds fewer than `minimum`.
        static func files(_ directory: String, _ ext: String, atLeast minimum: Int, file: StaticString = #filePath, line: UInt = #line) -> [SourceFile] {
            let found = walked["\(directory)/*.\(ext)"] ?? walk(directory, ext)
            if found.count < minimum { XCTFail("The walk of \(directory)/ found \(found.count) .\(ext) files, expected at least \(minimum)", file: file, line: line) }
            return found
        }

        /// The walks the checks use, each read and stripped once per test run; the checks only read them.
        private static let walked: [String: [SourceFile]] = Dictionary(uniqueKeysWithValues:
            [("Sources", "swift"), ("Tests", "swift"), ("script", "sh"), ("script", "py")].map { ("\($0)/*.\($1)", walk($0, $1)) })

        private static func walk(_ directory: String, _ ext: String) -> [SourceFile] {
            let base = root.standardizedFileURL.path + "/"
            let urls = FileManager.default.enumerator(at: root.appendingPathComponent(directory), includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == ext } ?? []
            return urls.map { String($0.standardizedFileURL.path.dropFirst(base.count)) }.sorted().map { path in
                SourceFile(path: path, source: read(path), swift: ext == "swift")
            }
        }

        static func read(_ path: String, file: StaticString = #filePath, line: UInt = #line) -> String {
            guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else {
                XCTFail("An invariant check reads \(path), and it is missing. Point the check at the file's new place.", file: file, line: line)
                return ""
            }
            return text
        }

        /// Drops `//` tails and `/* */` blocks outside string literals (a removed block leaves one space, so
        /// `return/* x */try?` keeps its word boundary); keeps every newline. Knows `"…"`, `"""…"""` and raw
        /// strings (`#"…"#`, `##"…"##`, `#"""…"""#`): a raw string ends only at a quote followed by its own
        /// number of hashes, and a backslash in it escapes only when those hashes follow it. With
        /// `blankingStrings`, string contents become spaces of the same UTF-16 length, so offsets match the
        /// unblanked text (for a check where a literal cannot do the harm, or to find structure).
        static func swiftCode(_ source: String, blankingStrings: Bool = false) -> String {
            let c = Array(source.unicodeScalars)
            var out = String.UnicodeScalarView(), i = 0, depth = 0
            var string: (quotes: Int, hashes: Int)? = nil
            func at(_ k: Int) -> Unicode.Scalar { k < c.count ? c[k] : "\0" }
            func run(_ scalar: Unicode.Scalar, from k: Int) -> Int { var n = 0; while at(k + n) == scalar { n += 1 }; return n }
            func code(_ n: Int) { out.append(contentsOf: c[i..<min(i + n, c.count)]); i += n }
            func content(_ n: Int) {
                for k in i..<min(i + n, c.count) {
                    if !blankingStrings || c[k] == "\n" { out.append(c[k]) } else {
                        out.append(" ")
                        if c[k].value > 0xFFFF { out.append(" ") } // two UTF-16 units
                    }
                }
                i += n
            }
            while i < c.count {
                if depth > 0 {
                    if at(i) == "*" && at(i + 1) == "/" { depth -= 1; i += 2 } else if at(i) == "/" && at(i + 1) == "*" { depth += 1; i += 2 } else {
                        if c[i] == "\n" { out.append(c[i]) }
                        i += 1
                    }
                } else if let open = string {
                    if c[i] == "\\" && run("#", from: i + 1) >= open.hashes {
                        content(2 + open.hashes) // an escape: backslash, the delimiter's hashes, one character
                    } else if c[i] == "\"" && run("\"", from: i) >= open.quotes && run("#", from: i + open.quotes) >= open.hashes {
                        code(open.quotes + open.hashes); string = nil
                    } else if open.quotes == 1 && c[i] == "\n" {
                        code(1); string = nil
                    } else {
                        content(1)
                    }
                } else if at(i) == "/" && at(i + 1) == "/" {
                    while i < c.count && c[i] != "\n" { i += 1 }
                } else if at(i) == "/" && at(i + 1) == "*" {
                    depth = 1; i += 2; out.append(" ")
                } else if at(i) == "#" || at(i) == "\"" {
                    let hashes = run("#", from: i), quotes = run("\"", from: i + hashes)
                    if quotes == 0 { code(hashes); continue } // `#if`, `#selector`
                    let quote = quotes >= 3 ? 3 : 1
                    code(hashes + quote); string = (quote, hashes)
                } else {
                    code(1)
                }
            }
            return String(out)
        }

        /// Drops shell comments (`#` at a line start or after whitespace); keeps every newline.
        static func shellCode(_ source: String) -> String {
            source.components(separatedBy: "\n")
                .map { $0.replacingOccurrences(of: #"(^|\s)#.*$"#, with: "$1", options: .regularExpression) }
                .joined(separator: "\n")
        }

        /// Shell lines with backslash continuations joined, each with the number of its first line.
        static func logicalLines(_ shell: String) -> [(line: Int, text: String)] {
            var result: [(line: Int, text: String)] = [], pending: (line: Int, text: String)? = nil
            for (index, raw) in shell.components(separatedBy: "\n").enumerated() {
                let joined = (pending?.text ?? "") + raw
                if raw.hasSuffix("\\") { pending = (pending?.line ?? index + 1, String(joined.dropLast()) + " ") } else {
                    result.append((pending?.line ?? index + 1, joined)); pending = nil
                }
            }
            if let pending { result.append(pending) }
            return result
        }

        /// Shell text with every quoted string turned into spaces of the same length, for keyword search.
        static func maskingQuotes(_ shell: String) -> String {
            let mutable = NSMutableString(string: shell)
            for hit in hits(#""(?:[^"\\]|\\.)*"|'[^']*'"#, in: shell).reversed() {
                mutable.replaceCharacters(in: NSRange(location: hit.offset, length: hit.length), with: String(repeating: " ", count: hit.length))
            }
            return mutable as String
        }

        static func hits(_ pattern: String, in text: String, path: String = "") -> [Hit] {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            let ns = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
                let line = ns.substring(to: match.range.location).components(separatedBy: "\n").count
                return Hit(path: path, line: line, text: ns.substring(with: match.range), offset: match.range.location, length: match.range.length)
            }
        }

        /// Every match's groups (0 is the whole match); a group that did not take part is nil.
        static func groups(_ pattern: String, in text: String) -> [[String?]] {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            let ns = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
                (0..<match.numberOfRanges).map { match.range(at: $0).location == NSNotFound ? nil : ns.substring(with: match.range(at: $0)) }
            }
        }

        /// The first capture group of every match.
        static func captures(_ pattern: String, in text: String) -> [String] { groups(pattern, in: text).compactMap { $0[1] } }
    }
}
