import NikoMusicHubKit
import Foundation
import ServiceManagement

@MainActor
final class SMAppServiceLaunchAtLoginController: LaunchAtLoginControlling {
    nonisolated func isEnabled() -> Bool {
        SMAppService.mainApp.status == .enabled
    }

    func needsApproval() -> Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setEnabled(_ enabled: Bool) throws {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            throw LaunchAtLoginError.registrationFailed(error.localizedDescription)
        }
    }
}
