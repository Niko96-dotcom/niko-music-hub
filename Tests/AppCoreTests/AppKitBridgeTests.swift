import AppKit
import SwiftUI
import XCTest
@testable import AppCore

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

}
