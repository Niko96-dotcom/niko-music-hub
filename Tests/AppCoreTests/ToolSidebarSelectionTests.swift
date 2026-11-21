import AppCore
import SwiftUI
import XCTest

final class ToolSidebarSelectionTests: XCTestCase {
    func testSelectedToolSpeaksSelectedNotShortLabel() {
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: true), "Selected")
        XCTAssertEqual(ToolSidebarSelection.accessibilityValue(isSelected: false), "")
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: true), .isSelected)
        XCTAssertEqual(ToolSidebarSelection.accessibilityTraits(isSelected: false), [])
    }

    func testArrowDownCyclesRegistryMetadataAndSkipsHelperTools() throws {
        let registry = try ToolRegistry(features: [
            StubSidebarFeature(id: "archive-browser", displayName: "Archive Browser"),
            StubSidebarFeature(id: "bpm-tapper", displayName: "BPM Tapper"),
            StubSidebarFeature(id: "settings", displayName: "Settings"),
        ])

        XCTAssertFalse(registry.metadata.contains { $0.displayName == "Helper Tools" })

        XCTAssertEqual(
            ToolSidebarSelection.move(
                direction: .down,
                metadata: registry.metadata,
                selectedID: ToolFeatureID("archive-browser")
            ),
            ToolFeatureID("bpm-tapper")
        )
        XCTAssertEqual(
            ToolSidebarSelection.move(
                direction: .down,
                metadata: registry.metadata,
                selectedID: ToolFeatureID("settings")
            ),
            ToolFeatureID("archive-browser")
        )
        XCTAssertEqual(
            ToolSidebarSelection.move(
                direction: .up,
                metadata: registry.metadata,
                selectedID: ToolFeatureID("archive-browser")
            ),
            ToolFeatureID("settings")
        )
        XCTAssertEqual(
            ToolSidebarSelection.move(
                direction: .down,
                metadata: registry.metadata,
                selectedID: nil
            ),
            ToolFeatureID("archive-browser")
        )
    }
}

private struct StubSidebarFeature: ToolFeature {
    let metadata: ToolMetadata

    init(id: ToolFeatureID, displayName: String) {
        metadata = ToolMetadata(
            id: id,
            displayName: displayName,
            shortLabel: displayName,
            systemImage: "hammer",
            section: .declared(by: id)
        )
    }

    @MainActor
    func makeView(context: ToolContext) -> AnyView {
        AnyView(EmptyView())
    }
}
