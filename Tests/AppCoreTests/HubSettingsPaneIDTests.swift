import AppCore
import XCTest

@MainActor
final class HubSettingsPaneIDTests: XCTestCase {
    func testPaneOrder() {
        XCTAssertEqual(HubSettingsPane.allCases.count, 5)
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.self),
            [.general, .archive, .vault, .helpers, .updates]
        )
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.title),
            ["General", "Archive", "Vault", "Helpers", "Updates"]
        )
        XCTAssertEqual(
            HubSettingsPane.allCases.map(\.systemImage),
            [
                "gearshape",
                "music.note.house",
                "archivebox",
                "wrench.and.screwdriver",
                "arrow.triangle.2.circlepath",
            ]
        )
        XCTAssertEqual(HubSettingsPane.allCases.map(\.id), HubSettingsPane.allCases.map(\.rawValue))
    }

    func testOpenSettingsPaneDoesNotSelectATool() {
        let router = QuickAccessRouter()
        router.requestSettingsPane(.helpers)
        XCTAssertEqual(router.openSettingsPane, .helpers)
        XCTAssertNil(router.toolRequest)
        XCTAssertFalse(router.revealOutputInbox)
    }

    func testClearOpenSettingsPaneResetsPendingPane() {
        let router = QuickAccessRouter()
        router.requestSettingsPane(.vault)
        router.clearOpenSettingsPane()
        XCTAssertNil(router.openSettingsPane)
    }

    func testOpenSettingsHelpersRequestsHelpersPaneWithoutSelectingATool() {
        let router = QuickAccessRouter()
        router.openSettingsHelpers()
        XCTAssertEqual(router.openSettingsPane, .helpers)
        XCTAssertNil(router.toolRequest)
        XCTAssertFalse(router.revealOutputInbox)
    }

}
