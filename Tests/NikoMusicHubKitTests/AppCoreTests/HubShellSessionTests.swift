import NikoMusicHubKit
import HubTestSupport
import SwiftUI
import XCTest

@MainActor
final class HubShellSessionTests: XCTestCase {
    func testToggleSidebarPersistsToolsVisibleKey() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        XCTAssertTrue(session.showToolSidebar)
        XCTAssertNil(store.bool(forKey: HubShellSession.toolsVisibleKey))

        session.setToolSidebarVisible(false)
        XCTAssertFalse(session.showToolSidebar)
        XCTAssertEqual(store.bool(forKey: "hub.shell.panels.toolsVisible"), false)

        session.toggleToolSidebar()
        XCTAssertTrue(session.showToolSidebar)
        XCTAssertEqual(store.bool(forKey: "hub.shell.panels.toolsVisible"), true)

        let reloaded = HubShellSession(preferences: store)
        XCTAssertTrue(reloaded.showToolSidebar)
    }

    func testToggleInboxPersistsInboxVisibleKey() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        XCTAssertFalse(session.showOutputInbox)
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: "hub.shell.panels.inboxVisible"), false)

        session.setOutputInboxVisible(true)
        XCTAssertTrue(session.showOutputInbox)
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: "hub.shell.panels.inboxVisible"), true)

        session.toggleOutputInbox()
        XCTAssertFalse(session.showOutputInbox)
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: "hub.shell.panels.inboxVisible"), false)

        session.toggleOutputInbox()
        let reloaded = HubShellSession(preferences: store)
        XCTAssertTrue(reloaded.showOutputInbox)
        XCTAssertTrue(reloaded.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)
    }

    func testCompactHideDoesNotPersistUserPreference() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        session.setOutputInboxVisible(true)
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertTrue(session.inboxEffectiveVisible)
        XCTAssertTrue(session.showToolSidebar)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)

        session.applyWindowWidth(900)
        XCTAssertFalse(session.inboxEffectiveVisible)
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertTrue(session.showToolSidebar)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)

        session.applyWindowWidth(HubShellSession.compactInboxCollapseWidth)
        XCTAssertTrue(session.inboxEffectiveVisible)
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)

        session.applyWindowWidth(1280)
        XCTAssertTrue(session.inboxEffectiveVisible)
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)

        let reloaded = HubShellSession(preferences: store)
        XCTAssertTrue(reloaded.inboxUserWantsVisible)
        XCTAssertTrue(reloaded.inboxEffectiveVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), true)
    }

    func testUserHideStaysHiddenAfterWiden() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        session.setOutputInboxVisible(true)
        session.applyWindowWidth(1280)
        XCTAssertTrue(session.inboxEffectiveVisible)

        session.setOutputInboxVisible(false)
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertFalse(session.inboxEffectiveVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), false)

        session.applyWindowWidth(900)
        XCTAssertFalse(session.inboxEffectiveVisible)
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), false)

        session.applyWindowWidth(1400)
        XCTAssertFalse(session.inboxEffectiveVisible)
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), false)
    }

    func testToggleInboxWhileNarrowFlipsIntentNotEffectiveState() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        session.setOutputInboxVisible(true)
        session.applyWindowWidth(900)
        // Narrow: intent on, column auto-hidden. The toggle (and its label) act
        // on intent, so pressing it must switch intent off — never re-assert on.
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertFalse(session.showOutputInbox)

        session.toggleOutputInbox()
        XCTAssertFalse(session.inboxUserWantsVisible)
        XCTAssertFalse(session.showOutputInbox)

        session.toggleOutputInbox()
        XCTAssertTrue(session.inboxUserWantsVisible)
        XCTAssertFalse(session.showOutputInbox)

        session.applyWindowWidth(1280)
        XCTAssertTrue(session.showOutputInbox)
        XCTAssertTrue(session.inboxUserWantsVisible)
    }

    func testShowMenuBarExtraDefaultsOnWithoutSettingsStore() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)
        XCTAssertTrue(session.showMenuBarExtra)
    }

    func testShowMenuBarExtraLoadsFalseFromSettingsStore() throws {
        let prefs = try makeIsolatedStore()
        let suiteName = "HubShellSessionExtra.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        let settings = UserDefaultsSettingsStore(userDefaults: defaults)
        try settings.updateSettings { $0.showMenuBarExtra = false }
        let session = HubShellSession(
            preferences: prefs,
            settingsStore: settings,
            appSettings: AppSettingsObserver(store: settings)
        )
        XCTAssertFalse(session.showMenuBarExtra)

        session.setShowMenuBarExtra(true)
        XCTAssertTrue(session.showMenuBarExtra)
        XCTAssertTrue(try settings.loadSettings().showMenuBarExtra)
    }

    func testShowMenuBarExtraKeepsLiveStateWhenSaveFails() throws {
        let session = HubShellSession(
            preferences: InMemoryPreferenceStore(),
            settingsStore: FixedSettingsStore(saveFails: true)
        )
        XCTAssertTrue(session.showMenuBarExtra)

        session.setShowMenuBarExtra(false)
        XCTAssertTrue(session.showMenuBarExtra)
        XCTAssertTrue(session.menuBarExtra.isInserted)
    }

    func testRestoreSelectedToolID() throws {
        let store = InMemoryPreferenceStore()

        let session = HubShellSession(preferences: store)
        XCTAssertNil(session.selectedToolID)
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), false)

        session.setSelectedToolID(.downloader)
        XCTAssertEqual(session.selectedToolID, .downloader)
        XCTAssertEqual(store.string(forKey: HubShellSession.selectedToolIDKey), "downloader")
        XCTAssertEqual(store.bool(forKey: HubShellSession.inboxVisibleKey), false)

        let relaunch = HubShellSession(preferences: store)
        let restored = relaunch.restoreSelectedToolID(environment: [:])
        XCTAssertEqual(restored, .downloader)
        XCTAssertEqual(relaunch.selectedToolID, .downloader)

        // The old Settings sidebar row stored "settings"; it restores the Archive Browser.
        store.set("settings", forKey: HubShellSession.selectedToolIDKey)
        XCTAssertEqual(session.selectedToolID, .downloader)

        let afterSettings = HubShellSession(preferences: store)
        XCTAssertEqual(
            afterSettings.restoreSelectedToolID(environment: [:]),
            .archiveBrowser
        )

        session.setSelectedToolID(.downloader)
        let overrideSession = HubShellSession(preferences: store)
        XCTAssertEqual(
            overrideSession.restoreSelectedToolID(
                environment: ["NIKO_MUSIC_HUB_UI_TOOL": "archive-browser"]
            ),
            .archiveBrowser
        )
        XCTAssertEqual(store.string(forKey: HubShellSession.selectedToolIDKey), "downloader")

        store.set("missing-tool", forKey: HubShellSession.selectedToolIDKey)
        let unknown = HubShellSession(preferences: store)
        XCTAssertEqual(
            unknown.restoreSelectedToolID(environment: [:]),
            .archiveBrowser
        )
    }

    func testSetupSheetPresentDismiss() throws {
        let store = try makeIsolatedStore()
        let session = HubShellSession(preferences: store)

        XCTAssertFalse(session.isSetupPresented)
        session.presentSetup()
        XCTAssertTrue(session.isSetupPresented)
        session.dismissSetup()
        XCTAssertFalse(session.isSetupPresented)
    }

    private func makeIsolatedStore() throws -> UserDefaultsPreferenceStore {
        let suiteName = "HubShellSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return UserDefaultsPreferenceStore(userDefaults: defaults)
    }
}

extension HubShellSessionTests {
    func testSetupRequestIsPresentedOncePerSequence() {
        let session = HubShellSession(preferences: InMemoryPreferenceStore())
        session.presentSetup(forRequest: 1)
        XCTAssertTrue(session.isSetupPresented)
        session.dismissSetup()
        // A reopened window replays the router's current value; it must not re-open.
        session.presentSetup(forRequest: 1)
        XCTAssertFalse(session.isSetupPresented)
        session.presentSetup(forRequest: 2)
        XCTAssertTrue(session.isSetupPresented)
    }
}
