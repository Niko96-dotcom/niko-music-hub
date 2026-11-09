import XCTest

/// Swift 6 checks a `Sendable` type's members; at an `@unchecked Sendable`, a `nonisolated(unsafe)` or a
/// `@preconcurrency import` it checks nothing. On 2026-11-09 `Sources/` had 103 `@unchecked Sendable` sites,
/// most of them plain structs that held a `FileManager` (two private wrappers for it among them), and
/// `TestArchiveRootWatcher`, `CapturingDiagnostics` and the recorder smoke's capture port touched state outside
/// a lock. Each site that stays is listed here with its reason; a new one fails until it is checked or listed.
/// AGENTS.md row "Checked Sendable"; docs/architecture.md § Sendable checking.
final class UncheckedSendableSourceTests: XCTestCase {
    static let rule = RepoRule(
        name: "Checked Sendable",
        why: "At an unchecked site the compiler proves nothing, so a data race compiles; 103 sites had piled up, most of which the compiler could check",
        see: "AGENTS.md row \"Checked Sendable\"; docs/architecture.md § Sendable checking",
        fix: "Make the type a checked Sendable (`let`s of Sendable types, `@Sendable` closures, `@SendableFileManager` for a file manager, a `@MainActor` class); a lock, a queue or a C handle keeps the unchecked site only with a reason here and a comment on the type that names its lock or queue"
    )

    private static let lock = "every `var` is read and written only under its `NSLock`"

