import Foundation
import XCTest

/// The hard invariants the compiler cannot check, read from the source text. FROZEN: never weaken a
/// check here; a lower allow-list count or a tighter pattern is fine, a wider one needs the owner.
///   #1 Real music archives stay read-only: tool output is admitted only through `ToolOutputGuard`.
///   #3 Dev, test and E2E launches never touch the person's real `UserDefaults` or music folders.
///   #4 Helpers install only pinned builds; Sparkle is pinned exactly and stays inside AppUpdates.
///   #5 Zero warnings: every target builds with -warnings-as-errors and ci.sh fails on the rest.
/// Files are found by content and basename, never by a target path, so moving folders keeps the
/// checks; each walk has a floor so a move cannot turn a check into a check of nothing.
final class InvariantGuardTests: XCTestCase {
    // MARK: #1 Real archives stay read-only

    func testOnlyToolOutputGuardUsesOutputWriteGuard() {
        let files = Repo.files("Sources", "swift", atLeast: 100).filter {
            $0.name != "ToolOutputGuard.swift" && !$0.text.contains("struct OutputWriteGuard") && !Self.isCLICarveOut($0)
        }
        report(files.flatMap { Repo.hits(Self.outputWriteGuardUse, in: $0.text, path: $0.path) }, "#1",
               "uses OutputWriteGuard directly, so its protected roots can miss the Vault roots",
               fix: "admit tool output with ToolOutputGuard(settings:) or ToolOutputDestination.load(from:)")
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
        let files = Repo.files("Sources", "swift", atLeast: 100).filter { !Self.isCLICarveOut($0) }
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
        let files = (Repo.files("Sources", "swift", atLeast: 100) + Repo.files("Tests", "swift", atLeast: 50)).filter { !owners.contains($0.name) }
        report(files.flatMap { Repo.hits(Self.realDefaults, in: Repo.swiftCode(Repo.read($0.path), blankingStrings: true), path: $0.path) }, "#3",
               "reaches the person's real UserDefaults; tests and harnesses that did wrote into the real app's preferences",
               fix: "take a UserDefaults or PreferenceStore parameter; tests use InMemoryPreferenceStore or UserDefaults(suiteName:)")
    }

