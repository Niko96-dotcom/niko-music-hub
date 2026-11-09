import AppCore
import AppKit
import AppUpdates
import ProjectVaultRuntime
import SwiftUI

@main
enum NikoMusicHubMain {
    @MainActor
    static func main() {
        do {
            if let suite = try IsolatedAppLaunch.settingsSuite(
                requested: ProcessInfo.processInfo.environment[MusicHubRuntimeEnvironment.settingsSuiteKey],
                declared: Bundle.main.object(forInfoDictionaryKey: IsolatedAppLaunch.suiteInfoKey) as? String,
                bundleID: Bundle.main.bundleIdentifier,
                canonicalID: Bundle.main.object(forInfoDictionaryKey: IsolatedAppLaunch.canonicalIDInfoKey) as? String
            ) {
                setenv(MusicHubRuntimeEnvironment.settingsSuiteKey, suite, 1)
            }
        } catch {
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(78)
        }
        NikoMusicHubApp.main()
    }
}

struct NikoMusicHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // The App observes only what changes scene structure: the colour scheme
    // and whether the menu bar extra is inserted. Shell state (selected tool,
    // panels) lives on `composition.shellSession`, observed by the shell view
    // and command groups — publishing there must not re-evaluate every scene.
    @StateObject private var appearanceController: AppAppearanceController
    @StateObject private var menuBarExtra: MenuBarExtraState
    @StateObject private var fullScreenState = HubFullScreenState()

    private let composition: AppComposition
    private var shellSession: HubShellSession { composition.shellSession }

    init() {
        // `HubWindowCommandGroup` provides Enter Full Screen with ⌃⌘F; keep
        // AppKit from adding its 🌐F-only duplicate to the View menu. Must be
        // registered before NSApplication builds the menu bar.
        UserDefaults.standard.register(defaults: ["NSFullScreenMenuItemEverywhere": false])
        // Bridge `-ui-tool <id>` (`open --args`) into the environment BEFORE the
        // composition resolves the launch selection once; applying it any later
        // (e.g. in `applicationWillFinishLaunching`) never takes effect.
        UILaunchTool.applyFromLaunchArguments()
        let composition = AppComposition.make()
        self.composition = composition
        _appearanceController = StateObject(wrappedValue: composition.appearanceController)
        _menuBarExtra = StateObject(wrappedValue: composition.shellSession.menuBarExtra)
        appDelegate.services = HubAppDelegateServices(
            registry: composition.registry,
            router: composition.router,
            termination: composition.termination,
            processGroups: composition.processGroups,
            mainWindowReveal: composition.mainWindowReveal
        )
    }

    var body: some Scene {
        Window("Niko Music Hub", id: HubMainWindowIdentity.sceneID) {
            AppShellView(
                registry: composition.registry,
                context: composition.context,
                router: composition.router,
                shellSession: shellSession,
                helperSetup: composition.helperSetup,
                archiveViewModel: composition.archiveViewModel,
                persistenceIssues: composition.persistenceIssues,
                persistsWindowFrame: composition.persistsWindowFrame
            )
            .hubKeepsMainWindowReveal(composition.mainWindowReveal, as: .mainWindow)
            .preferredColorScheme(appearanceController.preferredColorScheme)
            // `@AppStorage` reads must hit the same suite as every other preference.
            .defaultAppStorage(composition.userDefaults)
        }
        // Hidden title bar: no titlebar band; traffic lights float over the nav column.
        // `NSWindow.title` is still the selected tool (Window menu / Mission Control).
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1_280, height: 820)
        .commands {
            AboutCommand(updateController: composition.updateController)
            HubViewCommands(session: shellSession, history: composition.context.navigationHistory)
            HubWindowCommandGroup(fullScreenState: fullScreenState)
            HubToolsCommands(
                registry: composition.registry,
                router: composition.router,
                session: shellSession,
                mainWindowReveal: composition.mainWindowReveal
            )
            HubCancelCommands(jobStatusCenter: composition.context.jobStatusCenter)
            HubSongCommands()
            HubFindCommands(router: composition.router)
            HubHelpCommands(router: composition.router, helpRouting: composition.helpRouting)
        }

        Settings {
            HubSettingsScene(
                context: composition.context,
                appearanceController: appearanceController,
                updateController: composition.updateController,
                vaultRecoveryService: composition.vaultRecoveryService,
                router: composition.router,
                shellSession: shellSession
            )
            .hubKeepsMainWindowReveal(composition.mainWindowReveal, as: .settingsWindow)
            .preferredColorScheme(appearanceController.preferredColorScheme)
            .defaultAppStorage(composition.userDefaults)
        }

        Window(HubHelpTopics.windowTitle, id: HubHelpTopics.windowID) {
            HubHelpWindow(routing: composition.helpRouting)
                .hubKeepsMainWindowReveal(composition.mainWindowReveal, as: .helpWindow)
                .preferredColorScheme(appearanceController.preferredColorScheme)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 560, height: 640)

        MenuBarExtra(isInserted: showMenuBarExtraBinding) {
            MenuBarMenuView(
                entries: MenuBarMenuModel.resolvedEntries(registry: composition.registry),
                router: composition.router
            )
            .preferredColorScheme(appearanceController.preferredColorScheme)
        } label: {
            Image(systemName: "waveform")
                .symbolRenderingMode(.monochrome)
                .accessibilityLabel("Niko Music Hub")
        }
        .menuBarExtraStyle(.menu)
    }

    private var showMenuBarExtraBinding: Binding<Bool> {
        Binding(
            get: { menuBarExtra.isInserted },
            set: { shellSession.setShowMenuBarExtra($0) }
        )
    }
}

