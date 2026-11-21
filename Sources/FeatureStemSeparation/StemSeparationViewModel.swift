import AppCore
import Combine
import FeatureDownloader
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// NMH-066: which intake owns the filled primary action.
public enum StemPrimaryIntake: Equatable, Sendable {
    case file
    case youtube
}

@MainActor
public final class StemSeparationViewModel: ObservableObject {
    @Published public var selectedPreset: StemSeparationPreset = StemSeparationPreset.defaultPreset
    @Published public var outputFolderURL: URL = StoredFolderLocation.defaultOutputFolder
    @Published public var droppedFileURL: URL?
    @Published public var youtubeURLText = ""
    @Published public private(set) var isRunning = false
    @Published public private(set) var progress = 0.0
    @Published public private(set) var statusMessage = ""
    @Published public private(set) var errorMessage: String?
    @Published public private(set) var helperNeedsSetup = false
    /// Why an installed helper can't be used, from the last health check.
    /// Nil when the helper is missing or ready. Drops and job errors never
    /// change it, so the setup card keeps the real cause.
    @Published public private(set) var helperSetupDiagnostic: String?
    /// The app's Output Inbox; the Results list on this page is `recentOutputs`.
    public var outputInbox: OutputInboxModel { context.outputInbox }

    /// Every stem this tool made, newest first, for the Results list on this page.
    public var recentOutputs: [OutputInboxItem] {
        outputInbox.items(from: .stemSeparation)
    }

    public let supportedPresets = StemSeparationPreset.allCases

    private let context: ToolContext
    private let service: StemSeparationService
    private let youtubeWorkflow: YouTubeStemSeparationWorkflow?
    private var jobObservationTask: Task<Void, Never>?
    private var helperStatusObservation: AnyCancellable?
    private(set) var currentJobID: Job.ID?
    /// True while the visible error is helper-related and may be cleared when
    /// health becomes ready. Unrelated job/validation errors set this false so
    /// a later ready check never clears them.
    private var helperRelatedErrorActive = false

    public init(
        context: ToolContext,
        service: StemSeparationService,
        youtubeWorkflow: YouTubeStemSeparationWorkflow? = nil
    ) {
        self.context = context
        self.service = service
        self.youtubeWorkflow = youtubeWorkflow
        loadSettings()
    }

    deinit {
        jobObservationTask?.cancel()
    }

    public var canStart: Bool {
        !isRunning && droppedFileURL != nil && !helperNeedsSetup
    }

    /// Helper-missing recovery: open the helper-tool Set Up sheet.
    public func openHubSettingsHelpers() {
        context.router.requestHelperToolSetup()
    }

    public var canStartYouTube: Bool {
        !isRunning && normalizedYouTubeURL() != nil && youtubeWorkflow != nil && !helperNeedsSetup
    }

    public var canCancel: Bool {
        isRunning && currentJobID != nil
    }

    /// NMH-066: exclusive primary intake. A parsable YouTube URL wins over a
    /// dropped file so Stems never shows two filled primaries.
    public var primaryIntake: StemPrimaryIntake {
        normalizedYouTubeURL() != nil ? .youtube : .file
    }

    public func handleDrop(urls: [URL]) -> Bool {
        guard let first = urls.first else { return false }
        let isAudio = Self.allowedDropExtensions.contains(first.pathExtension.lowercased())
        guard isAudio else {
            errorMessage = "That’s not an audio file. Try WAV, AIFF, MP3, M4A or FLAC."
            helperRelatedErrorActive = false
            return false
        }
        droppedFileURL = first
        errorMessage = nil
        helperRelatedErrorActive = false
        statusMessage = "Ready: \(first.lastPathComponent)"
        return true
    }

    // NMH-061: shared allow-list for drop targeting and unit tests.
    nonisolated public static let allowedDropExtensions: Set<String> = ["wav", "aiff", "aif", "mp3", "m4a", "flac"]

    /// NMH-061: URL-based acceptance matching `handleDrop` for unit tests.
    nonisolated public func canAcceptDrop(urls: [URL]) -> Bool {
        guard let first = urls.first else { return false }
        return Self.allowedDropExtensions.contains(first.pathExtension.lowercased())
    }

