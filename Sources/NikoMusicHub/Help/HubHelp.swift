import NikoMusicHubKit
import SwiftUI

/// Help menu: app Help window plus section jumps (NMH-014).
/// Set Up Helper Tools opens the one-click setup sheet.
struct HubHelpCommands: Commands {
    let router: QuickAccessRouter
    let helpRouting: HubHelpRouting

    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Niko Music Hub Help") {
                openHelp(topic: nil)
            }
            .keyboardShortcut("?", modifiers: .command)

            Button("Set Up Helper Tools…") {
                router.requestHelperToolSetup()
                openWindow(id: "main")
            }

            Divider()

            ForEach(HubHelpTopics.all) { topic in
                Button(topic.menuTitle) {
                    openHelp(topic: topic)
                }
            }
        }
    }

    private func openHelp(topic: HubHelpTopic?) {
        helpRouting.showHelp(topic: topic)
        openWindow(id: HubHelpTopics.windowID)
    }
}

/// In-app Help catalog (NMH-014). Identifiers, menu titles, section copy, and anchors.
/// No Help Book / `CFBundleHelpBookName` — the Help window is the documentation.
struct HubHelpTopic: Hashable, Identifiable, Sendable {
    let id: String
    let menuTitle: String
    let heading: String
    let body: String
    let anchor: String
}

enum HubHelpTopics {
    static let windowID = "help"
    static let windowTitle = "Niko Music Hub Help"

    static let archiveRoots = HubHelpTopic(
        id: "archive-roots",
        menuTitle: "Archive Roots",
        heading: "Archive roots",
        body: "Choose the folders that contain Cubase or Ableton projects. Niko Music Hub scans them read-only unless you confirm a Project Vault transfer.",
        anchor: "archive-roots"
    )

    static let helperTools = HubHelpTopic(
        id: "helper-tools",
        menuTitle: "Helper Tools",
        heading: "Helper tools",
        body: "Downloader needs yt-dlp and FFmpeg. Stem Separation needs demucs-mlx. Choose Help → Set Up Helper Tools… to install them in one step; they go into the app's own folder. To use copies you installed yourself, set their paths in Settings → Helpers.",
        anchor: "helper-tools"
    )

    static let projectVault = HubHelpTopic(
        id: "project-vault",
        menuTitle: "Project Vault",
        heading: "Project Vault",
        body: "Archive Now copies a project to the vault, verifies it, then deletes the Active folder after you confirm. Create Backup Copy verifies a copy and keeps Active. Restore & Open never overwrites an existing Active folder.",
        anchor: "project-vault"
    )

    static let outputInbox = HubHelpTopic(
        id: "output-inbox",
        menuTitle: "Output Inbox",
        heading: "Output Inbox",
        body: "Exports, recordings, downloads, and stems appear in the Output Inbox. Reveal in Finder from that pane or the tool shelf.",
        anchor: "output-inbox"
    )

    static let all: [HubHelpTopic] = [
        archiveRoots,
        helperTools,
        projectVault,
        outputInbox,
    ]
}

/// Routes Help-menu choices into the single Help window (scroll target). `AppComposition` builds the one
/// instance; the Help menu writes it and the Help window reads it.
@MainActor
final class HubHelpRouting: ObservableObject {
    @Published private(set) var requestedTopic: HubHelpTopic?
    @Published private(set) var requestID: UInt64 = 0

    func showHelp(topic: HubHelpTopic?) {
        requestedTopic = topic
        requestID &+= 1
    }
}

/// In-app Help page. One window, four sections from `HubHelpTopics`.
struct HubHelpWindow: View {
    @ObservedObject var routing: HubHelpRouting

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    ForEach(HubHelpTopics.all) { topic in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(topic.heading)
                                .font(.title2.weight(.semibold))
                                .accessibilityAddTraits(.isHeader)
                            Text(topic.body)
                                .font(.body)
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .id(topic.anchor)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onAppear { scroll(using: proxy) }
            .onChange(of: routing.requestID) { _, _ in
                scroll(using: proxy)
            }
        }
        .navigationTitle(HubHelpTopics.windowTitle)
        .frame(minWidth: 480, minHeight: 420)
    }

    private func scroll(using proxy: ScrollViewProxy) {
        let destination = routing.requestedTopic?.anchor ?? HubHelpTopics.all.first?.anchor
        guard let destination else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(destination, anchor: .top)
        }
    }
}