/// What the AppKit delegate needs from the composition. Set once from
/// `NikoMusicHubApp.init` (the adaptor instantiates the delegate before the
/// App can hand it anything directly).
@MainActor
struct HubAppDelegateServices {
    let registry: ToolRegistry
    let router: QuickAccessRouter
    let termination: HubTerminationCoordinator
    /// Every helper the app started is recorded here; quit reaps it.
    let processGroups: LiveProcessGroupRegistry
    /// The Dock menu and a Dock click bring the main window back through it.
    let mainWindowReveal: HubMainWindowReveal
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate {
    var services: HubAppDelegateServices?

    /// Running work is in the job center (ADR-019). On confirm the coordinator
    /// cancels it and replies once it has unwound or its deadline passes;
    /// `.terminateLater` keeps the run loop, so main-actor cancels still run.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let termination = services?.termination else { return .terminateNow }
        switch termination.answerTerminateRequest(
            confirm: Self.confirmQuit,
            reply: { NSApp.reply(toApplicationShouldTerminate: true) }
        ) {
        case .now: return .terminateNow
        case .cancel: return .terminateCancel
        case .later: return .terminateLater
        }
    }

    /// The quit alert for running work; the keep-open button comes first so
    /// Return keeps the work.
    private static func confirmQuit(_ prompt: HubQuitPrompt) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.addButton(withTitle: prompt.keepOpenButton)
        alert.addButton(withTitle: prompt.quitButton)
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Helpers run in their own process groups and would outlive the app (ADR-019).
    func applicationWillTerminate(_ notification: Notification) {
        services?.processGroups.reapLiveProcessGroups()
    }

    /// A Dock click after the main window was closed (⌘W, the close button):
    /// the app keeps running, and SwiftUI reopens nothing for a `Window`
    /// scene, so the click only activated an app with no window. Reveal the
    /// main window ourselves; a minimized one comes back the same way.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !flag else { return true }
        services?.mainWindowReveal.reveal()
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        HubDockMenu.make(
            registry: services?.registry ?? ToolRegistry(),
            target: self,
            openApp: #selector(hubDockOpenApp(_:)),
            openTool: #selector(hubDockOpenTool(_:)),
            revealInbox: #selector(hubDockRevealInbox(_:))
        )
    }

    @objc func hubDockOpenApp(_ sender: Any?) {
        services?.router.execute(.openApp)
        services?.mainWindowReveal.reveal()
    }

    @objc func hubDockOpenTool(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        services?.router.execute(.openTool(ToolFeatureID(raw)))
        services?.mainWindowReveal.reveal()
    }

    @objc func hubDockRevealInbox(_ sender: Any?) {
        services?.router.execute(.revealOutputInbox)
        services?.mainWindowReveal.reveal()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if BookmarkRelaunchProofCommands.runIfRequested() {
            return
        }
        _ = ArchiveSmokeCommands.runIfRequested()
        #endif
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
}
