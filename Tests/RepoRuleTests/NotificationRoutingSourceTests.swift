import XCTest

/// A command or view reaches another view through an owner handed in by initializer: a one-shot value on
/// `QuickAccessRouter`, an intent on the archive's page model, or the focused scene value the pane publishes.
/// A `NotificationCenter` name hides both ends: nothing in an initializer says who sends the command or who
/// acts on it, and a receiver that is not mounted drops it without a trace. Four app-defined names shipped that
/// way (Find's search focus, New Song Draft, Show Versions and the Dock reveal; replaced on 2026-11-09).
/// Observing a system notification (AppKit windows, the audio engine) stays allowed: the system owns that name.
/// AGENTS.md row "Explicit requests"; docs/architecture.md § SwiftUI state ownership.
final class NotificationRoutingSourceTests: XCTestCase {
    static let rule = RepoRule(
        name: "Explicit requests",
        why: "A notification name hides who sends a command and who acts on it; four app-defined names carried commands between views",
        see: "AGENTS.md row \"Explicit requests\"; docs/architecture.md § SwiftUI state ownership; docs/architecture-map.md gap 11",
        fix: "Hand the request to an owner that exists, by initializer: a one-shot value on QuickAccessRouter, an intent on the archive's page model, or the pane's focused scene value"
    )

    /// Each file that may define a notification name, with its reason.
    static let allowedNames: [String: String] = [
        "Sources/AppCore/OutputInbox/OutputInboxNotifications.swift":
            "the Output Inbox store's own change signal, not a command: each store posts it with its storage URL, and "
            + "tool pages read it only through ToolRecentOutputs (AGENTS.md row \"Recent outputs.\")",
    ]

    /// Each file that may post a notification, with its reason.
    static let allowedPosts: [String: String] = [
        "Sources/AppCore/OutputInbox/JSONOutputInboxStore.swift":
            "the inbox store posts its own change signal after a write (allowedNames)",
    ]

    func testNoAppDefinedNotificationNamesUnderSources() {
        let found = SourceTree.matches(Self.namePattern, in: SourceTree.swiftFiles(under: "Sources/", atLeast: 300))
        Self.rule.check(found.filter { Self.allowedNames[$0.path] == nil }, "defines a notification name")
        for path in Self.allowedNames.keys.sorted() where !found.contains(where: { $0.path == path }) {
            Self.rule.check(["\(path) no longer defines a notification name; remove it from allowedNames"])
        }
    }

    /// Posting is the sending half of the same route; a post of a system name or of a name built at the call
    /// site would carry a command just as well.
    func testOnlyTheInboxStorePostsANotification() {
        let found = SourceTree.matches(Self.postPattern, in: SourceTree.swiftFiles(under: "Sources/", atLeast: 300))
        Self.rule.check(found.filter { Self.allowedPosts[$0.path] == nil }, "posts a notification")
        for path in Self.allowedPosts.keys.sorted() where !found.contains(where: { $0.path == path }) {
            Self.rule.check(["\(path) no longer posts a notification; remove it from allowedPosts"])
        }
    }

    /// The detectors must catch the shipped names and posts, or they guard nothing.
    func testDetectorCatchesTheShippedNames() {
        let names = SourceTree.regex(Self.namePattern)
        let posts = SourceTree.regex(Self.postPattern)
        func hits(_ regex: NSRegularExpression, _ line: String) -> Int {
            SourceTree.matches(regex, in: SourceLex.stripped(line)).count
        }
        let shippedNames = [
            #"static let revealNotification = Notification.Name("NikoMusicHub.revealMainWindow")"#,
            "public extension Notification.Name {",
            "extension Notification.Name {",
            #"static let x = NSNotification.Name(rawValue: "x")"#,
            #"static let x = Notification.Name.init("x")"#,
            #"static let x: Notification.Name = .init("x")"#,
            // A ready-made value posted elsewhere (`center.post(note)`) is caught where it is built.
            "let note = Notification(name: .archiveThing, object: nil)",
            #"let note = NSNotification(name: .init("x"), object: nil)"#,
            "typealias Route = Notification.Name",
            "public typealias Route = NSNotification.Name",
        ]
        for line in shippedNames {
            XCTAssertGreaterThan(hits(names, line), 0, "Name detector misses: \(line)")
        }
        let shippedPosts = [
            "NotificationCenter.default.post(name: .archiveNewSongDraftRequested, object: nil)",
            "center.post(name: revealNotification, object: nil)",
            #"NotificationCenter.default.post(Notification(name: .init("x")))"#,
            #"DistributedNotificationCenter.default().postNotificationName(.init("x"), object: nil)"#,
        ]
        for line in shippedPosts {
            XCTAssertGreaterThan(hits(posts, line), 0, "Post detector misses: \(line)")
        }
        let allowed = [
            "notificationCenter.publisher(for: Notification.Name.AVAudioEngineConfigurationChange)",
            "NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)",
            ".onReceive(router.$archiveSearchFocus.dropFirst()) { _ in",
            "func applicationWillTerminate(_ notification: Notification) {",
            "AccessibilityNotification.LayoutChanged().post()",
            #"// extension Notification.Name { static let x = Notification.Name("x") }"#,
            "typealias Completion = (Notification) -> Void",
            "let note: Notification = event",
        ]
        for line in allowed {
            XCTAssertEqual(hits(names, line) + hits(posts, line), 0, "Detector flags allowed code: \(line)")
        }
    }

    /// `Notification.Name(…)`, `Notification.Name.init(…)`, `: Notification.Name = .init`, an
    /// `extension Notification.Name`, a `typealias` for it, and a `Notification(name:` value (with or
    /// without `NS`), which a `post(_:)` elsewhere could send.
    private static let namePattern = #"\b(?:NS)?Notification\.Name\s*(?:\.init\s*)?\(|:\s*(?:NS)?Notification\.Name\s*=\s*\.init\b|\bextension\s+(?:NS)?Notification\.Name\b|\btypealias\s+\w+\s*=\s*(?:NS)?Notification\.Name\b|\b(?:NS)?Notification\s*(?:\.init\s*)?\(\s*name\s*:"#

    /// `post(name:`, `post(Notification(`, `postNotificationName(`.
    private static let postPattern = #"\.post\s*\(\s*(?:name\s*:|Notification\s*\()|\.postNotificationName\s*\("#
}
