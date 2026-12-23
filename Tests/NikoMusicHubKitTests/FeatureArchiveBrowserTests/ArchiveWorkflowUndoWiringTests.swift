@testable import NikoMusicHubKit
import CoreTestSupport
import AppKit
import Foundation
import NikoMusicCore
import SwiftUI
import XCTest

/// Regression for native Edit → Undo staying disabled after a board status
/// change. The main window is not document-based and SwiftUI's
/// `EnvironmentValues.undoManager` is get-only (nil here), so the old
/// `.environment(\.undoManager, …)` write neither compiled nor wired
/// anything. The view model owns the stack and `ArchiveWorkflowUndoBridge`
/// splices an `ArchiveWorkflowUndoChainResponder` into `window.nextResponder`
/// while this pane is the active tool. Registrations target the weak
/// `workflowUndoTarget` proxy, never the view model itself.
@MainActor
final class ArchiveWorkflowUndoWiringTests: XCTestCase {
    // MARK: - Native bridge wiring (runtime evidence, not source mirroring)

    /// Active responder exposes the owned stack through the native validation
    /// entry points and drives undo/redo through it.
    func testBridgeResponderDrivesNativeUndoValidation() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let owned = try XCTUnwrap(viewModel.metadata.effectiveUndoManager)

        let responder = ArchiveWorkflowUndoChainResponder()
        responder.viewModel = viewModel
        responder.isActive = true
        XCTAssertTrue(responder.scopedUndoManager === owned)

        let undoItem = NSMenuItem(title: "Undo", action: #selector(ArchiveWorkflowUndoChainResponder.undo(_:)), keyEquivalent: "")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(ArchiveWorkflowUndoChainResponder.redo(_:)), keyEquivalent: "")
        XCTAssertFalse(responder.validateMenuItem(undoItem))
        XCTAssertFalse(responder.validateUserInterfaceItem(undoItem))

        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(owned.canUndo)
        XCTAssertTrue(responder.scopedUndoManager === owned)
        XCTAssertTrue(responder.validateMenuItem(undoItem))
        XCTAssertTrue(responder.validateUserInterfaceItem(undoItem))

        responder.undo(nil)
        XCTAssertNil(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus)
        XCTAssertTrue(responder.validateMenuItem(redoItem))

        responder.redo(nil)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
    }