    /// Every `@unchecked Sendable` type that stays, per file, with its reason.
    static let uncheckedSendable: [String: [String: String]] = [
        // NikoMusicCore
        "Sources/NikoMusicCore/Support/SendableFileManager.swift": [
            "SendableFileManager": "the one owner of the FileManager claim: Apple documents its methods as thread-safe; the SDK withholds Sendable because of the delegate, and no type here is a FileManagerDelegate",
        ],
        "Sources/NikoMusicCore/Scanning/CubaseArchiveScanner.swift": [
            "RaceHooks": "two test closures that are not @Sendable; a scanner with either one installed keeps the serial walk",
        ],
        "Sources/NikoMusicCore/Support/ParallelMap.swift": [
            "Job": "holds the pointer to the result slots; each thread writes only the slots it took from Cursor",
            "Cursor": lock,
            "FirstFailure": lock,
        ],
        "Sources/NikoMusicCore/Support/ParallelEquality.swift": ["MismatchFlag": lock],
        "Sources/NikoMusicCore/Support/ConfidenceReasonPool.swift": ["ConfidenceReasonPool": lock],
        "Sources/NikoMusicCore/Safety/PathResolutionProbe.swift": ["Counter": lock],
        "Sources/NikoMusicCore/Persistence/SnapshotRowsMemo.swift": ["SnapshotRowsMemo": lock],
        "Sources/NikoMusicCore/Persistence/SQLiteArchiveDatabase.swift": [
            "SQLiteArchiveDatabase": "the SQLite handle and its file binding, read and written only on accessQueue",
        ],
        "Sources/NikoMusicCore/Vault/VaultCoordinatedRead.swift": [
            "VaultCoordinatedRead": "NSFileCoordinator; cancel() comes from the cancellation handler while coordinate runs, which Apple allows",
        ],
        "Sources/NikoMusicCore/Vault/VaultAutomation.swift": ["VaultActivityProcessExecution": lock],
        // AppCore
        "Sources/AppCore/Settings/UserDefaultsSettingsStore.swift": [
            "UserDefaultsSettingsStore": "UserDefaults (documented thread-safe) and a Combine subject; the stored JSON is read and written under serializationLock, and sends run outside it (AppSettingsObserver reads the store again on each notice)",
        ],
        "Sources/AppCore/Preferences/PreferenceStore.swift": [
            "UserDefaultsPreferenceStore": "its one member is UserDefaults, documented thread-safe; a wrapper for one site would move the claim, not narrow it",
            "InMemoryPreferenceStore": lock,
        ],
        "Sources/AppCore/Settings/AppSettingsObserver.swift": [
            "AppSettingsObserver": "its @Published state changes only on the main queue (receive(on:)); ToolContext.init, which is nonisolated, builds it, so it cannot be @MainActor",
        ],
        "Sources/AppCore/Settings/SettingsRepair.swift": [
            "SettingsRepairModel": "every mutation is @MainActor; ToolContext.init, which is nonisolated, builds it, and a nonisolated init cannot set its @Published state",
        ],
        "Sources/AppCore/HelperTools/HelperToolHealth.swift": [
            "HelperToolHealth": "every mutation is @MainActor; ToolContext.init, which is nonisolated, builds it, and a nonisolated init cannot store its [weak self] subscription",
        ],
        "Sources/AppCore/Jobs/ShellJobStatusCenter.swift": [
            "ShellJobStatusCenter": "jobs changes only on the main thread; the other state only under its NSLock",
        ],
        "Sources/AppCore/Jobs/JobRunner.swift": ["JobRunner": lock, "JobStartGate": lock],
        "Sources/AppCore/Archive/FSEventsArchiveRootWatcher.swift": [
            "FSEventsArchiveRootWatcher": "the FSEvents stream and its callback state, confined to eventQueue",
            "DeliveryToken": lock,
        ],
        "Sources/AppCore/Archive/TestArchiveRootWatcher.swift": ["TestArchiveRootWatcher": lock],
        "Sources/AppCore/Diagnostics/CapturingDiagnostics.swift": ["CapturingDiagnostics": lock],
        "Sources/AppCore/OutputInbox/JSONOutputInboxStore.swift": [
            "RecoveryBox": "the store reads and writes the quarantine state only under the box's NSLock",
        ],
        "Sources/AppCore/Services/ExternalProcessRunning.swift": [
            "LiveProcessGroupRegistry": lock,
            "POSIXProcessExecution": "its vars only under its NSLock; the UTF-8 decoders only on ioQueue",
            "BoundedProcessData": lock,
        ],
        // Features and the app
        "Sources/FeatureAudioConverter/AudioConversionPipeline.swift": ["LockedFFmpegURL": lock],
        "Sources/FeatureAudioConverter/BatchAudioConversionUseCase.swift": ["StopAfterCurrentController": lock],
        "Sources/FeatureAudioConverter/NativeAudioConverter.swift": [
            "ConverterInputState": "state of AVAudioConverter's @Sendable input block, which the converter calls synchronously on the converting thread",
        ],
        "Sources/FeatureDownloader/YtDlpOutputCollector.swift": [
            "YtDlpOutputCollector": lock + "; it calls its two handlers with the lock held, so they must not call back into it",
        ],
        "Sources/FeatureDownloader/DownloadStallMonitor.swift": ["DownloadStallMonitor": lock],
        "Sources/FeatureStemSeparation/DemucsMLXBackend.swift": ["DemucsMLXBackend": lock, "DemucsProgressTracker": lock],
        "Sources/FeatureArchiveBrowser/ArchiveCatalogCoordinator.swift": ["SongMetadataIntegrityState": lock],
        "Sources/NikoMusicHub/RecorderOutputInboxSmoke.swift": [
            "RecorderSmokeCapturePort": "a DEBUG smoke double; the take writes its state off the main actor while the smoke polls it, so " + lock,
        ],
        "Sources/NikoMusicHub/Settings/ProjectVaultSettingsView.swift": [
            "KeepLocalReviewClearanceBox": "lane C file, revisit after merge: the store runs the save closure synchronously on the calling thread",
        ],
        // FeatureAudioRecorder: the capture path. Read on 2026-11-09, every access guarded; listed, not changed.
        "Sources/FeatureAudioRecorder/AudioRecorderFeature.swift": [
            "Session": "recorder, listed only: its one var is @MainActor; it could be a @MainActor class with a nonisolated init, like the other tools' sessions",
        ],
        "Sources/FeatureAudioRecorder/CoreAudioTapAdapter.swift": [
            "CoreAudioTapAdapter": "recorder: state only under stateLock",
            "RecordingContext": "recorder: " + lock,
            "StopFlight": "recorder, listed only: one let of a Sendable Task, so it could be a checked Sendable",
        ],
        "Sources/FeatureAudioRecorder/RecorderPCMWriterPipeline.swift": [
            "RecorderPCMWriterPipeline": "recorder: the AVAudioConverter, formats and take state only under its NSLock; IO queues call accept",
            "RecorderConverterInputState": "recorder: state of AVAudioConverter's input block, called synchronously on the IO thread under the pipeline's lock",
            "RecorderSessionDiagnostics": "recorder: " + lock,
        ],
        "Sources/FeatureAudioRecorder/ResilientSystemAudioRecordingSession.swift": [
            "RecorderBackendCallbacks": "recorder: onPCM is not @Sendable (it borrows the IO cycle's buffers synchronously); listed only, it could be @Sendable",
            "RecorderReadinessGate": "recorder: " + lock,
        ],
        "Sources/FeatureAudioRecorder/ScreenCaptureKitAudioSession.swift": [
            "ScreenCaptureKitAudioSession": "recorder: the SCStream and its state only under its NSLock",
        ],
        "Sources/FeatureAudioRecorder/SystemAudioProcessTapSession.swift": [
            "SystemAudioProcessTapSession": "recorder: CoreAudio IDs and listener blocks under lifecycleLock, capture state under stateLock",
            "ProcessTapObjectCell": "recorder: " + lock,
        ],
        "Sources/FeatureAudioRecorder/SystemAudioTapInputLayout.swift": [
            "SystemAudioTapInputSelector": "recorder: an AudioBufferList it rewrites each IO cycle, used only on the session's serial IO queue",
        ],
        "Sources/FeatureAudioRecorder/WAVRecorderWriter.swift": [
            "WAVRecorderWriter": "recorder: the AVAudioFile and counters only under its NSLock",
        ],
        "Sources/FeatureAudioRecorder/SystemAudioCapturePermissionProbe.swift": [
            "ProbeEvidenceRecorder": "recorder probe: " + lock,
            "ProbeToneLatch": "recorder probe: " + lock,
            "ProbeOutcomeGate": "recorder probe: " + lock,
            "MutedSelfProcessTap": "recorder probe: its vars under its NSLock; HAL calls on its private queue",
            "TapStopRace": "recorder probe: " + lock,
            "ReferenceToneEngine": "recorder probe: the engine and its renderer only under its NSLock",
            "ToneRenderReporter": "recorder probe: " + lock,
            "ProbePhase": "recorder probe: the render phase, set before the engine starts and then only on the render thread",
        ],
    ]

