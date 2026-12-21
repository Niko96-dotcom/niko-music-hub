import Foundation
import NikoMusicCore

public struct DownloadJobOptions: Sendable {
    public var sourceURL: URL
    public var outputDirectory: URL
    public var fileNameTemplate: String
    public var formatSelection: DownloadFormatSelection
    public var retries: Int
    public var playlistMode: DownloadPlaylistMode

    public init(
        sourceURL: URL,
        outputDirectory: URL,
        fileNameTemplate: String = DownloadRequest.defaultOutputTemplate,
        formatSelection: DownloadFormatSelection = .default,
        retries: Int = 3,
        playlistMode: DownloadPlaylistMode = .single
    ) {
        self.sourceURL = sourceURL
        self.outputDirectory = outputDirectory
        self.fileNameTemplate = fileNameTemplate
        self.formatSelection = formatSelection
        self.retries = retries
        self.playlistMode = playlistMode
    }
}

enum DownloadUseCaseError: LocalizedError, Sendable, Equatable {
    /// yt-dlp is missing, outdated or broken (never `.ready`).
    case ytDlpUnavailable(HelperToolStatus)
    case unsupportedURL(String)
    /// Typed external failure from the adapter contract (kind, retryability,
    /// and kept verified outputs travel in the payload; never parsed text).
    case failed(DownloadFailure)
    /// Pure skip: only verified pre-existing outputs, nothing newly written.
    case alreadyDownloaded
    case outputNotFound
    /// Retry exited 0 with zero outputs after an earlier attempt produced
    /// verified files; those files stay published on the job.
    case retryProducedNoOutput
    /// Stored settings could not be read; the download never starts on defaults.
    case settingsUnreadable

    var errorDescription: String? {
        switch self {
        case let .ytDlpUnavailable(status):
            return DownloaderCopy.ytDlpProblem(status)
        case let .unsupportedURL(message):
            return "This URL is not supported or yt-dlp could not access it. \(message)"
        case let .failed(failure):
            return "Download failed: \(failure.message)"
        case .alreadyDownloaded:
            return DownloaderCopy.alreadyExistsInInbox
        case .outputNotFound:
            return "No output files found after download."
        case .retryProducedNoOutput:
            return "The retry finished without new files. Files from the earlier attempt were kept."
        case .settingsUnreadable:
            return DownloaderCopy.settingsUnreadable
        }
    }
}

extension DownloadUseCaseError: JobFailureReasonProviding {
    var jobFailureReason: JobFailureReason? {
        switch self {
        case .ytDlpUnavailable:
            // Downloader-tool-specific helper signal; Stems demucs setup keys
            // only on `helperUnavailable`.
            return .downloaderHelperUnavailable
        case .alreadyDownloaded:
            return .downloadAlreadyExists
        case .failed, .unsupportedURL, .outputNotFound, .retryProducedNoOutput, .settingsUnreadable:
            return nil
        }
    }
}

public protocol DownloaderUseCaseRunning: Sendable {
    func simulateAndEnqueue(url: URL, options: DownloadJobOptions) async throws -> Job
}

final class DownloaderUseCase: DownloaderUseCaseRunning, Sendable {
    static let jobTitlePrefix = "Download: "
    /// The jobs strip shows `Downloading “title”`, also for a start whose title
    /// lookup is still running (`DownloaderViewModel`).
    static let activityVerb = "Downloading"
    private let downloader: any DownloadRunning
    private let helperProbe: HelperToolProbe
    private let helperHealth: HelperToolHealth?
    private let jobRunner: any JobRunning
    private let settingsStore: any SettingsStore
    private let simulateRunner: any ExternalProcessRunning
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var locator: HelperToolLocator { helperProbe.locator }

