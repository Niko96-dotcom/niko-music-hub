import AppCore
import AppKit
import AppUpdates
import Combine
import FeatureArchiveBrowser
import NikoMusicCore
import SwiftUI

/// Tools menu: switch the main-window tool with the sidebar hidden (NMH-013).
/// The items are `HubToolsMenuItem.all`: the tools in sidebar order with ⌘1…⌘9, then Settings.
struct HubToolsCommands: Commands {
    let router: QuickAccessRouter
    @ObservedObject var session: HubShellSession
    /// Dock menu reveals reach the main window through this commands group's `openWindow`.
    let mainWindowReveal: HubMainWindowReveal

    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandMenu("Tools") {
            // These commands exist even when no window is open, so their action can reopen the main window.
            let _ = mainWindowReveal.keep(openWindow, from: .toolsCommands)
            ForEach(HubToolsMenuItem.all, id: \.self) { item in
                switch item {
                case .tool(let tool):
                    Toggle(item.title, isOn: Binding(
                        get: { session.selectedToolID == tool },
                        set: { _ in
                            router.execute(.openTool(tool))
                            openWindow(id: "main")
                            NSApp.activate()
                        }
                    ))
                    .hubToolsCommandDigit(item.commandDigit.map { KeyEquivalent($0) })
                case .settings:
                    Divider()
                    Button(item.title) {
                        openSettings()
                    }
                }
            }
        }
    }
}

private extension View {
    @ViewBuilder
    func hubToolsCommandDigit(_ key: KeyEquivalent?) -> some View {
        if let key {
            self.keyboardShortcut(key, modifiers: .command)
        } else {
            self
        }
    }
}

/// View menu: browser-style Back / Forward (⌘[ / ⌘]) and the panel toggles.
/// The shell is a custom `HStack`, so this replaces `SidebarCommands()` rather
/// than using the NavigationSplitView defaults. The title-bar chevrons are the
/// visible Back/Forward affordance; this is the menu and keyboard path, so the
/// shortcut has one owner and is discoverable.
struct HubViewCommands: Commands {
    @ObservedObject var session: HubShellSession
    @ObservedObject var history: HubNavigationHistory

    var body: some Commands {
        CommandGroup(replacing: .sidebar) {
            Button("Back") {
                session.goBack()
            }
            .keyboardShortcut("[", modifiers: .command)
            .disabled(!history.canGoBack)

            Button("Forward") {
                session.goForward()
            }
            .keyboardShortcut("]", modifiers: .command)
            .disabled(!history.canGoForward)

            Divider()

            Button(session.showToolSidebar ? "Hide Tools Sidebar" : "Show Tools Sidebar") {
                session.toggleToolSidebar()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])

            // The label follows the user's intent (`inboxUserWantsVisible`), not the
            // width-derived state: the toggle flips intent, so an effective-state
            // label would offer "Show" while intent is on and switch intent off.
            Button(session.inboxUserWantsVisible ? "Hide Output Inbox" : "Show Output Inbox") {
                session.toggleOutputInbox()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
        }
    }
}

/// View ▸ Enter/Exit Full Screen with the classic ⌃⌘F (NMH-129).
///
/// AppKit's auto-inserted item only carries the 🌐F equivalent on current
/// macOS, so it is suppressed (`NSFullScreenMenuItemEverywhere`, registered in
/// `NikoMusicHubApp.init`) and this one stands in. It acts on the key window —
/// Settings and Help toggle themselves, the main window keeps working after it
/// is reopened. Close (⌘W) and Minimize (⌘M) are the system items; no
/// process-wide key monitor.
struct HubWindowCommandGroup: Commands {
    @ObservedObject var fullScreenState: HubFullScreenState

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(fullScreenState.isKeyWindowFullScreen ? "Exit Full Screen" : "Enter Full Screen") {
                NSApp.keyWindow?.toggleFullScreen(nil)
            }
            .keyboardShortcut("f", modifiers: [.control, .command])
        }
    }
}

/// Tracks whether the key window is in full screen so the menu title follows
/// it. Commands bodies are not re-evaluated by AppKit window events on their
/// own; this is the one observable they need.
@MainActor
final class HubFullScreenState: ObservableObject {
    @Published private(set) var isKeyWindowFullScreen = false
    private var subscriptions: Set<AnyCancellable> = []

    init() {
        for name in [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &subscriptions)
        }
    }

    private func refresh() {
        let next = NSApp.keyWindow?.styleMask.contains(.fullScreen) ?? false
        guard next != isKeyWindowFullScreen else { return }
        isKeyWindowFullScreen = next
    }
}

/// Esc / ⌘. cancel the foremost in-app download, stem separation, conversion, vault transfer,
/// or archive scan (NMH-009).
/// The routing policy is `InAppJobCancelRouting` in AppCore; each job and each tool
/// describe themselves (`ShellJobStatus.cancelTarget`, `HubTool.handlesEscape`).
///
/// State comes from `ShellJobStatusCenter` (the one observable job list —
/// downloads, stem separations, conversions, archive scan, vault transfer) and the selected tool from the main
/// window's focused scene value, so the items refresh when a job starts or
/// ends and Esc only routes while the main window is key.
///
/// AppKit never offers a plain Esc to the menu while a window is key, so the Esc item
/// fires only from a click; the key itself is bound in the window by `HubInspectorPage`
/// through the same `HubShellEscape`.
struct HubCancelCommands: Commands {
    @ObservedObject var jobStatusCenter: ShellJobStatusCenter
    @FocusedValue(\.hubShellCancelContext) private var cancelContext