    /// `nonisolated(unsafe)` declarations that stay, per file, by name, with the reason.
    static let nonisolatedUnsafe: [String: [String: String]] = [
        "Sources/NikoMusicCore/Scanning/CPRPluginSummaryService.swift": [
            "cache": "the plug-in cache, read and written only under cacheLock",
            "accessCounter": "the cache's access stamp, read and written only under cacheLock",
        ],
        "Sources/FeatureArchiveBrowser/ArchiveBrowserViewModel.swift": [
            "objectWillChange": "the protocol requirement is nonisolated and ObservableObjectPublisher is not Sendable; every send is on the main actor",
        ],
    ]

    private static let recorderImport = "recorder module, listed only: no use that needs it was found on 2026-11-09; remove it in a recorder change and let the strict build confirm"

    /// `@preconcurrency import`s that stay, per file, with the reason the compiler needs each.
    static let preconcurrencyImports: [String: [String: String]] = [
        "Sources/FeatureAudioRecorder/ScreenCaptureKitAudioSession.swift": [
            "AVFAudio": recorderImport, "CoreMedia": recorderImport, "ScreenCaptureKit": recorderImport,
        ],
        "Sources/FeatureAudioRecorder/SystemAudioCapturePermissionProbe.swift": ["AVFAudio": recorderImport],
        "Sources/FeatureAudioRecorder/ResilientSystemAudioRecordingSession.swift": ["AVFAudio": recorderImport],
        "Sources/FeatureAudioRecorder/RecorderPCMWriterPipeline.swift": ["AVFAudio": recorderImport],
        "Sources/FeatureAudioRecorder/SystemAudioProcessTapSession.swift": ["AVFAudio": recorderImport],
    ]

