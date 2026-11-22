import AppKit
import SwiftUI
import XCTest
@testable import NikoMusicHubKit

/// Contract for the SwiftUI → AppKit bridges: SwiftUI owns the state, AppKit
/// objects stay inside the representable, and no window is held globally.
final class AppKitBridgeTests: XCTestCase {
    @MainActor
    func testVisualEffectViewMirrorsSwiftUIValuesOnly() {
        let active = HubVisualEffectView(material: .sidebar, blending: .behindWindow, isActive: true)
        let view = NSVisualEffectView()
        view.state = .followsWindowActiveState

        active.apply(to: view)
        XCTAssertEqual(view.material, .sidebar)
        XCTAssertEqual(view.blendingMode, .behindWindow)
        XCTAssertEqual(view.state, .active, "Active state comes from controlActiveState, not from the window")

        // Re-applying the same values is a no-op (LAUNCH-HANG guard).
        active.apply(to: view)
        XCTAssertEqual(view.state, .active)

        HubVisualEffectView(material: .sidebar, blending: .behindWindow, isActive: false).apply(to: view)
        XCTAssertEqual(view.state, .inactive)
    }

    @MainActor
    func testSheetAttachmentAllowsQuitWithoutChangingItsFrame() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 440), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.preventsApplicationTerminationWhenModal = true
        let originalFrame = window.frame
        let bridge = HubSheetTerminationView()

        window.contentView?.addSubview(bridge)

        XCTAssertFalse(window.preventsApplicationTerminationWhenModal)
        XCTAssertEqual(window.frame, originalFrame)
    }
}