    /// Window lifecycle: attach splices `window.nextResponder` without
    /// touching the delegate; removal restores the previous chain.
    func testBridgeViewSplicesWindowChainWithoutTouchingDelegate() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let stub = StubArchiveUndoWindowDelegate()
        window.delegate = stub
        let originalNext = window.nextResponder

        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: nil, isActive: true)
        window.contentView?.addSubview(bridge)
        XCTAssertTrue(window.nextResponder === bridge.chainResponder)
        XCTAssertTrue(window.delegate === stub)
        if let originalNext {
            XCTAssertTrue(bridge.chainResponder.nextResponder === originalNext)
        } else {
            XCTAssertNil(bridge.chainResponder.nextResponder)
        }

        bridge.removeFromSuperview()
        if let originalNext {
            XCTAssertTrue(window.nextResponder === originalNext)
        } else {
            XCTAssertNil(window.nextResponder)
        }
        XCTAssertTrue(window.delegate === stub)
        XCTAssertNil(bridge.chainResponder.nextResponder)
    }

    /// `responds(to:)` gating: an inactive, text-editing, or empty-stack
    /// bridge never claims `undo:`/`redo:`, so AppKit continues past it
    /// instead of locking on and disabling the menu.
    func testBridgeResponderGatesRespondsToPreserveDownstream() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let owned = try XCTUnwrap(viewModel.metadata.effectiveUndoManager)
        let undoSel = #selector(ArchiveWorkflowUndoChainResponder.undo(_:))
        let redoSel = #selector(ArchiveWorkflowUndoChainResponder.redo(_:))

        let responder = ArchiveWorkflowUndoChainResponder()
        responder.viewModel = viewModel
        responder.isActive = false
        responder.isTextEditingOverride = false
        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(owned.canUndo)
        XCTAssertFalse(responder.responds(to: undoSel))

        responder.isActive = true
        responder.isTextEditingOverride = true
        XCTAssertFalse(responder.responds(to: undoSel))

        responder.isTextEditingOverride = false
        XCTAssertTrue(responder.responds(to: undoSel))
        XCTAssertFalse(responder.responds(to: redoSel))

        responder.undo(nil)
        XCTAssertFalse(responder.responds(to: undoSel))
        XCTAssertTrue(responder.responds(to: redoSel))
    }

    /// Native menu titles follow the stack's action name (HIG), not generic
    /// "Undo"/"Redo".
    func testBridgeValidationAppliesNativeMenuTitles() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let owned = try XCTUnwrap(viewModel.metadata.effectiveUndoManager)

        let responder = ArchiveWorkflowUndoChainResponder()
        responder.viewModel = viewModel
        responder.isActive = true
        responder.isTextEditingOverride = false
        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(owned.canUndo)

        let undoItem = NSMenuItem(title: "Undo", action: #selector(ArchiveWorkflowUndoChainResponder.undo(_:)), keyEquivalent: "")
        XCTAssertTrue(responder.validateMenuItem(undoItem))
        XCTAssertEqual(undoItem.title, owned.undoMenuItemTitle)
        XCTAssertTrue(undoItem.title.contains("Change Workflow Status"))

        responder.undo(nil)
        let redoItem = NSMenuItem(title: "Redo", action: #selector(ArchiveWorkflowUndoChainResponder.redo(_:)), keyEquivalent: "")
        XCTAssertTrue(responder.validateMenuItem(redoItem))
        XCTAssertEqual(redoItem.title, owned.redoMenuItemTitle)
    }

    /// A real text view before the bridge keeps its own undo: the bridge
    /// yields (no claim) and the AppKit target is not the bridge.
    func testTextEditingYieldsAppTargetToFieldEditor() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        _ = try XCTUnwrap(viewModel.metadata.effectiveUndoManager)
        guard let app = NSApp else { XCTFail("NSApp is nil in test host"); return }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: viewModel, isActive: true)
        window.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
        window.contentView?.addSubview(textView)

        window.makeKeyAndOrderFront(nil)
        _ = window.makeFirstResponder(textView)

        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(viewModel.metadata.effectiveUndoManager?.canUndo == true) // plain NSWindow supplies its own manager, which the bridge binds
        // Bridge sees the real firstResponder (no override) and yields.
        bridge.chainResponder.isTextEditingOverride = nil
        XCTAssertNil(bridge.chainResponder.scopedUndoManager)

        let undoSel = #selector(ArchiveWorkflowUndoChainResponder.undo(_:))
        XCTAssertFalse(bridge.chainResponder.responds(to: undoSel))
        let target = app.target(forAction: undoSel, to: nil, from: nil)
        XCTAssertTrue((target as AnyObject?) !== bridge.chainResponder)
    }

    /// Reparent + intervening-responder safety: moving windows restores the
    /// old chain and preserves any responder spliced around the bridge.
    func testBridgeReparentAndInterveningDetachPreserveChain() throws {
        let windowA = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let windowB = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { windowA.orderOut(nil); windowB.orderOut(nil) }
        let originalA = windowA.nextResponder
        let originalB = windowB.nextResponder

        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: nil, isActive: true)
        windowA.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        XCTAssertTrue(windowA.nextResponder === bridge.chainResponder)
        XCTAssertTrue(bridge.chainResponder.hostWindow === windowA)

        // Reparent via remove/add (any window change detaches first).
        bridge.removeFromSuperview()
        if let originalA {
            XCTAssertTrue(windowA.nextResponder === originalA)
        } else {
            XCTAssertNil(windowA.nextResponder)
        }
        windowB.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        XCTAssertTrue(windowB.nextResponder === bridge.chainResponder)
        XCTAssertTrue(bridge.chainResponder.hostWindow === windowB)

        // Another responder splices between window and bridge; detach must
        // excise the bridge without severing the intervening link.
        let intervening = NSResponder()
        let downstream = bridge.chainResponder.nextResponder
        intervening.nextResponder = bridge.chainResponder
        windowB.nextResponder = intervening
        bridge.detach()
        XCTAssertTrue(windowB.nextResponder === intervening)
        if let downstream {
            XCTAssertTrue(intervening.nextResponder === downstream)
        } else {
            XCTAssertNil(intervening.nextResponder)
        }
        XCTAssertNil(bridge.chainResponder.nextResponder)
        XCTAssertNil(bridge.chainResponder.hostWindow)
        // The bridge captured window B's pre-attach downstream, so excising
        // it restores exactly that (no leak into window A).
        if let originalB {
            XCTAssertTrue(downstream === originalB)
        } else {
            XCTAssertNil(downstream)
        }
    }

    /// Deactivation scrubs this pane's registrations from the window manager:
    /// after `sync(isActive: false)` the window cannot undo and its `undo:`
    /// leaves the card status untouched (no invisible cross-tool revert).
    func testDeactivationViaSyncClearsWindowUndoActions() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let owned = viewModel.metadata.ownedUndoManager

        let window = StubUndoWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: viewModel, isActive: true)
        window.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        XCTAssertTrue(viewModel.metadata.boundWindowUndoManager === window.stubUndoManager)

        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
        XCTAssertTrue(window.stubUndoManager.canUndo)
        XCTAssertFalse(owned.canUndo)

        closeEventUndoGroup(of: window.stubUndoManager)
        bridge.sync(viewModel: viewModel, isActive: false)
        XCTAssertNil(viewModel.metadata.boundWindowUndoManager)
        XCTAssertFalse(window.undoManager!.canUndo)

        window.undo(nil)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
    }

    /// `detach()` (window removal path) scrubs this pane's registrations too.
    func testDetachClearsWindowUndoActions() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let viewModel = fixture.viewModel(runtime: try fixture.runtime())
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })

        let window = StubUndoWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: viewModel, isActive: true)
        window.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        XCTAssertTrue(viewModel.metadata.boundWindowUndoManager === window.stubUndoManager)

        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(window.stubUndoManager.canUndo)

        closeEventUndoGroup(of: window.stubUndoManager)
        bridge.detach()
        XCTAssertNil(viewModel.metadata.boundWindowUndoManager)
        XCTAssertFalse(window.undoManager!.canUndo)

        window.undo(nil)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
    }

    /// View-model swap: the previous view model's actions are removed from
    /// the window manager when the bridge moves to a second view model.
    func testViewModelSwapClearsPreviousWindowUndoActions() async throws {
        let fixture = try FriendsWorkflowFixture()
        defer { fixture.cleanup() }
        let runtime = try fixture.runtime()
        let viewModel = fixture.viewModel(runtime: runtime)
        await viewModel.scan()
        let song = try XCTUnwrap(viewModel.songs.first { $0.originalFolderName == fixture.project.lastPathComponent })
        let second = fixture.viewModel(runtime: runtime)

        let window = StubUndoWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        let bridge = ArchiveWorkflowUndoBridgeView(viewModel: viewModel, isActive: true)
        window.contentView?.addSubview(bridge)
        bridge.attachIfNeeded()
        XCTAssertTrue(viewModel.metadata.boundWindowUndoManager === window.stubUndoManager)

        viewModel.metadata.applyWorkflowStatus(.prod, for: song)
        XCTAssertTrue(window.stubUndoManager.canUndo)

        closeEventUndoGroup(of: window.stubUndoManager)
        bridge.sync(viewModel: second, isActive: true)
        XCTAssertNil(viewModel.metadata.boundWindowUndoManager)
        XCTAssertTrue(second.metadata.boundWindowUndoManager === window.stubUndoManager)
        XCTAssertFalse(window.undoManager!.canUndo)

        window.undo(nil)
        XCTAssertEqual(viewModel.songs.first(where: { $0.id == song.id })?.workflowStatus, .prod)
    }

    /// UndoManager (groupsByEvent) keeps a registration in an open group until
    /// the run loop pass ends; `removeAllActions(withTarget:)` ignores open groups.
    /// Live, a tool switch is always a later event, so end the event's pass here:
    /// one pass that waits for nothing. Only the run loop's own observer may close
    /// that group; `endUndoGrouping()` here makes the observer throw later.
    private func closeEventUndoGroup(of manager: UndoManager) {
        XCTAssertEqual(manager.groupingLevel, 1, "the registration opened the event's group")
        RunLoop.current.run(mode: .default, before: .distantPast)
        XCTAssertEqual(manager.groupingLevel, 0, "the end of the pass closed the event's group")
    }
}