    /// Any `@unchecked` conformance on a type or an extension, whatever the protocol is spelled as
    /// (`Sendable`, `Swift.Sendable`, a typealias).
    static let uncheckedDeclaration =
        #"\b(?:class|struct|enum|actor|extension)\s+([A-Za-z_][\w.]*)(?:\s*<[^>{]*>)?\s*:[^{]*?@unchecked\b"#
    static let uncheckedAttribute = #"@unchecked\b"#
    static let nonisolatedUnsafePattern = #"\bnonisolated\s*\(\s*unsafe\s*\)"#
    static let nonisolatedUnsafeDeclaration =
        #"\bnonisolated\s*\(\s*unsafe\s*\)\s+(?:(?:public|private|fileprivate|internal|package|open|static|class|final|lazy|override|weak|unowned)\s+)*(?:let|var)\s+([A-Za-z_]\w*)"#
    static let preconcurrencyImport = #"@preconcurrency\s+import\s+(\w+)"#
    /// `@preconcurrency` anywhere but an import: a conformance (`extension X: @preconcurrency P`) or a declaration.
    static let preconcurrencyOutsideAnImport = #"@preconcurrency\b(?!\s+import\b)"#
    static let fileManagerDelegate = #"\bFileManagerDelegate\b"#

    private static var sources: [String] { SourceTree.swiftFiles(under: "Sources/", atLeast: 300) }

    func testEveryUncheckedSendableIsListedWithItsReason() {
        var found: [String: [String]] = [:]
        for path in Self.sources {
            let code = SourceTree.read(path, .code)
            let declarations = Self.uncheckedTypes(in: code, path: path)
            let attributes = SourceTree.matches(SourceTree.regex(Self.uncheckedAttribute), in: code, path: path)
            Self.rule.require(attributes.count == declarations.count,
                              "\(path) has \(attributes.count) `@unchecked`, \(declarations.count) of them on a type declaration the detector reads: \(attributes)")
            for (name, match) in declarations {
                found[path, default: []].append(name)
                if Self.uncheckedSendable[path]?[name] == nil {
                    Self.rule.check(["\(match) makes `\(name)` @unchecked Sendable, and the list does not name it"])
                }
            }
        }
        for (path, names) in Self.uncheckedSendable.sorted(by: { $0.key < $1.key }) {
            for name in names.keys.sorted() where !(found[path] ?? []).contains(name) {
                Self.rule.check(["\(path): `\(name)` is no longer @unchecked Sendable; remove it from uncheckedSendable"])
            }
        }
    }

    func testEveryNonisolatedUnsafeIsListedWithItsReason() {
        var found: [String: [String]] = [:]
        for path in Self.sources {
            let code = SourceTree.read(path, .code)
            let attributes = SourceTree.matches(SourceTree.regex(Self.nonisolatedUnsafePattern), in: code, path: path)
            let declarations = Self.named(Self.nonisolatedUnsafeDeclaration, in: code, path: path)
            Self.rule.require(attributes.count == declarations.count,
                              "\(path) has \(attributes.count) `nonisolated(unsafe)`, \(declarations.count) of them on a `let` or `var` the detector reads: \(attributes)")
            for (name, match) in declarations {
                found[path, default: []].append(name)
                if Self.nonisolatedUnsafe[path]?[name] == nil {
                    Self.rule.check(["\(match) makes `\(name)` nonisolated(unsafe), and the list does not name it"])
                }
            }
        }
        for (path, names) in Self.nonisolatedUnsafe.sorted(by: { $0.key < $1.key }) {
            for name in names.keys.sorted() where !(found[path] ?? []).contains(name) {
                Self.rule.check(["\(path): `\(name)` is no longer nonisolated(unsafe); remove it from nonisolatedUnsafe"])
            }
        }
    }

