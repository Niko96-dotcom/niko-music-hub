import NikoMusicHubKit
import Foundation
import HubTestSupport
import NikoMusicCore
import XCTest

/// Upgraders who configured music folders or Project Vault only from Settings
/// never set archiveOnboardingCompleted, so the new-user sheet must not greet
/// them: it also requires empty music roots and a disabled Vault.
final class HubFirstLaunchSetupPolicyTests: XCTestCase {
    func testOnlyAnUntouchedSetupOnARuntimeThatAllowsItPresentsSetup() {
        func settings(_ change: (inout AppSettings) -> Void) -> AppSettings {
            var settings = AppSettings()
            change(&settings)
            return settings
        }
        let cases: [(name: String, store: FixedSettingsStore, runtimeAllowsAutoSetup: Bool, presents: Bool)] = [
            ("defaults", FixedSettingsStore(AppSettings()), true, true),
            ("runtime veto", FixedSettingsStore(AppSettings()), false, false),
            ("setup assistant shown", FixedSettingsStore(settings { $0.setupAssistantShown = true }), true, false),
            ("archive onboarding completed", FixedSettingsStore(settings { $0.archiveOnboardingCompleted = true }), true, false),
            ("configured music root", FixedSettingsStore(settings {
                $0.musicRoots = [StoredMusicRoot(role: .scanOnly, url: URL(fileURLWithPath: "/Volumes/Music", isDirectory: true))]
            }), true, false),
            ("enabled Vault", FixedSettingsStore(settings { $0.vault.isEnabled = true }), true, false),
            ("unreadable store", FixedSettingsStore(loadFails: true), true, false),
        ]
        for testCase in cases {
            XCTAssertEqual(
                HubFirstLaunchSetupPolicy.shouldPresentSetup(
                    store: testCase.store,
                    runtimeAllowsAutoSetup: testCase.runtimeAllowsAutoSetup
                ),
                testCase.presents,
                testCase.name
            )
        }
    }
}
