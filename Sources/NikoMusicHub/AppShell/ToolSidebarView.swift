import NikoMusicHubKit
import SwiftUI

/// Labeled navigation sidebar (reference pattern: every tool is an icon + NAME + pill
/// selection row under a muted section header — functions are visible, not hidden behind
/// tooltip-only icons). Chrome stays neutral: monochrome icons, neutral raised-pill
/// selection (never the accent, never system blue — DS-13). The Settings button at
/// the bottom is not a tool: it opens (or closes) the Settings window.
struct ToolSidebarView: View {
    /// A hoverable row: a tool or the Settings button.
    private enum Row: Hashable {
        case tool(HubTool)
        case settings
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings

    var context: ToolContext? = nil
    @Binding var selectedToolID: HubTool?
    @ObservedObject var jobStatusCenter: ShellJobStatusCenter

    @State private var hoveredRow: Row?
    @State private var showHelperHealth = false
    @State private var helperHealthHovered = false

    private var appVersionLabel: String {
        AppBuildIdentity().compactLabel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            appMark

            sidebarCaption("Library", first: true)
            ForEach(HubTool.allCases.filter { $0.section == .library }) { tool in
                toolRow(tool)
            }

            sidebarCaption("Production")
            VStack(alignment: .leading, spacing: 2) {
                ForEach(HubTool.allCases.filter { $0.section == .production }) { tool in
                    toolRow(tool)
                }
            }

            Spacer(minLength: 8)

            settingsRow

            if context != nil {
                sidebarCaption("Status")
                if !jobStatusCenter.jobs.isEmpty {
                    HubJobsStatusView(center: jobStatusCenter)
                        .padding(.bottom, 8)
                }
                helperHealthRow
                    .padding(.bottom, 12)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, HubToolLayout.topPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .frame(width: HubDesignSystem.Size.navWidth)
        .onMoveCommand { direction in
            if let next = ToolSidebarSelection.move(direction: direction, selected: selectedToolID) {
                selectedToolID = next
            }
        }
    }

    private var appMark: some View {
        HStack(spacing: 9) {
            if let logo = HubBrandLogo.sidebar {
                logo
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(HubDesignSystem.Highlight.hairline, lineWidth: 0.5)
                    )
                    .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            }
            // Brand mark, one step below the page titles (optically a 22pt word next
            // to the logo in a narrow rail reads heavier than a title on the canvas);
            // centred in the same 30pt row, so the baselines still coincide.
            Text("Niko Music Hub")
                .font(HubDesignSystem.Typography.sectionTitle())
                .foregroundStyle(HubDesignSystem.Palette.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 4)
        // Same 30pt title row inside the 56pt band as HubPageHeader, so the
        // app name and the page title share one keyline.
        .frame(height: HubDesignSystem.Size.iconButtonSize)
        .frame(minHeight: HubToolLayout.headerMinHeight, alignment: .top)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Niko Music Hub \(appVersionLabel)")
    }

    private func toolRow(_ tool: HubTool) -> some View {
        navRow(.tool(tool), title: tool.title, systemImage: tool.systemImage, isSelected: selectedToolID == tool) {
            selectedToolID = tool
        }
        .accessibilityIdentifier("hub_tool_\(tool.rawValue)")
    }

    /// Opens the Settings window; pressed while it is open, closes it. Never selected.
    /// Keeps the identifier it had as a sidebar tool row, for UI automation.
    private var settingsRow: some View {
        navRow(.settings, title: "Settings", systemImage: "gearshape", isSelected: false) {
            if !HubSettingsWindow.closeIfVisible() {
                openSettings()
            }
        }
        .accessibilityIdentifier("hub_tool_settings")
    }

    private func navRow(
        _ row: Row,
        title: String,
        systemImage: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                // Codex glyphs: thin outline symbols at ~16pt, one flat tone — no
                // hierarchical fills, which read heavier than the row text.
                Image(systemName: systemImage)
                    .symbolRenderingMode(.monochrome)
                    .font(.system(size: 15, weight: .light))
                    .frame(width: HubDesignSystem.Size.sidebarIconFrame)

                Text(title)
                    .font(HubDesignSystem.Typography.body())
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: HubDesignSystem.Spacing.navRowHeight)
            .contentShape(RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous))
        }
        .buttonStyle(.plain)
        .hubSidebarNavRow(isSelected: isSelected)
        .background {
            if hoveredRow == row, !isSelected {
                RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous)
                    .fill(HubDesignSystem.Palette.selection.opacity(0.5))
            }
        }
        .onHover { hovering in
            updateHover(hovering, row: row)
        }
        .accessibilityLabel(title)
        .accessibilityValue(ToolSidebarSelection.accessibilityValue(isSelected: isSelected))
        .accessibilityAddTraits(ToolSidebarSelection.accessibilityTraits(isSelected: isSelected))
    }

    /// Codex section caption (measured 2026-09-18): body-size regular grey text
    /// with the row's inner inset. Between groups it takes a full row pitch with
    /// air above ("Projekte" sits 43pt below the previous row centre and 31pt
    /// above the next: 6 + 30 bottom-aligned + 8). The first caption sits
    /// directly under the 56pt title band on the inspector's label keyline
    /// (120), so the first control on both rails lands at 144.
    private func sidebarCaption(_ title: String, first: Bool = false) -> some View {
        Text(title)
            .font(HubDesignSystem.Typography.body())
            .foregroundStyle(HubDesignSystem.Palette.textTertiary)
            .padding(.horizontal, 10)
            .frame(height: first ? 16 : HubDesignSystem.Spacing.navRowHeight, alignment: .bottomLeading)
            .padding(.top, first ? 0 : 6)
            .padding(.bottom, 8)
            .accessibilityAddTraits(.isHeader)
    }

    private var helperHealthRow: some View {
        Button {
            showHelperHealth.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "stethoscope")
                    .symbolRenderingMode(.hierarchical)
                    .font(.system(size: 13, weight: .regular))
                    .frame(width: HubDesignSystem.Size.sidebarIconFrame)
                Text("Helper Tools")
                    .font(HubDesignSystem.Typography.body())
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(
                helperHealthHovered
                    ? HubDesignSystem.Palette.textPrimary
                    : HubDesignSystem.Palette.textSecondary
            )
            .padding(.horizontal, 10)
            .frame(height: HubDesignSystem.Spacing.navRowHeight)
            .contentShape(RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous))
        }
        .buttonStyle(.plain)
        .background {
            if helperHealthHovered {
                RoundedRectangle(cornerRadius: HubDesignSystem.Radius.row, style: .continuous)
                    .fill(HubDesignSystem.Palette.selection.opacity(0.5))
            }
        }
        .onHover { helperHealthHovered = $0 }
        .accessibilityLabel("Helper tools status")
        .accessibilityHint("Shows whether yt-dlp, FFmpeg, and demucs-mlx are ready.")
        .popover(isPresented: $showHelperHealth, arrowEdge: .leading) {
            if let context {
                HelperToolsHealthStrip(
                    context: context,
                    onInstallTools: {
                        showHelperHealth = false
                        context.router.requestHelperToolSetup()
                    }
                )
                .frame(width: 240)
                .padding(12)
            }
        }
    }

    private func updateHover(_ hovering: Bool, row: Row) {
        let next: Row? = hovering ? row : (hoveredRow == row ? nil : hoveredRow)
        if reduceMotion {
            hoveredRow = next
        } else {
            withAnimation(.easeInOut(duration: HubDesignSystem.Motion.duration(.short, reduceMotion: reduceMotion))) {
                hoveredRow = next
            }
        }
    }
}