    func testEveryPreconcurrencyImportIsListedWithItsReason() {
        var found: [String: Set<String>] = [:]
        for match in SourceTree.matches(Self.preconcurrencyImport, in: Self.sources) {
            let module = String(match.text.split(separator: " ").last ?? "")
            found[match.path, default: []].insert(module)
            if Self.preconcurrencyImports[match.path]?[module] == nil {
                Self.rule.check(["\(match) is not listed; import the module plainly, or list it with the reason the compiler needs it"])
            }
        }
        for (path, modules) in Self.preconcurrencyImports.sorted(by: { $0.key < $1.key }) {
            for module in modules.keys.sorted() where !(found[path] ?? []).contains(module) {
                Self.rule.check(["\(path) no longer imports \(module) with @preconcurrency; remove it from preconcurrencyImports"])
            }
        }
    }

    /// A `@preconcurrency` conformance turns off the same checks as an unchecked one. `Sources/` has none.
    func testNoPreconcurrencyOutsideAnImport() {
        Self.rule.check(SourceTree.matches(Self.preconcurrencyOutsideAnImport, in: Self.sources),
                        "uses @preconcurrency on a conformance or a declaration, which turns Sendable checking off there; conform plainly, or make the type checked")
    }

    /// `SendableFileManager` vouches for a file manager only while nothing gives one a delegate; a test's
    /// `FileManager` subclass is injected into the same types, so `Tests/` counts too.
    func testNoTypeIsAFileManagerDelegate() {
        let files = Self.sources + SourceTree.swiftFiles(under: "Tests/", atLeast: 100)
        Self.rule.check(SourceTree.matches(Self.fileManagerDelegate, in: files),
                        "makes a FileManager delegate, which breaks the invariant SendableFileManager vouches for")
    }

