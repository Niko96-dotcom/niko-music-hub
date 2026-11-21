@testable import AppCore
import AppKit
import CoreTestSupport
import SwiftUI
import XCTest

/// `HubInspectorPage` binds a page's Return and Esc keys (design contract §4).
@MainActor
final class HubInspectorPageKeysTests: XCTestCase {
    func testOnlyAnEnabledKeyIsInstalled() {
        XCTAssertEqual(HubPageKey.installed(HubPageKey("Convert") {}, onVisiblePage: true)?.title, "Convert")
        XCTAssertNil(HubPageKey.installed(HubPageKey("Stop After This File", isEnabled: false) {}, onVisiblePage: true))
        XCTAssertNil(HubPageKey.installed(nil, onVisiblePage: true))
    }

    /// The shell keeps a page you left mounted (opacity 0); its keys must not stay bound.
    func testAPageYouLeftInstallsNoKey() {
        XCTAssertNil(HubPageKey.installed(HubPageKey("Convert") {}, onVisiblePage: false))
        XCTAssertNil(HubPageKey.installed(HubPageKey("Stop") {}, onVisiblePage: false))
    }

    func testInstalledKeyRunsThePagesAction() {
        var ran = 0
        HubPageKey.installed(HubPageKey("Start Separation") { ran += 1 }, onVisiblePage: true)?.perform()
        XCTAssertEqual(ran, 1)
    }

    /// AppKit never offers a plain Esc to the Edit ▸ Cancel menu item while the window
    /// is key; the key goes to the window (`sendEvent` here). On the WAV Converter the
    /// first Esc asked for the soft stop, which unbinds the page's cancel key, and the
    /// second Esc then did nothing: the file ran to its end (live check, 2026-10-24).
    /// The page binds the shell's Esc once its own cancel key is disabled.
    func testEscAfterThePagesCancelKeyIsDisabledCancelsWhatEditCancelCancels() async throws {
        let fixture = EscapeFixture()
        let page = SoftStopPage()
        let window = try await fixture.host(page)
        defer { window.close() }

        // A key's button runs its action inside `sendEvent`; the test of a page you left relies on it.
        window.sendEvent(try escapeKey(in: window))
        XCTAssertTrue(page.stopRequested, "the first Esc runs the page's enabled cancel key")
        XCTAssertEqual(fixture.cancels.count, 0, "the page's cancel key takes Esc before the shell")

        try await page.rendered.wait("the page rendering without its cancel key", times: 2)
        window.sendEvent(try escapeKey(in: window))
        try await fixture.cancels.wait("the second Esc cancelling the job")
        XCTAssertEqual(fixture.cancels.count, 1, "the second Esc cancels the tool's job, as Edit ▸ Cancel does")
    }

    func testEscOnAPageYouLeftLeavesTheJobRunning() async throws {
        let fixture = EscapeFixture()
        let window = try await fixture.host(SoftStopPage(stopRequested: true), onVisiblePage: false)
        defer { window.close() }

        window.sendEvent(try escapeKey(in: window))
        // A key's button runs its action inside `sendEvent` (the test above checks it), so a
        // cancel would have come by now.
        XCTAssertEqual(fixture.cancels.count, 0, "only the visible page binds the shell's Esc")
    }

    private func escapeKey(in window: NSWindow) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53
        ))
    }
}

/// A converter-like tool pane with one running job, as the shell mounts it.
@MainActor
private final class EscapeFixture {
    /// Signalled for each cancel of the fixture's job.
    let cancels = TestEvent()
    let center = ShellJobStatusCenter(jobRunner: JobRunner())
    let tool = ToolMetadata(id: "escape-fixture", displayName: "Fixture", shortLabel: "Fixture",
                            systemImage: "circle", handlesEscape: true)

    init() {
        let cancels = cancels
        let jobID = ShellJobExtraSourceID.converter.rawValue
        center.setExtraJob(
            sourceID: .converter,
            status: ShellJobStatus(id: jobID, title: "Song.wav", cancelActionID: jobID,
                                   sourceToolID: tool.id, cancelTarget: .conversion),
            cancel: { cancels.signal() }
        )
    }

    /// Returns once the hosted page has rendered, and so has bound its keys.
    func host(_ page: SoftStopPage, onVisiblePage: Bool = true) async throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SoftStopPageView(page: page)
            .environment(\.hubToolIsActive, onVisiblePage)
            .environment(\.hubShellEscape, HubShellEscape(jobStatusCenter: center, tool: tool)))
        window.makeKeyAndOrderFront(nil)
        try await page.rendered.wait("the hosted page's first render")
        return window
    }
}

/// The converter's "Stop After This File": enabled until it is asked for.
@MainActor
private final class SoftStopPage: ObservableObject {
    @Published private(set) var stopRequested: Bool
    /// Signalled after each render of the page's stop state, the first included.
    let rendered = TestEvent()

    init(stopRequested: Bool = false) {
        self.stopRequested = stopRequested
    }

    func requestStop() {
        stopRequested = true
    }
}

private struct SoftStopPageView: View {
    @ObservedObject var page: SoftStopPage

    var body: some View {
        HubInspectorPage(
            header: { Text("Fixture") },
            live: { EmptyView() },
            primary: { Color.clear },
            list: { EmptyView() },
            inspector: { EmptyView() },
            action: { Text("Convert") },
            cancelKey: HubPageKey("Stop After This File", isEnabled: !page.stopRequested) { page.requestStop() }
        )
        .onChange(of: page.stopRequested, initial: true) { page.rendered.signal() }
    }
}