    /// NMH-061: synchronous targeting check. True when any provider conforms to
    /// an audio UTI or vends a fileURL whose extension is in the allow-list.
    nonisolated public func canAcceptDrop(info: DropInfo) -> Bool {
        var audioTypes: [UTType] = [.audio, .wav, .aiff, .mp3, .mpeg4Audio]
        if let flac = UTType(filenameExtension: "flac") {
            audioTypes.append(flac)
        }
        if let aif = UTType(filenameExtension: "aif") {
            audioTypes.append(aif)
        }
        if let m4a = UTType(filenameExtension: "m4a") {
            audioTypes.append(m4a)
        }
        if audioTypes.contains(where: { info.hasItemsConforming(to: [$0]) }) {
            return true
        }
        for provider in info.itemProviders(for: [.fileURL]) {
            if let name = provider.suggestedName, !name.isEmpty {
                let ext = (name as NSString).pathExtension.lowercased()
                if Self.allowedDropExtensions.contains(ext) {
                    return true
                }
            }
            for identifier in provider.registeredTypeIdentifiers {
                guard let type = UTType(identifier) else { continue }
                if audioTypes.contains(where: { type.conforms(to: $0) }) {
                    return true
                }
            }
        }
        return false
    }

    /// NMH-061: delegate drop entry. Rejects non-audio with the existing error copy.
    public func performDrop(info: DropInfo) -> Bool {
        guard canAcceptDrop(info: info) else {
            errorMessage = "That’s not an audio file. Try WAV, AIFF, MP3, M4A or FLAC."
            helperRelatedErrorActive = false
            return false
        }
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else {
            errorMessage = "That’s not an audio file. Try WAV, AIFF, MP3, M4A or FLAC."
            helperRelatedErrorActive = false
            return false
        }
        Task { @MainActor [weak self] in
            var urls: [URL] = []
            for provider in providers {
                guard let item = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) else { continue }
                if let url = item as? URL {
                    urls.append(url)
                } else if let data = item as? Data {
                    if let url = URL(dataRepresentation: data, relativeTo: nil) {
                        urls.append(url)
                    } else if let string = String(data: data, encoding: .utf8),
                              let url = URL(string: string) {
                        urls.append(url)
                    }
                }
            }
            guard !urls.isEmpty else {
                self?.errorMessage = "That’s not an audio file. Try WAV, AIFF, MP3, M4A or FLAC."
                self?.helperRelatedErrorActive = false
                return
            }
            _ = self?.handleDrop(urls: urls)
        }
        return true
    }

    public func selectFile() {
        guard let url = context.fileActions.chooseAudioFile(prompt: "Choose Audio File") else { return }
        _ = handleDrop(urls: [url])
    }

    public func pickOutputFolder() {
        guard let url = context.fileActions.chooseOutputFolder() else { return }
        outputFolderURL = url
        saveOutputFolder(url)
    }

    public func startSeparation() {
        guard let inputURL = droppedFileURL else { return }
        guard !isRunning else { return }
        guard let destination = loadRunDestination() else { return }

        let request = StemSeparationRequest(
            inputURL: inputURL,
            destination: destination,
            preset: selectedPreset,
            title: nil
        )

        isRunning = true
        progress = 0.0
        errorMessage = nil
        helperRelatedErrorActive = false
        statusMessage = "Starting \(selectedPreset.displayName)…"

        let job = service.startJob(request: request)
        currentJobID = job.id
        observe(job: job)
    }

    public func startYouTubeSeparation() {
        guard !isRunning else { return }
        // Return in the URL field calls this directly; do not download audio
        // that the missing stem helper cannot separate.
        guard !helperNeedsSetup else { return }
        guard let sourceURL = normalizedYouTubeURL() else {
            errorMessage = "Paste a valid YouTube URL."
            helperRelatedErrorActive = false
            return
        }
        guard let youtubeWorkflow else {
            errorMessage = "YouTube to stems is unavailable."
            helperRelatedErrorActive = false
            return
        }

        guard let destination = loadRunDestination() else { return }

        let request = YouTubeStemSeparationRequest(
            sourceURL: sourceURL,
            destination: destination,
            preset: selectedPreset
        )

        isRunning = true
        progress = 0.0
        errorMessage = nil
        helperRelatedErrorActive = false
        statusMessage = "Downloading audio…"

        let job = youtubeWorkflow.startJob(request: request)
        currentJobID = job.id
        observe(job: job)
    }

    public func cancelSeparation() {
        guard let id = currentJobID else { return }
        context.jobRunner.cancelJob(id: id)
    }

    public func clearSelection() {
        droppedFileURL = nil
        statusMessage = ""
    }

    public func clearYouTubeURL() {
        youtubeURLText = ""
        if droppedFileURL == nil {
            statusMessage = ""
        }
    }

    public func reveal(item: OutputInboxItem) {
        context.fileActions.revealInFinder(item.fileURL)
    }

    public func dragURL(for item: OutputInboxItem) -> URL? {
        OutputHandoff.dragFileURL(for: item)
    }

    public func onAppear() {
        context.outputInbox.requestRefresh(.snapshot)
        // The owner probes once and again after an install or a saved path;
        // its answers arrive here.
        context.helperHealth.check(.demucsMlx)
        if helperStatusObservation == nil {
            helperStatusObservation = context.helperHealth.$statuses
                .compactMap { $0[.demucsMlx] }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] status in self?.applyHelperStatus(status) }
        }
    }

    public func chooseHelperPath() {
        guard let url = context.fileActions.chooseExecutable(prompt: "Choose demucs-mlx") else { return }
        do {
            try context.settingsStore.updateSettings { settings in
                settings.helperTools.demucsMlx = url
            }
            // `context.helperHealth` follows the saved path and probes again.
        } catch {
            settingsSaveFailed(error)
        }
    }

    /// Try Again: probe demucs-mlx now.
    public func refreshHelperHealth() {
        let helperHealth = context.helperHealth
        Task { @MainActor [weak self] in
            let status = await helperHealth.recheck(.demucsMlx)
            self?.applyHelperStatus(status)
        }
    }

    private func applyHelperStatus(_ status: HelperToolStatus) {
        switch status {
        case .missing:
            helperNeedsSetup = true
            helperSetupDiagnostic = nil
            errorMessage = StemSeparationHelperCopy.missingBody
            helperRelatedErrorActive = true
        case .ready, .outdated:
            // Only yt-dlp is ever outdated; a demucs-mlx that answers is usable.
            if helperRelatedErrorActive {
                errorMessage = nil
                helperRelatedErrorActive = false
            }
            helperNeedsSetup = false
            helperSetupDiagnostic = nil
        case let .broken(message):
            helperNeedsSetup = true
            helperSetupDiagnostic = Self.startFailureMessage(from: message)
            errorMessage = helperSetupDiagnostic
            helperRelatedErrorActive = true
        }
    }

    static func startFailureMessage(from message: String) -> String {
        let lines = message
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // A Python crash starts with "Traceback (most recent call last):";
        // the exception line at the end names the real cause.
        let cause = DemucsMLXBackend.exceptionLine(in: lines)
            ?? lines.first { !DemucsMLXBackend.isTracebackFrameLine($0) }
            ?? lines.first
            ?? message.trimmingCharacters(in: .whitespacesAndNewlines)
        let limited = String(DemucsMLXBackend.redactPaths(in: cause).prefix(200))
        return "demucs-mlx could not start: \(limited)"
    }

    private func observe(job: Job) {
        jobObservationTask?.cancel()
        let jobRunner = context.jobRunner
        jobObservationTask = Task { @MainActor [weak self] in
            for await current in jobRunner.updates(for: job.id) {
                guard !Task.isCancelled else { return }
                guard self?.applyObservedJob(current, expectedID: job.id) == false else { return }
            }
        }
    }

    private func applyObservedJob(_ current: Job, expectedID: Job.ID) -> Bool {
        guard currentJobID == expectedID else { return true }
        progress = current.progress
        if !current.message.isEmpty {
            statusMessage = current.message
        }
        switch current.state {
        case .completed:
            finish(message: "Stems ready")
            helperRelatedErrorActive = false
            return true
        case .failed:
            finish(message: current.message, error: current.message)
            if current.failureReason == .helperUnavailable {
                helperNeedsSetup = true
                helperRelatedErrorActive = true
            } else {
                helperRelatedErrorActive = false
            }
            return true
        case .canceled:
            finish(message: "Canceled.")
            helperRelatedErrorActive = false
            return true
        case .queued, .running:
            return false
        }
    }

    private func finish(message: String, error: String? = nil) {
        isRunning = false
        currentJobID = nil
        statusMessage = message
        errorMessage = error
    }

    /// One settings read per run. Unreadable settings refuse the run before any
    /// job starts, with the same sentence a failed job shows.
    private func loadRunDestination() -> ToolOutputDestination? {
        do {
            let destination = try ToolOutputDestination.load(from: context.settingsStore)
            outputFolderURL = destination.folder
            return destination
        } catch {
            context.diagnostics.scoped(to: .stemSeparation).log(.error, "Stem settings could not be read: \(error)")
            finish(message: StemSeparationHelperCopy.settingsUnreadable, error: StemSeparationHelperCopy.settingsUnreadable)
            helperRelatedErrorActive = false
            return nil
        }
    }

    private func loadSettings() {
        do {
            let settings = try context.settingsStore.loadSettings()
            outputFolderURL = settings.outputFolder.url
        } catch let error as DecodingError {
            // The settings-repair notice explains unreadable settings and a run
            // refuses with its own sentence, so the header stays as it is.
            context.diagnostics.scoped(to: .stemSeparation).log(.error, "Stem settings could not be read: \(error)")
        } catch {
            diagnosticsError(error)
        }
    }

    private func saveOutputFolder(_ url: URL) {
        do {
            try context.settingsStore.updateSettings { settings in
                settings.outputFolder = StoredFolderLocation(url: url)
            }
        } catch {
            settingsSaveFailed(error)
        }
    }

    /// Settings that no longer decode get a plain sentence; the decoding error
    /// goes to diagnostics only. Any other failure keeps its own reason.
    private func settingsSaveFailed(_ error: Error) {
        guard error is DecodingError else { return diagnosticsError(error) }
        statusMessage = StemSeparationHelperCopy.settingsUnreadableNotSaved
        context.diagnostics.scoped(to: .stemSeparation).log(.error, "Stem settings could not be saved: \(error)")
    }

    private func normalizedYouTubeURL() -> URL? {
        let trimmed = youtubeURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(),
              Self.isApprovedYouTubeHost(host) else {
            return nil
        }
        return url
    }

    static func isApprovedYouTubeHost(_ host: String) -> Bool {
        host == "youtube.com"
            || host.hasSuffix(".youtube.com")
            || host == "youtu.be"
            || host.hasSuffix(".youtu.be")
    }

    private func diagnosticsError(_ error: Error) {
        statusMessage = error.localizedDescription
        context.diagnostics.scoped(to: .stemSeparation).log(.error, "Stem separation failed: \(error.localizedDescription)")
    }
}