    /// The detectors must catch the shipped mistakes, or they guard nothing.
    func testDetectorCatchesTheShippedMistakes() {
        func names(_ line: String) -> [String] {
            Self.uncheckedTypes(in: SourceLex.stripped(line), path: "").map(\.name)
        }
        // 0d3de29: the shapes the 103 sites had.
        XCTAssertEqual(names("public struct PathSafety: @unchecked Sendable {"), ["PathSafety"])
        XCTAssertEqual(names("private struct VaultSendableFileManager: @unchecked Sendable {"), ["VaultSendableFileManager"])
        XCTAssertEqual(names("public struct SQLiteSongUserMetadataStore: SongUserMetadataStoring, SongUserMetadataLoadReporting, @unchecked Sendable {"),
                       ["SQLiteSongUserMetadataStore"])
        XCTAssertEqual(names("    private final class Session: @unchecked Sendable {\n        @MainActor var viewModel: DownloaderViewModel?\n    }"), ["Session"])
        XCTAssertEqual(names("final class ScreenCaptureKitAudioSession: NSObject, @unchecked Sendable, RecorderCaptureBackend {"),
                       ["ScreenCaptureKitAudioSession"])
        XCTAssertEqual(names("private struct Job<Input: Sendable, Output: Sendable>: @unchecked Sendable {"), ["Job"])
        XCTAssertEqual(names("extension NSRegularExpression: @unchecked Sendable {}"), ["NSRegularExpression"])
        XCTAssertEqual(names("public struct PathSafety: Sendable {"), [])
        // Review of 5492e2c: two spellings that compile and named no `Sendable` after `@unchecked`.
        XCTAssertEqual(names("final class A: @unchecked Swift.Sendable { var x = 0 }"), ["A"])
        XCTAssertEqual(names("typealias S = Sendable; final class B: @unchecked S { var x = 0 }"), ["B"])
        let attribute = SourceTree.regex(Self.uncheckedAttribute)
        XCTAssertEqual(SourceTree.matches(attribute, in: "final class A: @unchecked Swift.Sendable { var x = 0 }").count, 1)
        XCTAssertEqual(SourceTree.matches(attribute, in: "typealias S = Sendable; final class B: @unchecked S { var x = 0 }").count, 1)
        XCTAssertEqual(names("/// `@unchecked`: `value` is read and written only under `lock`.\nfinal class Counter: @unchecked Sendable {"), ["Counter"])
        XCTAssertEqual(names(#"let note = "struct Fake: @unchecked Sendable {""#), [], "inside a string")
        XCTAssertEqual(names("// struct Old: @unchecked Sendable {"), [], "inside a comment")

        let unsafe = SourceTree.regex(Self.nonisolatedUnsafePattern)
        XCTAssertEqual(SourceTree.matches(unsafe, in: "private nonisolated(unsafe) static var cache: [String: CacheEntry] = [:]").count, 1)
        XCTAssertEqual(SourceTree.matches(unsafe, in: "nonisolated let id: UUID").count, 0)
        XCTAssertEqual(Self.named(Self.nonisolatedUnsafeDeclaration, in: "private nonisolated(unsafe) static var cache: [String: CacheEntry] = [:]", path: "").map(\.name),
                       ["cache"])
        XCTAssertEqual(Self.named(Self.nonisolatedUnsafeDeclaration, in: "public nonisolated(unsafe) let objectWillChange = ObservableObjectPublisher()", path: "").map(\.name),
                       ["objectWillChange"])
        XCTAssertEqual(Self.named(Self.nonisolatedUnsafeDeclaration, in: "nonisolated(unsafe) var replacement = 0", path: "").map(\.name),
                       ["replacement"], "a new site under an old site's count")

        let outsideImport = SourceTree.regex(Self.preconcurrencyOutsideAnImport)
        XCTAssertEqual(SourceTree.matches(outsideImport, in: "extension Coordinator: @preconcurrency NSWindowDelegate {}").count, 1)
        XCTAssertEqual(SourceTree.matches(outsideImport, in: "@preconcurrency protocol LegacyObserving {}").count, 1)
        XCTAssertEqual(SourceTree.matches(outsideImport, in: "@preconcurrency import AVFAudio").count, 0)

        let preconcurrency = SourceTree.regex(Self.preconcurrencyImport)
        XCTAssertEqual(SourceTree.matches(preconcurrency, in: "@preconcurrency import Sparkle").map(\.text), ["@preconcurrency import Sparkle"])
        XCTAssertEqual(SourceTree.matches(preconcurrency, in: "import Sparkle").count, 0)

        let delegate = SourceTree.regex(Self.fileManagerDelegate)
        XCTAssertEqual(SourceTree.matches(delegate, in: "final class CopyObserver: NSObject, FileManagerDelegate {").count, 1)
    }

    /// Each type declaration in `code` (already stripped of comments and strings) that is `@unchecked Sendable`.
    private static func uncheckedTypes(in code: String, path: String) -> [(name: String, match: SourceTree.Match)] {
        named(uncheckedDeclaration, in: code, path: path)
    }

    /// Each match of `pattern` in `code`, with the name its first group captures.
    private static func named(_ pattern: String, in code: String, path: String) -> [(name: String, match: SourceTree.Match)] {
        let regex = SourceTree.regex(pattern)
        let ns = code as NSString
        return regex.matches(in: code, range: NSRange(location: 0, length: ns.length)).map { result in
            let name = ns.substring(with: result.range(at: 1))
            let line = SourceTree.lineNumber(of: result.range.location, in: ns)
            let text = ns.substring(with: result.range).split(separator: "\n").first.map(String.init) ?? ""
            return (name, SourceTree.Match(path: path, line: line, text: text))
        }
    }
}
