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

        init(label: String, style: ActionStyle, action: RecoveryActionType) {
            self.label = label
            self.style = style
            self.action = action
        }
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

    init(
        category: AppErrorCategory,
        label: String,
        icon: String,
        body: String,
        recoveryActions: [RecoveryAction]
    ) {
        self.category = category
        self.label = label
        self.icon = icon
        self.body = body
        self.recoveryActions = recoveryActions
    }
}