    var body: some Commands {
        CommandGroup(after: .textEditing) {
            Button(CancelCopy.cancelOperation) {
                cancelEscapeTarget()
            }
            .keyboardShortcut(.escape, modifiers: [])
            .disabled(!canCancelEscape)

            Button(CancelCopy.cancelOperation) {
                cancelForemostJob()
            }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!canCancelForemost)
        }
    }

    private var canCancelEscape: Bool {
        escape?.jobs.isEmpty == false
    }

    private var canCancelForemost: Bool {
        cancelContext != nil && !InAppJobCancelRouting.commandPeriodJobs(in: jobStatusCenter.jobs).isEmpty
    }

    /// Nil when the main window is not the key scene.
    private var escape: HubShellEscape? {
        guard let cancelContext else { return nil }
        return HubShellEscape(jobStatusCenter: jobStatusCenter, tool: cancelContext.selectedTool)
    }

    func cancelEscapeTarget() {
        escape?.cancel()
    }

    func cancelForemostJob() {
        guard cancelContext != nil else { return }
        jobStatusCenter.cancel(InAppJobCancelRouting.commandPeriodJobs(in: jobStatusCenter.jobs))
    }
}

/// Edit menu Find: the archive search field is this app’s Find (NMH-033).
struct HubFindCommands: Commands {
    let router: QuickAccessRouter

    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // CommandGroupPlacement has no .textFinding on the macOS 14.2 SDK.
        // Edit → after Cut/Copy/Paste is the standard Find location.
        CommandGroup(after: .pasteboard) {
            Button("Find") {
                focusArchiveSearch()
            }
            .keyboardShortcut("f", modifiers: .command)

            Button("Jump to Search Field") {
                focusArchiveSearch()
            }
            .keyboardShortcut("f", modifiers: [.command, .option])
        }
    }

    private func focusArchiveSearch() {
        router.execute(.focusArchiveSearch)
        openWindow(id: "main")
        NSApp.activate()
    }
}

/// Song menu: labeled archive letter shortcuts (NMH-034).
/// Unmodified keys stay archive-focused; Find keeps ⌘F (NMH-033).
///
/// `archiveSongActions` is a focused scene value the archive pane publishes
/// only while it is the visible tool in the key window, so the items are
/// disabled on other tools and in the Settings / Help windows.
struct HubSongCommands: Commands {
    @FocusedValue(\.archiveSongActions) private var songActions

    var body: some Commands {
        CommandMenu("Song") {
            Button("New Song Draft") {
                songActions?.newSongDraft()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            // The draft sheet belongs to the archive pane; from another tool it
            // would open over a page the user is not looking at.
            .disabled(songActions == nil)

            Divider()

            Button(SongItemCommandCopy.openProject) {
                songActions?.openProject()
            }
            .keyboardShortcut("o", modifiers: .command)
            .disabled(songActions?.hasSelectedSong != true)

            Button(SongItemCommandCopy.previewTitle(isPlaying: songActions?.isPreviewPlaying == true)) {
                songActions?.playPausePreview()
            }
            .help("Space when the archive is focused")
            .disabled(songActions == nil)

            Button(SongItemCommandCopy.revealInFinder) {
                songActions?.revealInFinder()
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(songActions?.hasSelectedSong != true)

            Button(SongItemCommandCopy.revealInFinder) {
                songActions?.revealInFinder()
            }
            .keyboardShortcut("f", modifiers: [])
            .disabled(songActions?.allowsUnmodifiedShortcuts != true || songActions?.hasSelectedSong != true)

            Button("Show Versions") {
                songActions?.showVersions()
            }
            .keyboardShortcut("d", modifiers: [])
            .disabled(songActions?.allowsUnmodifiedShortcuts != true || songActions?.hasSelectedSong != true)

            Button("Open Preview") {
                songActions?.openPreview()
            }
            .keyboardShortcut("p", modifiers: [])
            .disabled(songActions?.allowsUnmodifiedShortcuts != true || songActions?.hasSelectedSong != true)

            Button("Skip Back 5 Seconds") {
                songActions?.skipPreviewBack()
            }
            .keyboardShortcut(.leftArrow, modifiers: .option)
            .disabled(songActions?.canSkipPreview != true)

            Button("Skip Forward 5 Seconds") {
                songActions?.skipPreviewForward()
            }
            .keyboardShortcut(.rightArrow, modifiers: .option)
            .disabled(songActions?.canSkipPreview != true)

            Divider()

            Menu(SongWorkflowActions.songMenuTitle) {
                Button(SongWorkflowActions.clearStatusMenuTitle) {
                    songActions?.applyWorkflowStatus(nil)
                }
                ForEach(ProjectWorkflowStatus.allCases, id: \.self) { status in
                    Button(status.displayTitle) {
                        songActions?.applyWorkflowStatus(status)
                    }
                }
            }
            .disabled(songActions?.hasSelectedSong != true || songActions?.allowsWorkflowMutation != true)
        }
    }
}

struct AboutCommand: Commands {
    let updateController: AppUpdateController

    var body: some Commands {
        // About stays at .appInfo (NMH-098). The Settings scene injects
        // Settings… with ⌘, at .appSettings. Check for Updates follows that
        // group so the App menu is About → Settings… → Updates → Hide/Quit.
        CommandGroup(replacing: .appInfo) {
            Button("About Niko Music Hub") {
                NSApp.orderFrontStandardAboutPanel(nil)
            }
        }
        CommandGroup(after: .appSettings) {
            AppUpdateCheckButton(controller: updateController)
        }
    }
}
