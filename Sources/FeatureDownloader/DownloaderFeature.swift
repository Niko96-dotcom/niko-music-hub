import AppCore
import SwiftUI

public struct DownloaderFeature: ToolFeature {
    public let metadata = ToolMetadata(
        id: .downloader,
        displayName: "Downloader",
        shortLabel: "Downloader",
        systemImage: "arrow.down.circle",
        handlesEscape: true
    )

    /// Owns the tool session so tab switches reuse the downloader stack.
    @MainActor
    private final class Session {
        var viewModel: DownloaderViewModel?

        nonisolated init() {}
    }

    private let session = Session()

    public init() {}

    @MainActor
    public func makeView(context: ToolContext) -> AnyView {
        AnyView(DownloaderView(context: context, viewModel: viewModel(for: context)))
    }

    @MainActor
    private func viewModel(for context: ToolContext) -> DownloaderViewModel {
        if let viewModel = session.viewModel {
            return viewModel
        }
        let helperProbe = context.helperHealth.probe
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: context.processRunner),
            helperProbe: helperProbe,
            jobRunner: context.jobRunner,
            settingsStore: context.settingsStore,
            simulateRunner: context.processRunner
        )
        let viewModel = DownloaderViewModel(context: context, useCase: useCase)
        session.viewModel = viewModel
        return viewModel
    }
}