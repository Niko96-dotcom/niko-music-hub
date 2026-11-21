import AppCore
import FeatureArchiveBrowser
import OSLog
import SwiftUI

struct AppShellView: View {
    private static let activeToolMinWidth: CGFloat = 540

    let toolViews: HubToolViews
    let context: ToolContext
    @ObservedObject var router: QuickAccessRouter
    /// Single owner of the selected tool and panel visibility.
    @ObservedObject var shellSession: HubShellSession
    @ObservedObject var helperSetup: HelperToolSetupModel
    let archiveViewModel: ArchiveBrowserViewModel
    /// Launch failures from the composition (stores).
    let persistenceIssues: [PersistenceIssue]
    let persistsWindowFrame: Bool
    @ObservedObject private var history: HubNavigationHistory
    /// Unreadable-settings state; drives the Repair Settings notice in the top strip.
    @ObservedObject private var settingsRepair: SettingsRepairModel
    @Environment(\.openSettings) private var openSettings
    /// Non-observable pane cache; the session's `selectedToolID` drives rendering.
    @State private var toolPaneCache: ToolPaneCache

    @MainActor
    init(
        toolViews: HubToolViews,
        context: ToolContext,
        router: QuickAccessRouter,
        shellSession: HubShellSession,
        helperSetup: HelperToolSetupModel,
        archiveViewModel: ArchiveBrowserViewModel,
        persistenceIssues: [PersistenceIssue],
        persistsWindowFrame: Bool
    ) {
        self.toolViews = toolViews
        self.context = context
        self.router = router
        self.shellSession = shellSession
        self.helperSetup = helperSetup
        self.archiveViewModel = archiveViewModel
        self.persistenceIssues = persistenceIssues
        self.persistsWindowFrame = persistsWindowFrame
        self.history = context.navigationHistory
        self.settingsRepair = context.settingsRepair
        // No side effects here: the launch tool is resolved (and recorded in
        // history) once by the composition root, before any scene exists.
        _toolPaneCache = State(initialValue: ToolPaneCache(toolViews: toolViews))
    }

    private var selectedToolID: HubTool? { shellSession.selectedToolID }

