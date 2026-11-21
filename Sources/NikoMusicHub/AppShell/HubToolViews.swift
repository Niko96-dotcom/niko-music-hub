import AppCore
import FeatureArchiveBrowser
import FeatureAudioConverter
import FeatureAudioRecorder
import FeatureBPMTapper
import FeatureDownloader
import FeatureStemSeparation
import SwiftUI

/// Builds each tool's pane and title-bar control: the one place that names every feature module.
/// A tool's view model is built on its first visit and kept in `sessions`, so leaving a tool or
/// closing the window keeps its work.
@MainActor
struct HubToolViews {
    let context: ToolContext
    let archiveViewModel: ArchiveBrowserViewModel
    let router: QuickAccessRouter
    let sessions: HubToolSessions

    func pane(for tool: HubTool) -> AnyView {
        switch tool {
        case .archiveBrowser:
            AnyView(ArchiveBrowserView(context: context, viewModel: archiveViewModel))
        case .bpmTapper:
            AnyView(BPMTapperView(context: context, viewModel: sessions.model(for: tool) {
                BPMTapperViewModel(
                    historyStore: UserDefaultsBPMHistoryStore(preferences: context.preferences),
                    clipboard: PasteboardBPMClipboard()
                )
            }))
        case .wavConverter:
            AnyView(AudioConverterView(context: context, viewModel: sessions.model(for: tool) {
                let viewModel = AudioConverterViewModel(context: context)
                viewModel.bindConverterHandoff(to: router)
                return viewModel
            }))
        case .audioRecorder:
            AnyView(AudioRecorderView(context: context, viewModel: sessions.model(for: tool) {
                AudioRecorderViewModel.make(context: context)
            }))
        case .downloader:
            AnyView(DownloaderView(context: context, viewModel: sessions.model(for: tool) {
                DownloaderViewModel.make(context: context)
            }))
        case .stemSeparation:
            AnyView(StemSeparationView(viewModel: sessions.model(for: tool) {
                StemSeparationViewModel.make(context: context)
            }))
        }
    }

    /// The control the shell shows in the window title bar while `tool` is active.
    func titleBarAccessory(for tool: HubTool) -> AnyView? {
        switch tool {
        case .archiveBrowser: AnyView(ArchiveLayoutToggle(viewModel: archiveViewModel))
        case .bpmTapper, .wavConverter, .audioRecorder, .downloader, .stemSeparation: nil
        }
    }
}
