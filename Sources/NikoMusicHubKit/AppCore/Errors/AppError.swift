import Foundation

enum AppErrorCategory: String, CaseIterable {
    case permission
    case helperTool
    case conversionFile
    case inputURL
}

struct AppErrorCard {
    let category: AppErrorCategory
    let label: String
    let icon: String
    let body: String
    let recoveryActions: [RecoveryAction]

    struct RecoveryAction {
        let label: String
        let style: ActionStyle
        enum ActionStyle { case primary, secondary, destructive }
        let action: RecoveryActionType
    }

    enum RecoveryActionType: Equatable {
        case openSystemSettings
        case openHubSettingsHelpers
        case installHelperTools
        case tryAgain
        case clearHistory
        case chooseToolPath
        case revealInFinder
        case openTerminal
        case dismiss
    }
}