private final class StubArchiveUndoWindowDelegate: NSObject, NSWindowDelegate {}

/// Mimics SwiftUI's private `AppKitWindow` undo behavior with a real
/// `NSWindow.undoManager`: the window answers `undo:`/`redo:` itself from
/// its own manager and validates menu items against it. Lets headless tests
/// exercise the window-manager binding end behavior without relying on
/// `NSApp.target(forAction:)` key-window resolution (nil headless) or on the
/// bridge classname (live, the target legitimately stays the window).
private final class StubUndoWindow: NSWindow {
    let stubUndoManager = UndoManager()

    override var undoManager: UndoManager? { stubUndoManager }

    @objc func undo(_ sender: Any?) {
        stubUndoManager.undo()
    }

    @objc func redo(_ sender: Any?) {
        stubUndoManager.redo()
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(StubUndoWindow.undo(_:)) {
            guard stubUndoManager.canUndo else { return false }
            menuItem.title = stubUndoManager.undoMenuItemTitle
            return true
        }
        if menuItem.action == #selector(StubUndoWindow.redo(_:)) {
            guard stubUndoManager.canRedo else { return false }
            menuItem.title = stubUndoManager.redoMenuItemTitle
            return true
        }
        return super.validateMenuItem(menuItem)
    }
}
