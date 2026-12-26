import SwiftUI

struct StandardErrorCard: View {
    let card: AppErrorCard
    let onRecovery: (AppErrorCard.RecoveryActionType) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.controlGap) {
            HStack(spacing: 6) {
                Image(systemName: card.icon)
                    .foregroundStyle(labelColor)
                Text(card.label)
                    .font(HubDesignSystem.Typography.sectionTitle())
                    .foregroundStyle(labelColor)
            }

            Text(card.body)
                .font(HubDesignSystem.Typography.bodySmall())
                .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: HubDesignSystem.Spacing.controlGap) {
                ForEach(card.recoveryActions, id: \.label) { action in
                    recoveryButton(for: action)
                }
            }
        }
        .padding(14)
        .hubCard(cornerRadius: HubDesignSystem.Radius.card)
    }

    private var labelColor: Color {
        switch card.category {
        case .permission, .inputURL:
            return HubDesignSystem.Colors.warning
        case .helperTool, .conversionFile:
            return HubDesignSystem.Colors.danger
        }
    }

    @ViewBuilder
    private func recoveryButton(for action: AppErrorCard.RecoveryAction) -> some View {
        let icon = recoveryIcon(for: action.action)
        let style: HubLabeledButtonStyle = {
            switch action.style {
            case .primary: return .primary
            case .secondary: return .secondary
            case .destructive: return .secondary
            }
        }()

        HubLabeledButton(
            icon: icon,
            label: action.label,
            style: style,
            role: action.style == .destructive ? .destructive : nil
        ) {
            onRecovery(action.action)
        }
    }

    private func recoveryIcon(for action: AppErrorCard.RecoveryActionType) -> String {
        switch action {
        case .openSystemSettings: return "gear"
        case .installHelperTools: return "arrow.down.circle"
        case .tryAgain: return "arrow.clockwise"
        case .clearHistory: return "trash"
        case .dismiss: return "xmark"
        case .chooseToolPath: return "folder"
        case .revealInFinder: return "folder"
        }
    }
}