public extension StemSeparationViewModel {
    /// Stem separation wired to the app's context: demucs-mlx for files, yt-dlp then demucs-mlx for
    /// YouTube links (the one allowed feature edge, Stem Separation → Downloader).
    static func make(context: ToolContext) -> StemSeparationViewModel {
        let settingsStore = context.settingsStore
        let helperProbe = context.helperHealth.probe
        let backend = DemucsMLXBackend(
            commandBuilder: DemucsMLXCommandBuilder(locator: helperProbe.locator),
            runner: context.processRunner,
            settingsProvider: {
                try settingsStore.loadSettings().helperTools
            }
        )
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: context.outputInbox.store,
            jobRunner: context.jobRunner
        )
        let downloaderUseCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: context.processRunner),
            helperProbe: helperProbe,
            jobRunner: context.jobRunner,
            settingsStore: context.settingsStore,
            simulateRunner: context.processRunner
        )
        let youtubeWorkflow = YouTubeStemSeparationWorkflow(
            downloader: YtDlpYouTubeAudioDownloader(useCase: downloaderUseCase),
            stemService: service,
            jobRunner: context.jobRunner
        )
        return StemSeparationViewModel(
            context: context,
            service: service,
            youtubeWorkflow: youtubeWorkflow
        )
    }
}