    /// `helperHealth` gets the answer of the check at download start. `sleep` waits out the retry backoff in
    /// seconds; tests pass one that returns at once.
    init(
        downloader: any DownloadRunning,
        helperProbe: HelperToolProbe,
        helperHealth: HelperToolHealth? = nil,
        jobRunner: any JobRunning,
        settingsStore: any SettingsStore,
        simulateRunner: any ExternalProcessRunning,
        sleep: (@Sendable (TimeInterval) async throws -> Void)? = nil
    ) {
        self.downloader = downloader
        self.helperProbe = helperProbe
        self.helperHealth = helperHealth
        self.jobRunner = jobRunner
        self.settingsStore = settingsStore
        self.simulateRunner = simulateRunner
        // The default lives here, not in the signature: an async closure as a default
        // argument is emitted into every calling module (see `HubTerminationCoordinator`).
        self.sleep = sleep ?? { seconds in try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
    }

    func simulateAndEnqueue(url: URL, options: DownloadJobOptions) async throws -> Job {
        let settings = try loadSettingsForDownload()

        // The version check and the title lookup each start yt-dlp, which can take seconds, so they run at the
        // same time. The check decides: when it fails, leaving this scope cancels the lookup and waits for it,
        // and the lookup's own answer or error is dropped.
        async let title = lookUpTitle(url: url, options: options, settings: settings.helperTools)
        let status = await checkYtDlp(settings: settings.helperTools)
        try Task.checkCancellation()
        guard case .ready = status else {
            throw DownloadUseCaseError.ytDlpUnavailable(status)
        }
        let simulateTitle = try await title

        let capturedUseCase = self
        let capturedURL = url
        let capturedOptions = options

        let job = jobRunner.enqueue(
            title: Self.jobTitlePrefix + simulateTitle,
            sourceToolID: .downloader,
            activityVerb: Self.activityVerb,
            cancelTarget: .download
        ) { progress in
            let result = try await capturedUseCase.downloadResultWithRetry(
                url: capturedURL,
                options: capturedOptions,
                progress: progress
            )
            // Terminal Download-pane presentation only: an all-existing typed
            // outcome surfaces as the Job's informational skip reason.
            // Direct download() below returns these URLs as success instead.
            if result.freshOutputURLs.isEmpty, !result.alreadyExistingOutputURLs.isEmpty {
                throw DownloadUseCaseError.alreadyDownloaded
            }
            progress.update(progress: 1, message: "Downloaded")
        }

        return job
    }

    private func checkYtDlp(settings: HelperToolSettings) async -> HelperToolStatus {
        guard let helperHealth else { return await helperProbe.status(of: .ytDlp, settings: settings) }
        return await helperHealth.checkForRun(.ytDlp, settings: settings)
    }

    /// Asks yt-dlp for the media title, which names the job.
    private func lookUpTitle(url: URL, options: DownloadJobOptions, settings: HelperToolSettings) async throws -> String {
        guard let ytDlpURL = locator.resolve(.ytDlp, settings: settings) else {
            throw DownloadUseCaseError.ytDlpUnavailable(.missing)
        }

        let simulateRequest = ExternalProcessRequest(
            executableURL: ytDlpURL,
            arguments: YtDlpDownloadCommandBuilder.simulateArguments(
                formatSelection: options.formatSelection,
                sourceURL: url,
                ffmpegLocationURL: DownloaderHelperToolResolver.ffmpegLocationURL(settings: settings, locator: locator),
                playlistMode: options.playlistMode
            ),
            environment: DownloaderHelperToolResolver.processEnvironment(settings: settings, locator: locator),
            timeoutSeconds: 30
        )

        do {
            let result = try await simulateRunner.run(simulateRequest)
            if result.exitCode != 0 {
                throw DownloadUseCaseError.failed(DownloadFailure(
                    kind: .processFailed,
                    message: Self.ytDlpFailureMessage(from: result),
                    isRetryable: false,
                    outputs: []
                ))
            }
            // Playlist mode prints one title per entry; name the job after the first.
            let title = result.standardOutput
                .split(whereSeparator: \.isNewline)
                .lazy
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? ""
            return title.isEmpty ? Self.fallbackJobTitle(for: url) : title
        } catch let error as DownloadUseCaseError {
            throw error
        } catch {
            if error is CancellationError {
                throw error
            }
            throw DownloadUseCaseError.failed(DownloadFailure(
                kind: .processFailed,
                message: error.localizedDescription,
                isRetryable: false,
                outputs: []
            ))
        }
    }

    /// Direct download for programmatic consumers (e.g. Stems): pre-existing
    /// verified outputs return as success so the workflow continues. Never
    /// throws `alreadyDownloaded`; that mapping lives only in the
    /// `simulateAndEnqueue` Job closure above.
    @discardableResult
    func download(url: URL, options: DownloadJobOptions, progress: JobProgress) async throws -> [URL] {
        let result = try await downloadResultWithRetry(url: url, options: options, progress: progress)
        return result.outputURLs
    }

    /// Typed retry core: accumulates deduped verified outputs (fresh wins)
    /// across attempts, retains them on final failure, and returns the typed
    /// outcome. Callers map provenance to presentation.
    private func downloadResultWithRetry(url: URL, options: DownloadJobOptions, progress: JobProgress) async throws -> DownloadResult {
        var accumulated: [VerifiedDownloadOutput] = []
        var lastError: Error?

        for attempt in 0..<options.retries {
            do {
                let settings = try loadSettingsForDownload()
                guard let ytDlpURL = locator.resolve(.ytDlp, settings: settings.helperTools) else {
                    throw DownloadUseCaseError.ytDlpUnavailable(.missing)
                }

                let request = DownloadRequest(
                    ytDlpURL: ytDlpURL,
                    sourceURL: url,
                    outputDirectory: options.outputDirectory,
                    outputTemplate: options.fileNameTemplate,
                    formatSelection: options.formatSelection,
                    ffmpegLocationURL: DownloaderHelperToolResolver.ffmpegLocationURL(settings: settings.helperTools, locator: locator),
                    helperSearchDirectories: DownloaderHelperToolResolver.helperSearchDirectories(settings: settings.helperTools, locator: locator),
                    playlistMode: options.playlistMode
                )

                let result = try await downloader.download(request) { line in
                    progress.log(line)
                    if let progressPct = Self.parseProgress(from: line) {
                        progress.update(progress: progressPct, message: nil)
                    }
                }

                // Fail-closed: nonzero exit can never be success, even when a
                // custom conformer returns nil failure. No presentation-text
                // retry inference: conservative non-retryable.
                let effectiveFailure: DownloadFailure? = {
                    if let failure = result.failure { return failure }
                    if result.exitCode != 0 {
                        let trimmed = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                        let message = trimmed.isEmpty
                            ? "yt-dlp exited with code \(result.exitCode)."
                            : trimmed
                        return DownloadFailure(
                            kind: .processFailed,
                            message: message,
                            isRetryable: false,
                            outputs: result.outputs
                        )
                    }
                    return nil
                }()

                // Accumulate across attempts so a retryable failure that
                // produced a good file never loses it to a later empty
                // attempt. Fresh provenance wins (a later skip of the same
                // file stays fresh).
                accumulated = Self.mergingAccumulated(accumulated, with: result.outputs)
                Self.publishVerifiedOutputs(accumulated, progress: progress)

                // Typed adapter outcome: verified outputs are kept on the
                // (failed) job even when the run did not fully succeed, so a
                // partial playlist still exposes completed items.
                if let failure = effectiveFailure {
                    var merged = failure
                    merged.outputs = accumulated
                    throw DownloadUseCaseError.failed(merged)
                }

                // Success requires verified outputs from the current attempt:
                // an earlier retryable attempt may have produced outputs, but a
                // final exit-0 with zero outputs must still fail (previously an
                // empty final output meant failure). Accumulated outputs were
                // already published, so the failed Job keeps them. With
                // accumulated outputs the failure names the kept retry files
                // instead of claiming none were found.
                if result.outputs.isEmpty {
                    throw accumulated.isEmpty
                        ? DownloadUseCaseError.outputNotFound
                        : DownloadUseCaseError.retryProducedNoOutput
                }

                // Success returns only the current attempt's outputs, in
                // order, so a later format is not shadowed by an earlier
                // attempt's file. Fresh provenance wins per path so an
                // earlier fresh write is not re-reported as a pure skip.
                let freshPaths = Set(accumulated.filter { !$0.isAlreadyExisting }.map { $0.url.standardizedFileURL.path })
                let currentOutputs = result.outputs.map { output -> VerifiedDownloadOutput in
                    if output.isAlreadyExisting, freshPaths.contains(output.url.standardizedFileURL.path) {
                        return VerifiedDownloadOutput(url: output.url, isAlreadyExisting: false)
                    }
                    return output
                }

                return DownloadResult(
                    outputs: currentOutputs,
                    sourceURL: url,
                    exitCode: result.exitCode,
                    standardError: result.standardError,
                    failure: nil
                )
            } catch {
                // Adapter-thrown typed failures carry salvaged verified
                // outputs; merge them so the failed job keeps partial
                // playlist success. Cancellation propagates unchanged.
                if error is CancellationError {
                    throw error
                }
                let normalized: Error
                if let downloadError = error as? DownloadError,
                   case let .failed(failure) = downloadError {
                    accumulated = Self.mergingAccumulated(accumulated, with: failure.outputs)
                    Self.publishVerifiedOutputs(accumulated, progress: progress)
                    var merged = failure
                    merged.outputs = accumulated
                    normalized = DownloadUseCaseError.failed(merged)
                } else if let useCaseError = error as? DownloadUseCaseError,
                          case let .failed(failure) = useCaseError {
                    accumulated = Self.mergingAccumulated(accumulated, with: failure.outputs)
                    Self.publishVerifiedOutputs(accumulated, progress: progress)
                    var merged = failure
                    merged.outputs = accumulated
                    normalized = DownloadUseCaseError.failed(merged)
                } else {
                    normalized = error
                }
                lastError = normalized

                if !Self.isRetryable(error: normalized) {
                    throw normalized
                }

                if attempt < options.retries - 1 {
                    let backoffSeconds = pow(2.0, Double(attempt + 1))
                    progress.log("Retry \(attempt + 2)/\(options.retries) in \(Int(backoffSeconds))s...")
                    try await self.sleep(backoffSeconds)
                }
            }
        }

        throw lastError ?? DownloadUseCaseError.failed(DownloadFailure(
            kind: .processFailed,
            message: "Unknown error after \(CountCopy.count(options.retries, "retry", plural: "retries"))",
            isRetryable: false,
            outputs: accumulated
        ))
    }

    /// Deduped merge keyed by standardized path; fresh wins so a later skip
    /// of the same file never downgrades an earlier fresh write (and vice
    /// versa an earlier skip upgraded by a later fresh write).
    private static func mergingAccumulated(
        _ base: [VerifiedDownloadOutput],
        with additional: [VerifiedDownloadOutput]
    ) -> [VerifiedDownloadOutput] {
        var ordered = base
        var indexByKey: [String: Int] = [:]
        for (index, output) in ordered.enumerated() {
            indexByKey[output.url.standardizedFileURL.path] = index
        }
        for output in additional {
            let key = output.url.standardizedFileURL.path
            if let index = indexByKey[key] {
                if ordered[index].isAlreadyExisting, !output.isAlreadyExisting {
                    ordered[index] = VerifiedDownloadOutput(
                        url: ordered[index].url,
                        isAlreadyExisting: false
                    )
                }
            } else {
                indexByKey[key] = ordered.count
                ordered.append(output)
            }
        }
        return ordered
    }

    /// Publishes verified adapter outputs to the job (flat: the job carries
    /// structured URLs, provenance was already consumed for the typed policy).
    private static func publishVerifiedOutputs(_ outputs: [VerifiedDownloadOutput], progress: JobProgress) {
        let urls = outputs.map(\.url)
        progress.setOutputFileURLs(urls)
        for outputURL in urls {
            progress.log("Output file: \(outputURL.path)")
        }
    }

    static func parseProgress(from line: String) -> Double? {
        DownloaderProgressParsing.parseNormalizedProgress(from: line)
    }

    /// Unreadable settings refuse the download with a plain sentence instead of
    /// the decoding error; the helper and output paths are never guessed.
    private func loadSettingsForDownload() throws -> AppSettings {
        do {
            return try settingsStore.loadSettings()
        } catch {
            throw DownloadUseCaseError.settingsUnreadable
        }
    }

    private static func isRetryable(error: Error) -> Bool {
        // Typed recovery only: retryability arrives explicitly from the
        // adapter contract. Unknown/internal messages — even ones mentioning
        // timeouts or 403s — fail closed.
        if error is CancellationError {
            return false
        }
        if let useCaseError = error as? DownloadUseCaseError {
            if case let .failed(failure) = useCaseError {
                return failure.isRetryable
            }
            return false
        }
        if let downloadError = error as? DownloadError,
           case let .failed(failure) = downloadError {
            return failure.isRetryable
        }
        return false
    }

    static func fallbackJobTitle(for url: URL) -> String {
        let path = url.path
        let genericComponents: Set<String> = ["/", "watch", "playlist"]
        if path.isEmpty || genericComponents.contains(url.lastPathComponent) {
            return url.host ?? "media"
        }
        return url.lastPathComponent
    }

    static func ytDlpFailureMessage(from result: ExternalProcessResult) -> String {
        let stderr = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty {
            return stderr
        }
        let stdout = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty {
            return stdout
        }
        return "yt-dlp exited with code \(result.exitCode)."
    }
}