    func testScriptsLaunchTheAppOnlyInAnIsolatedSuite() {
        let launching = Repo.files("script", "sh", atLeast: 5).filter { !Self.directLaunches(in: $0.text).isEmpty }
        XCTAssertTrue(launching.contains { $0.name == "e2e_user_smoke.sh" }, "The script walk found no direct app launch in e2e_user_smoke.sh")
        for script in launching {
            report(Self.unisolatedLaunches(in: script.text).map { Hit(path: script.path, line: $0.line, text: $0.text) }, "#3",
                   "launches the app without NIKO_MUSIC_HUB_SETTINGS_SUITE, so it reads and writes the real settings and archive cache",
                   fix: "set NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$SUITE\" on the launch and run the nmh_prepare_isolated_app copy")
            XCTAssertTrue(script.text.contains("nmh_prepare_isolated_app"), "Invariant #3: \(script.path) launches the app but never prepares an isolated copy")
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

    func testSparkleIsPinnedExactlyAndOnlyAppUpdatesUsesIt() {
        let manifest = Repo.swiftCode(Repo.read("Package.swift"))
        XCTAssertFalse(Repo.hits(Self.sparkleExactPin, in: manifest).isEmpty, "Invariant #4: Package.swift no longer pins Sparkle with `exact:`; the appcast signature contract depends on that exact build")
        for target in Self.targets(in: manifest) where target.body.contains(#".product(name: "Sparkle""#) && target.name != "AppUpdates" {
            XCTFail("Invariant #4: Package.swift:\(target.line) target \(target.name) links Sparkle. Fix: only AppUpdates links it; reach updates through AppUpdates")
        }
        let files = Repo.files("Sources", "swift", atLeast: 100)
        let (inside, outside) = (files.filter { Self.isAppUpdates($0) }, files.filter { !Self.isAppUpdates($0) })
        XCTAssertTrue(inside.contains { !Repo.hits(Self.sparkleImport, in: $0.text).isEmpty }, "No file in an AppUpdates folder imports Sparkle: the walk is looking in the wrong place")
        report(outside.flatMap { Repo.hits(Self.sparkleImport, in: $0.text, path: $0.path) }, "#4", "imports Sparkle outside AppUpdates",
               fix: "go through the AppUpdates module")
    }

    // MARK: #5 Zero warnings

    func testEveryTargetBuildsWithWarningsAsErrors() {
        let manifest = Repo.swiftCode(Repo.read("Package.swift"))
        let definition = Repo.hits(#"let\s+strictSwiftSettings\b[^=]*=\s*\[[\s\S]*?\n\]"#, in: manifest).first?.text ?? ""
        XCTAssertTrue(definition.contains(#""-warnings-as-errors""#), "Invariant #5: Package.swift no longer defines strictSwiftSettings with -warnings-as-errors")
        let targets = Self.targets(in: manifest)
        XCTAssertGreaterThanOrEqual(targets.count, 4, "The Package.swift target walk found \(targets.count) targets, expected at least 4")
        for target in targets where !target.body.contains("swiftSettings: strictSwiftSettings") {
            XCTFail("Invariant #5: Package.swift:\(target.line) target \(target.name) lacks `swiftSettings: strictSwiftSettings`, so its warnings pass. Fix: add it")
        }
    }

    func testCIFailsOnAnyWarningInACleanBuild() {
        for problem in Self.ciWarningGateProblems(Repo.read("script/ci.sh")) {
            XCTFail("Invariant #5: script/ci.sh \(problem). -warnings-as-errors cannot promote warnings Swift downgraded itself; only a clean build's log shows them. Fix: restore the clean build and its warning check")
        }
    }

    // MARK: Detectors

    static let outputWriteGuardUse = #"\bOutputWriteGuard\b"#
    static let browseListAsProtection =
        #"\b(?:archiveRoots|protectedRoots)\s*:\s*(?:try\s+)?(?:(?:[A-Za-z_][\w.]*\.)?roots\b(?:\(\))?|\[\]|[A-Za-z_][\w.]*\.(?:archiveRoots|effectiveScanRoots)\b)"#
    static let tryOptionalSettingsLoad = #"\btry\?\s*[A-Za-z_][\w.?]*\.loadSettings\(\)"#
    static let realDefaults = #"\bUserDefaults\s*\.\s*standard\b|\bUserDefaults\s*=\s*\.standard\b"#
    static let movingLink = #"https://[^"\s]*(?:latest/download|redirect/latest)[^"\s]*"#
    static let sparkleImport = #"^\s*(?:@\w+\s+)*import\s+(?:(?:struct|class|enum|protocol|typealias|func|var|let)\s+)?Sparkle\b"#
    static let sparkleExactPin = #"\.package\(\s*url:\s*"[^"]*/Sparkle(?:\.git)?"\s*,\s*exact:\s*"\d+\.\d+\.\d+"\s*\)"#
    static let appBinary = #""\$\{?(?:APP_BINARY|NMH_ISOLATED_APP_BINARY|NMH_APP_BINARY)\}?""#

    static func isCLICarveOut(_ file: SourceFile) -> Bool {
        file.path.split(separator: "/").contains("NikoMusicHubCLI") // CLI carve-out (removed with T1-5)
    }

    static func isAppUpdates(_ file: SourceFile) -> Bool { file.path.split(separator: "/").contains("AppUpdates") }

    /// Shell lines that run the app binary itself (after `env` and variable assignments only).
    static func directLaunches(in shell: String) -> [(index: Int, line: Int, text: String)] {
        let pattern = #"^\s*(?:exec\s+)?(?:env\s+)?(?:\w+=(?:"[^"]*"|\S+)\s+)*"# + appBinary + #"(?:\s|$)"#
        return Repo.logicalLines(shell).enumerated().compactMap { index, entry in
            Repo.hits(pattern, in: entry.text).isEmpty ? nil : (index, entry.line, entry.text)
        }
    }

    /// Launches with no suite on the line and no `export NIKO_MUSIC_HUB_SETTINGS_SUITE=` just before it.
    static func unisolatedLaunches(in shell: String) -> [(line: Int, text: String)] {
        let lines = Repo.logicalLines(shell)
        return directLaunches(in: shell).filter { launch in
            !launch.text.contains("NIKO_MUSIC_HUB_SETTINGS_SUITE=")
                && !lines[max(0, launch.index - 8)..<launch.index].contains { $0.text.contains("export NIKO_MUSIC_HUB_SETTINGS_SUITE=") }
        }.map { ($0.line, $0.text) }
    }

    static func smokeIsolationProblems(_ raw: String) -> [String] {
        let s = Repo.shellCode(raw)
        var problems: [String] = []
        func need(_ pattern: String, _ problem: String) { if Repo.hits(pattern, in: s).isEmpty { problems.append(problem) } }
        if directLaunches(in: s).isEmpty { problems.append("launches the app binary nowhere (the walk lost the launch)") }
        problems += unisolatedLaunches(in: s).map { "line \($0.line) launches without NIKO_MUSIC_HUB_SETTINGS_SUITE: `\($0.text)`" }
        need(#"nmh_prepare_isolated_app\s+"\$\w+""#, "prepares no isolated app copy (nmh_prepare_isolated_app \"$SUITE\")")
        need(#"APP_BINARY="\$\{?NMH_ISOLATED_APP_BINARY\}?""#, "does not switch APP_BINARY to the isolated copy")
        let pids = Repo.captures(appBinary + #"[^\n]*&[ \t]*\n[ \t]*(\w+)=\$!"#, in: s)
        if pids.isEmpty { problems.append("keeps no PID of a background launch (`\"$APP_BINARY\" … &` then `PID=$!`)") }
        if !pids.contains(where: { !Repo.hits(#"--pid\s+"\$\{?\#($0)\}?""#, in: s).isEmpty }) { problems.append("drives no process by its kept PID (--pid)") }
        need(#"--binary-path\s+"# + appBinary, "does not bind the UI probe to the exact binary (--binary-path)")
        for (pattern, what) in [(#"(?:^|[\s;&|(])(?:/usr/bin/)?open\s+(?:-\w|"|\$)"#, "launches through open/LaunchServices"),
                                (#"\bnmh_open_app\b|build_and_run\.sh"#, "launches through LaunchServices"),
                                (#"\bpgrep\b"#, "picks a process by name, which can be the person's own app"),
                                (#"\bexport\s+HOME="#, "overrides $HOME, which isolates nothing"),
                                (#"\bscreencapture\b"#, "captures the whole desktop instead of the isolated window")] {
            problems += Repo.hits(pattern, in: s).map { "line \($0.line) \(what): `\($0.text)`" }
        }
        let before = Repo.captures(#"(\w+)="\$\(real_preferences_digest\)""#, in: s)
        need(#"real_preferences_digest\(\)\s*\{[\s\S]*?/usr/bin/defaults"?,?\s*"?export\b"#, "no longer digests the whole production preferences domain (defaults export)")
        if !before.contains(where: { !Repo.hits(#"\$\(real_preferences_digest\)"?\s*!=\s*"\$\{?\#($0)\}?""#, in: s).isEmpty }) {
            problems.append("does not compare the production preferences digest after the launches with the one before")
        }
        need(#"production_preferences_unchanged=true"#, "no longer reports production_preferences_unchanged=true")
        if Repo.hits(#"\bnmh_stop_app true\b"#, in: s).count < 2 { problems.append("no longer force-stops an old app before the launch and the isolated app at cleanup") }
        need(#"\bnmh_forget_settings_suite\s+"\$\w+""#, "no longer removes its isolated settings suite")
        return problems
    }

    static func ciWarningGateProblems(_ raw: String) -> [String] {
        let s = Repo.shellCode(raw)
        guard let build = Repo.hits(#"\bswift build\b[^\n]*"#, in: s).first(where: { $0.text.contains("--build-tests") && $0.text.contains("--scratch-path") }) else {
            return ["has no clean `swift build --build-tests --scratch-path <fresh dir>`"]
        }
        var problems: [String] = []
        if let scratch = Repo.captures(#"--scratch-path\s+"?\$\{?(\w+)"#, in: build.text).first,
           Repo.hits(#"\b\#(scratch)="?\$\(mktemp -d"#, in: s).isEmpty {
            problems.append("builds into $\(scratch), which is not a fresh `mktemp -d` directory")
        }
        guard let log = Repo.captures(#"(?:\btee|>)\s*"?\$\{?(\w+)"#, in: build.text).first else {
            return problems + ["does not write the clean build's output to a log"]
        }
        let after = (s as NSString).substring(from: build.offset)
        let grep = #"[^\n]*(?:\$\{?\#(log)\}?[^\n]*\bgrep\b[^\n]*warning: |\bgrep\b[^\n]*warning: [^\n]*\$\{?\#(log)\}?)[^\n]*"#
        guard let found = Repo.hits(grep, in: after).first else { return problems + ["does not grep `warning: ` in $\(log)"] }
        let tail = String((after as NSString).substring(from: found.offset).prefix(800))
        if Repo.hits(#"\bexit\s+[1-9]"#, in: tail).isEmpty { problems.append("does not exit non-zero when the warning grep finds one") }
        return problems
    }

    static func targets(in manifest: String) -> [(name: String, line: Int, body: String)] {
        let starts = Repo.hits(#"\.(?:target|executableTarget|testTarget)\(\s*name:\s*"([^"]+)""#, in: manifest)
        let ns = manifest as NSString
        return starts.enumerated().map { index, start in
            let end = index + 1 < starts.count ? starts[index + 1].offset : ns.length
            let name = Repo.captures(#"name:\s*"([^"]+)""#, in: start.text).first ?? start.text
            return (name, start.line, ns.substring(with: NSRange(location: start.offset, length: end - start.offset)))
        }
    }

    // MARK: Detector self-tests: each detector flags a planted violation and passes allowed code

    func testDetectorsFlagPlantedViolations() {
        func flags(_ pattern: String, _ swift: String) -> Bool { !Repo.hits(pattern, in: Repo.swiftCode(swift)).isEmpty }
        XCTAssertTrue(flags(Self.outputWriteGuardUse, "try OutputWriteGuard().validateCanWriteOutput(to: folder, archiveRoots: settings.archiveRoots.map(\\.url))"))
        XCTAssertFalse(flags(Self.outputWriteGuardUse, "} catch let error as OutputWriteGuardError { // OutputWriteGuard()"))
        for planted in ["policy.enforceNoWrite(at: destination, archiveRoots: roots)", "create(request: r, protectedRoots: library.roots)",
                        "archiveRoots: [])", "protectedRoots: settings.effectiveScanRoots)"] {
            XCTAssertTrue(flags(Self.browseListAsProtection, planted), planted)
        }
        XCTAssertFalse(flags(Self.browseListAsProtection, "archiveRoots: try host.writeProtectedRoots(),"))
        XCTAssertFalse(flags(Self.browseListAsProtection, "public init(folder: URL, protectedRoots: [URL]) {"))
        XCTAssertTrue(flags(Self.tryOptionalSettingsLoad, "let settings = (try? context.settingsStore.loadSettings()) ?? .default"))
        XCTAssertFalse(flags(Self.tryOptionalSettingsLoad, "let settings = try settingsStore.loadSettings()"))
        let standard = "UserDefaults" + ".standard"
        XCTAssertTrue(flags(Self.realDefaults, "\(standard).set(data, forKey: key)"))
        XCTAssertTrue(flags(Self.realDefaults, "public init(userDefaults: UserDefaults = ." + "standard) {"))
        XCTAssertFalse(flags(Self.realDefaults, "let d = UserDefaults(suiteName: suite); let l: HelperToolLocator = .standard() // \(standard)"))
        XCTAssertEqual(Repo.hits(Self.realDefaults, in: Repo.swiftCode("let s = \"" + standard + "\"; x = \"a\\\"b\" + " + standard + ".bool(forKey: k)", blankingStrings: true)).count, 1)
        XCTAssertTrue(flags(Self.movingLink, #"URL(string: "https://github.com/astral-sh/uv/releases/latest/download/uv.tar.gz")! // pinned"#))
        XCTAssertTrue(flags(Self.movingLink, #"let u = "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip""#))
        XCTAssertFalse(flags(Self.movingLink, #"URL(string: "https://github.com/astral-sh/uv/releases/download/0.13.6/uv.tar.gz")! // was https://x/latest/download/uv"#))
        XCTAssertTrue(flags(Self.sparkleImport, "import Foundation\n@preconcurrency import Sparkle\n"))
        XCTAssertFalse(flags(Self.sparkleImport, "import SparkleKit\n// import Sparkle\n/* import Sparkle */\n"))
        XCTAssertTrue(flags(Self.sparkleExactPin, #".package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.9.6")"#))
        XCTAssertFalse(flags(Self.sparkleExactPin, #".package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.6")"#))

        let manifest = Repo.swiftCode("""
        .target(name: "A", swiftSettings: strictSwiftSettings), // .target(name: "Ghost")
        .testTarget(name: "B", dependencies: [.product(name: "Sparkle", package: "Sparkle")])
        """)
        XCTAssertEqual(Self.targets(in: manifest).map(\.name), ["A", "B"])
        XCTAssertEqual(Self.targets(in: manifest).filter { !$0.body.contains("swiftSettings: strictSwiftSettings") }.map(\.name), ["B"])

        let goodCI = """
        CLEAN="$(mktemp -d -t ci.XXXX)" # build here
        swift build --build-tests --scratch-path "$CLEAN" 2>&1 | tee "$LOG"
        W="$(grep 'warning: ' "$LOG" || true)"
        if [[ -n "$W" ]]; then
          exit 1
        fi
        """
        XCTAssertEqual(Self.ciWarningGateProblems(goodCI), [])
        XCTAssertEqual(Self.ciWarningGateProblems(goodCI.replacingOccurrences(of: "exit 1", with: "echo ok")).count, 1)
        XCTAssertEqual(Self.ciWarningGateProblems(goodCI.replacingOccurrences(of: "W=\"$(grep", with: "# W=\"$(grep")).count, 1)
        XCTAssertEqual(Self.ciWarningGateProblems("swift build --build-tests 2>&1 | tee log").count, 1)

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
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke), [])
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke + "\n\"$APP_BINARY\" &\n").count, 1, "a launch without a suite")
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke + "\nopen -a \"$APP_BUNDLE\"\n").count, 1, "a LaunchServices launch")
        XCTAssertEqual(Self.smokeIsolationProblems(goodSmoke.replacingOccurrences(of: "!= \"$BEFORE\"", with: "")).count, 1, "no digest comparison")
        XCTAssertEqual(Self.unisolatedLaunches(in: "(\n  export NIKO_MUSIC_HUB_SETTINGS_SUITE=\"$S\"\n  \"$APP_BINARY\"\n)").count, 0)
    }

    // MARK: File walker

    struct SourceFile: Sendable {
        let path: String // relative to the package root
        let text: String // comments removed (Swift `//`, `/* */`; shell `#`), strings and newlines kept
        var name: String { (path as NSString).lastPathComponent }
    }

    struct Hit: CustomStringConvertible, Sendable {
        var path = ""
        let line: Int
        let text: String
        var offset = 0 // UTF-16 offset in the text that was searched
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
            let base = root.standardizedFileURL.path + "/"
            let urls = FileManager.default.enumerator(at: root.appendingPathComponent(directory), includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.filter { $0.pathExtension == ext } ?? []
            let found = urls.map { String($0.standardizedFileURL.path.dropFirst(base.count)) }.sorted().map { path in
                SourceFile(path: path, text: ext == "swift" ? swiftCode(read(path)) : shellCode(read(path)))
            }
            if found.count < minimum { XCTFail("The walk of \(directory)/ found \(found.count) .\(ext) files, expected at least \(minimum)", file: file, line: line) }
            return found
        }

        static func read(_ path: String, file: StaticString = #filePath, line: UInt = #line) -> String {
            guard let text = try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8) else {
                XCTFail("An invariant check reads \(path), and it is missing. Point the check at the file's new place.", file: file, line: line)
                return ""
            }
            return text
        }

        /// Drops `//` tails and `/* */` blocks outside string literals; keeps every newline, and keeps
        /// string contents unless `blankingStrings` (for a check where a literal cannot do the harm).
        static func swiftCode(_ source: String, blankingStrings: Bool = false) -> String {
            var out = String.UnicodeScalarView(), quote: String? = nil, depth = 0
            let c = Array(source.unicodeScalars)
            var i = 0
            func at(_ k: Int) -> Unicode.Scalar { k < c.count ? c[k] : "\0" }
            while i < c.count {
                let triple = at(i) == "\"" && at(i + 1) == "\"" && at(i + 2) == "\""
                if depth > 0 {
                    if at(i) == "*" && at(i + 1) == "/" { depth -= 1; i += 2 } else if at(i) == "/" && at(i + 1) == "*" { depth += 1; i += 2 } else {
                        if c[i] == "\n" { out.append(c[i]) }
                        i += 1
                    }
                } else if let open = quote {
                    func keep(_ k: Int) { if k < c.count && (!blankingStrings || c[k] == "\n") { out.append(c[k]) } }
                    if c[i] == "\\" { keep(i); keep(i + 1); i += 2; continue }
                    if open == "\"\"\"" && triple { out.append(contentsOf: c[i..<i + 3]); quote = nil; i += 3; continue }
                    if open == "\"" && (c[i] == "\"" || c[i] == "\n") { quote = nil; out.append(c[i]) } else { keep(i) }
                    i += 1
                } else if at(i) == "/" && at(i + 1) == "/" {
                    while i < c.count && c[i] != "\n" { i += 1 }
                } else if at(i) == "/" && at(i + 1) == "*" {
                    depth = 1; i += 2
                } else if triple {
                    out.append(contentsOf: c[i..<i + 3]); quote = "\"\"\""; i += 3
                } else {
                    if c[i] == "\"" { quote = "\"" }
                    out.append(c[i]); i += 1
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
            return result
        }

        static func hits(_ pattern: String, in text: String, path: String = "") -> [Hit] {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            let ns = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { match in
                let line = ns.substring(to: match.range.location).components(separatedBy: "\n").count
                return Hit(path: path, line: line, text: ns.substring(with: match.range), offset: match.range.location)
            }
        }

        /// The first capture group of every match.
        static func captures(_ pattern: String, in text: String) -> [String] {
            let regex = try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
            let ns = text as NSString
            return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
                $0.range(at: 1).location == NSNotFound ? nil : ns.substring(with: $0.range(at: 1))
            }
        }
    }
}
