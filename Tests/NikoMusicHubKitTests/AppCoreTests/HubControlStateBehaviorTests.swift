import NikoMusicHubKit
import AppKit
import SwiftUI
import XCTest

@MainActor
final class HubControlStateBehaviorTests: XCTestCase {

    func testCardStatesHostWithoutCrash() {
        for state in HubDesignSystem.ControlState.allCases {
            hostView(
                Text("Test").padding().hubCard(state: state),
                size: CGSize(width: 160, height: 48)
            )
        }
    }

    // MARK: A11Y-07: Reduce Motion zeroes duration

    /// A11Y-07: Motion.duration returns 0 when Reduce Motion is on, and the token's duration when it is off.
    func testReduceMotionZeroesEveryDuration() {
        let cases: [(token: HubDesignSystem.Motion.DurationTier, name: String, normal: Double)] = [
            (.short, "short", 0.15),
            (.medium, "medium", 0.25),
            (.long, "long", 0.40),
        ]
        for testCase in cases {
            XCTAssertEqual(
                HubDesignSystem.Motion.duration(testCase.token, reduceMotion: true), 0,
                "Motion.duration(.\(testCase.name), reduceMotion: true) must be 0 (A11Y-07)"
            )
            XCTAssertEqual(
                HubDesignSystem.Motion.duration(testCase.token, reduceMotion: false), testCase.normal,
                "Motion.duration(.\(testCase.name), reduceMotion: false) must be \(testCase.normal) (A11Y-07)"
            )
        }
    }

}

@MainActor
private func hostView<V: View>(_ view: V, size: CGSize) {
    let controller = NSHostingController(rootView: view.frame(width: size.width, height: size.height))
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: NSSize(width: size.width, height: size.height)),
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.contentView = controller.view
    controller.view.layoutSubtreeIfNeeded()
}