    var body: some View {
        ZStack(alignment: .top) {
            // Codex anatomy: there is NO full-width title strip. Each column runs to
            // the window top in its own material (sidebar vibrancy / opaque canvas)
            // and reserves the title row inside itself, so the traffic lights and
            // title controls float on the column tones.
            VStack(spacing: 0) {
                // The strip sits below the title row so the traffic lights and
                // title controls never cover its text or its Repair button.
                persistenceIssueBanner
                    .padding(.top, HubShellLayout.titleBarHeight)

                // Flush, edge-to-edge split layout — columns sit shoulder-to-shoulder on an
                // inky canvas, separated by hairline dividers (no floating panels / gaps).
                HStack(spacing: 0) {
                    if shellSession.showToolSidebar {
                        ToolSidebarView(
                            context: context,
                            selectedToolID: sidebarSelectedToolID,
                            jobStatusCenter: context.jobStatusCenter
                        )
                        .padding(.top, columnTopInset)
                        .frame(width: HubDesignSystem.Size.navWidth)
                        .hubChromeMaterial()
                        shellDivider
                    }

                    VStack(spacing: 0) {
                        activeToolView
                        ArchivePersistentPlayerView(viewModel: archiveViewModel) {
                            selectTool(.archiveBrowser)
                        }
                    }
                        .padding(.top, columnTopInset)
                        .frame(minWidth: Self.activeToolMinWidth, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .layoutPriority(1)
                        .background(HubDesignSystem.Palette.canvas)

                    if shellSession.inboxEffectiveVisible {
                        shellDivider
                        OutputInboxInspectorView(context: context)
                            .padding(.top, columnTopInset)
                            .frame(width: HubDesignSystem.Size.chromeRailWidth)
                            .hubChromeMaterial()
                    }
                }
                .environment(\.hubTitleRowInset, columnTopInset)
            }

            HubShellTitleBarControls(
                session: shellSession,
                canGoBack: history.canGoBack,
                canGoForward: history.canGoForward,
                toolAccessory: selectedToolID.flatMap(toolViews.titleBarAccessory(for:)),
                onGoBack: { shellSession.goBack() },
                onGoForward: { shellSession.goForward() }
            )
        }
        .ignoresSafeArea(edges: .top)
        .background(HubWindowChromeConfigurator(windowTitle: mainWindowTitle, persistsFrame: persistsWindowFrame))
        .frame(minWidth: minWindowWidth, minHeight: 720)
        // Esc/⌘. cancel routing reads the selected tool as a scene value, so the
        // Edit-menu items only act while this window is the key scene.
        .focusedSceneValue(
            \.hubShellCancelContext,
            HubShellCancelContext(selectedTool: selectedToolID)
        )
        .onAppear {
            HubLogging.logger(category: .windowing).info("Main window opened tool=\(selectedToolID?.rawValue ?? "none", privacy: .public)")
            // Drain any pending router state that was set while the window was absent
            // (closed-window case). The menu bar action may fire router.execute() before
            // openWindow() recreates this view; onChange only fires on transitions AFTER
            // subscription, so state set before appearance would be silently dropped.
            applyPendingTool()
            if router.revealOutputInbox {
                setOutputInboxVisible(true)
                router.clearRevealOutputInbox()
            }
            if router.openSettingsPane != nil {
                openSettings()
            }
            applyHelperSetupRequest(router.helperSetupRequest)
        }
        .sheet(isPresented: Binding(
            get: { shellSession.isSetupPresented },
            set: { if !$0 { shellSession.dismissSetup() } }
        )) {
            HubSetupView(
                model: helperSetup,
                appSettings: context.appSettings,
                chooseArchiveFolder: chooseSetupArchiveFolder,
                onClose: { shellSession.dismissSetup() }
            )
            .hubAllowsApplicationQuit()
        }
        .onChange(of: router.pendingTool) { _, tool in
            guard tool != nil else { return }
            applyPendingTool()
        }
        .onChange(of: router.revealOutputInbox) { _, reveal in
            if reveal {
                setOutputInboxVisible(true)
                router.clearRevealOutputInbox()
            }
        }
        .onChange(of: router.prefilledConverterURLs) { _, urls in
            guard !urls.isEmpty else { return }
            selectTool(.wavConverter)
        }
        .onChange(of: router.openSettingsPane) { _, pane in
            guard pane != nil else { return }
            openSettings()
        }
        .onChange(of: router.helperSetupRequest) { _, request in
            applyHelperSetupRequest(request)
        }
        .background {
            GeometryReader { proxy in
                Color.clear
                    .onAppear { shellSession.applyWindowWidth(proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in
                        shellSession.applyWindowWidth(width)
                    }
            }
        }
        .background(HubShellBackground())
    }

    /// Window menu / Mission Control title from the selected tool. Fallback when unknown.
    private var mainWindowTitle: String {
        HubMainWindowTitle.resolved(selectedToolID: selectedToolID)
    }

    /// Title-row reservation inside each column. When the persistence banner is
    /// up it takes the row instead, so the columns start flush below it.
    private var columnTopInset: CGFloat {
        showsPersistenceBanner ? 0 : HubShellLayout.titleBarHeight
    }

    private var bannerState: HubDesignSystem.ControlState {
        persistenceIssues.isEmpty && !settingsRepair.needsRepair ? .normal : .warning
    }

    private var showsPersistenceBanner: Bool {
        !persistenceIssues.isEmpty || SettingsRepairNotice.isVisible(settingsRepair)
    }

    /// Full-height hairline that separates flush columns (the reference split-view seam).
    private var shellDivider: some View {
        HubDesignSystem.Palette.separator
            .frame(width: 1)
            .frame(maxHeight: .infinity)
    }

    private var minWindowWidth: CGFloat {
        var width: CGFloat = Self.activeToolMinWidth
        if shellSession.showToolSidebar { width += HubDesignSystem.Size.navWidth }
        if shellSession.inboxUserWantsVisible { width += HubDesignSystem.Size.chromeRailWidth }
        return width
    }

    @ViewBuilder
    private var persistenceIssueBanner: some View {
        if showsPersistenceBanner {
            VStack(alignment: .leading, spacing: HubDesignSystem.Spacing.inlineGap) {
                SettingsRepairNotice(model: settingsRepair)
                if !persistenceIssues.isEmpty {
                    Label("Some saved data couldn’t be loaded", systemImage: "externaldrive.badge.exclamationmark")
                        .font(HubDesignSystem.Typography.bodySmall().weight(.semibold))
                        .foregroundStyle(HubDesignSystem.Colors.warning)
                }
                ForEach(persistenceIssues) { issue in
                    Text("\(issue.title): \(issue.message)")
                        .font(HubDesignSystem.Typography.caption())
                        .foregroundStyle(HubDesignSystem.Palette.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .hubSurface(.card, state: bannerState, cornerRadius: HubDesignSystem.Radius.row)
            .padding(HubDesignSystem.Spacing.section)
        }
    }

    private func setOutputInboxVisible(_ visible: Bool) {
        shellSession.setOutputInboxVisible(visible)
    }

    /// The router keeps a requested tool until this window takes it, so a request
    /// made while the window was closed is shown once, when it appears.
    private func applyPendingTool() {
        guard let tool = router.takePendingTool() else { return }
        selectTool(tool)
    }

    private func applyHelperSetupRequest(_ request: UInt64) {
        shellSession.presentSetup(forRequest: request)
    }

    private func chooseSetupArchiveFolder() {
        guard let url = context.fileActions.chooseDirectory(prompt: "Choose Archive Folder") else { return }
        archiveViewModel.addRoot(url)
    }

    private var sidebarSelectedToolID: Binding<HubTool?> {
        Binding(
            get: { selectedToolID },
            set: { shellSession.setSelectedToolID($0) }
        )
    }

    private func selectTool(_ tool: HubTool) {
        shellSession.setSelectedToolID(tool)
    }

    @ViewBuilder
    private var activeToolView: some View {
        // Keep visited tools alive so switching tabs is a visibility flip, not a
        // full view/view-model rebuild (Stem Separation / Downloader / Archive).
        ZStack {
            ForEach(toolPaneCache.mountOrder(selecting: selectedToolID), id: \.self) { tool in
                let isActive = selectedToolID == tool
                toolPaneCache.ensureMounted(tool)
                    .opacity(isActive ? 1 : 0)
                    .allowsHitTesting(isActive)
                    .accessibilityHidden(!isActive)
                    .zIndex(isActive ? 1 : 0)
                    // Hidden panes stay mounted; tell them so app-wide
                    // effects (menu values, key monitors) follow visibility.
                    .environment(\.hubToolIsActive, isActive)
                    // What Esc cancels on this pane; the visible tool page
                    // binds it, as the Edit ▸ Cancel item cannot get a plain Esc.
                    .environment(\.hubShellEscape, HubShellEscape(
                        jobStatusCenter: context.jobStatusCenter,
                        tool: tool
                    ))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}
