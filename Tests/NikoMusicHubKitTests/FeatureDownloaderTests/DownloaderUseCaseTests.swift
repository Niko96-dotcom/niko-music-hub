@testable import NikoMusicHubKit
import CoreTestSupport
import HubTestSupport
import XCTest

final class DownloaderUseCaseTests: XCTestCase {
    private func ytDlpLocator() -> HelperToolLocator {
        HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { $0 == "/opt/homebrew/bin/yt-dlp" }
        )
    }

    private func helperProbe(runner: any ExternalProcessRunning) -> HelperToolProbe {
        HelperToolProbe(runner: runner, referenceDate: YtDlpVersionPolicy.parseVersionDate("2026.09.27"), locator: ytDlpLocator())
    }

    func testYtDlpFailureMessageFallsBackToStdout() {
        let result = ExternalProcessResult(
            exitCode: 1,
            standardOutput: "only stdout",
            standardError: ""
        )
        XCTAssertEqual(DownloaderUseCase.ytDlpFailureMessage(from: result), "only stdout")
    }

    func testSimulateFailureDoesNotEnqueueJob() async {
        let simulateRunner = SimulateFailureRunner()
        let jobRunner = SpyJobRunner()
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(),
            simulateRunner: simulateRunner
        )

        let url = URL(string: "https://example.com/watch?v=bad")!
        let options = DownloadJobOptions(
            sourceURL: url,
            outputDirectory: URL(fileURLWithPath: "/tmp/out")
        )

        do {
            _ = try await useCase.simulateAndEnqueue(url: url, options: options)
            XCTFail("Expected simulate failure")
        } catch let error as DownloadUseCaseError {
            guard case let .failed(failure) = error else {
                XCTFail("Expected typed failure, got \(error)")
                return
            }
            XCTAssertFalse(failure.isRetryable)
            XCTAssertTrue(failure.message.contains("Video unavailable"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(simulateRunner.runCount, 1)
        XCTAssertEqual(jobRunner.enqueueCount, 0)
    }

    func testPlaylistSimulateUsesFirstTitleLineForJobName() async throws {
        let simulateRunner = SimulateTitleRunner(title: "\nFirst Song\nSecond Song\nThird Song\n")
        let jobRunner = SpyJobRunner()
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(),
            simulateRunner: simulateRunner
        )

        let url = URL(string: "https://www.youtube.com/playlist?list=PLfixture")!
        _ = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(
                sourceURL: url,
                outputDirectory: URL(fileURLWithPath: "/tmp/out")
            )
        )

        XCTAssertEqual(jobRunner.lastTitle, "Download: First Song")
    }

    func testNonZeroExitKeepsVerifiedOutputsOnFailedJob() async throws {
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("usecase-partial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let freshURL = outputDir.appendingPathComponent("fresh-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: freshURL.path, contents: Data("x".utf8))
        let existingURL = outputDir.appendingPathComponent("existing-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: existingURL.path, contents: Data("x".utf8))
        let jobRunner = JobRunner()
        let useCase = DownloaderUseCase(
            downloader: PartialFailureDownloader(urls: [
                VerifiedDownloadOutput(url: freshURL, isAlreadyExisting: false),
                VerifiedDownloadOutput(url: existingURL, isAlreadyExisting: true),
            ]),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(outputRoot: outputDir),
            simulateRunner: SimulateTitleRunner()
        )

        let url = URL(string: "https://example.com/playlist?list=abc")!
        let job = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(sourceURL: url, outputDirectory: outputDir, retries: 1)
        )

        let finished = try await waitForJob(job.id, in: jobRunner)
        XCTAssertEqual(finished.state, .failed)
        XCTAssertNil(finished.failureReason)
        XCTAssertEqual(Set(finished.outputFileURLs), Set([freshURL, existingURL]))
        XCTAssertTrue(finished.message.contains("403"))
    }

    func testPureSkipFailsWithAlreadyExistsReasonAndKeepsOutputs() async throws {
        let outputDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("usecase-skip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: outputDir) }
        let existingURL = outputDir.appendingPathComponent("existing-\(UUID().uuidString).mp4")
        FileManager.default.createFile(atPath: existingURL.path, contents: Data("x".utf8))
        let jobRunner = JobRunner()
        let useCase = DownloaderUseCase(
            downloader: SuccessfulDownloader(outputs: [
                VerifiedDownloadOutput(url: existingURL, isAlreadyExisting: true),
            ]),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(outputRoot: outputDir),
            simulateRunner: SimulateTitleRunner()
        )

        let url = URL(string: "https://example.com/watch?v=skip")!
        let job = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(sourceURL: url, outputDirectory: outputDir, retries: 1)
        )

        let finished = try await waitForJob(job.id, in: jobRunner)
        XCTAssertEqual(finished.state, .failed)
        XCTAssertEqual(finished.failureReason, .downloadAlreadyExists)
        XCTAssertEqual(finished.outputFileURLs, [existingURL])
    }

    func testMissingYtDlpFailsWithDownloaderHelperReason() async throws {
        let missingLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { _ in false }
        )
        let jobRunner = JobRunner()
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: HelperToolProbe(runner: SimulateTitleRunner(), locator: missingLocator),
            jobRunner: jobRunner,
            settingsStore: FixedSettingsStore(AppSettings(
                outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/out")),
                helperTools: HelperToolSettings(ytDlp: nil)
            )),
            simulateRunner: CapturingSimulateRunner()
        )
        let url = URL(string: "https://example.com/watch?v=ok")!
        do {
            _ = try await useCase.simulateAndEnqueue(
                url: url,
                options: DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"))
            )
            XCTFail("Expected missing helper error")
        } catch let error as DownloadUseCaseError {
            XCTAssertEqual(error.jobFailureReason, .downloaderHelperUnavailable)
            XCTAssertNotEqual(error.jobFailureReason, .helperUnavailable)
        }
    }

    func testSimulateUsesFormatSelectionAndNoPlaylist() async throws {
        let simulateRunner = CapturingSimulateRunner()
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: SpyJobRunner(),
            settingsStore: downloaderSettingsStore(),
            simulateRunner: simulateRunner
        )

        let url = URL(string: "https://example.com/watch?v=ok")!
        _ = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(
                sourceURL: url,
                outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                formatSelection: DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .wav)
            )
        )

        let wavArgs = try XCTUnwrap(simulateRunner.lastRequest?.arguments)
        XCTAssertTrue(wavArgs.contains("--simulate"))
        XCTAssertTrue(wavArgs.contains("--no-playlist"))
        XCTAssertTrue(wavArgs.contains("--extract-audio"))
        XCTAssertTrue(wavArgs.contains("wav"))
        XCTAssertTrue(wavArgs.contains("--force-ipv4"))
        XCTAssertEqual(simulateRunner.lastRequest?.timeoutSeconds, 30)

        simulateRunner.reset()
        _ = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(
                sourceURL: url,
                outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                formatSelection: DownloadFormatSelection(mediaKind: .videoWithAudio, videoQuality: .mp4_720)
            )
        )
        let videoArgs = try XCTUnwrap(simulateRunner.lastRequest?.arguments)
        XCTAssertTrue(videoArgs.contains { $0.contains("height<=720") })
        XCTAssertTrue(videoArgs.contains("--no-playlist"))
    }

    func testPlaylistModeOmitsNoPlaylistFlag() throws {
        let request = DownloadRequest(
            ytDlpURL: URL(fileURLWithPath: "/usr/local/bin/yt-dlp"),
            sourceURL: URL(string: "https://example.com/playlist?list=abc")!,
            outputDirectory: URL(fileURLWithPath: "/tmp/out"),
            playlistMode: .playlist
        )
        let args = YtDlpDownloadCommandBuilder.downloadArguments(
            for: request,
            partialDirectory: request.outputDirectory.appendingPathComponent(".nmh-partial-test", isDirectory: true)
        )
        XCTAssertFalse(args.contains("--no-playlist"))
        // `--max-downloads` makes yt-dlp exit 101 at the cap, which fails the job.
        XCTAssertFalse(args.contains("--max-downloads"))
        let itemsIndex = try XCTUnwrap(args.firstIndex(of: "--playlist-items"))
        XCTAssertEqual(args[itemsIndex + 1], "1:\(DownloadPlaylistMode.playlist.maxEntries!)")

        let simulateArgs = YtDlpDownloadCommandBuilder.simulateArguments(
            formatSelection: request.formatSelection,
            sourceURL: request.sourceURL,
            ffmpegLocationURL: nil,
            playlistMode: .playlist
        )
        XCTAssertFalse(simulateArgs.contains("--max-downloads"))
        // The simulate run only names the job, so it lists one flat entry
        // instead of extracting the whole playlist under its short timeout.
        XCTAssertTrue(simulateArgs.contains("--flat-playlist"))
        let simulateItemsIndex = try XCTUnwrap(simulateArgs.firstIndex(of: "--playlist-items"))
        XCTAssertEqual(simulateArgs[simulateItemsIndex + 1], "1")
        let simulatePrintIndex = try XCTUnwrap(simulateArgs.firstIndex(of: "--print"))
        XCTAssertEqual(simulateArgs[simulatePrintIndex + 1], "%(playlist_title,title)s")
    }

    func testAudioPostProcessingRequestCarriesConfiguredFFmpegLocationAndHelperPath() async throws {
        let outputURL = URL(fileURLWithPath: "/tmp/out/Sample.wav")
        let downloader = CapturingDownloader(outputs: [
            VerifiedDownloadOutput(url: outputURL, isAlreadyExisting: false),
        ])
        let jobRunner = JobRunner()
        let helperDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloader-helper-tools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: helperDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: helperDirectory) }
        _ = FileManager.default.createFile(atPath: helperDirectory.appendingPathComponent("ffmpeg").path, contents: Data())
        _ = FileManager.default.createFile(atPath: helperDirectory.appendingPathComponent("ffprobe").path, contents: Data())
        _ = FileManager.default.createFile(atPath: helperDirectory.appendingPathComponent("yt-dlp").path, contents: Data())
        let ffmpegURL = helperDirectory.appendingPathComponent("ffmpeg")
        let ffprobeURL = helperDirectory.appendingPathComponent("ffprobe")
        let ytDlpURL = helperDirectory.appendingPathComponent("yt-dlp")
        let settings = AppSettings(
            outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/out")),
            helperTools: HelperToolSettings(
                ffmpeg: ffmpegURL,
                ffprobe: ffprobeURL,
                ytDlp: ytDlpURL
            )
        )
        let fixtureLocator = HelperToolLocator(
            managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
            systemDirectories: [],
            isExecutable: { [ffmpegURL.path, ffprobeURL.path, ytDlpURL.path].contains($0) }
        )
        let useCase = DownloaderUseCase(
            downloader: downloader,
            helperProbe: HelperToolProbe(
                runner: SimulateTitleRunner(),
                // Close to the fake's 2026.08.19 so the freshness policy passes on any day (with today it
                // failed from 2026-11-18, 90 days after the fake's version).
                referenceDate: Date(timeIntervalSince1970: 1_790_000_000),
                locator: fixtureLocator
            ),
            jobRunner: jobRunner,
            settingsStore: FixedSettingsStore(settings),
            simulateRunner: SimulateTitleRunner()
        )

        let url = URL(string: "https://example.com/audio")!
        let job = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(
                sourceURL: url,
                outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                formatSelection: DownloadFormatSelection(mediaKind: .audioOnly, audioContainer: .wav)
            )
        )

        let completed = try await waitForJob(job.id, in: jobRunner)
        XCTAssertEqual(completed.state, .completed)
        let request = try XCTUnwrap(downloader.requests.first)
        XCTAssertEqual(request.ffmpegLocationURL, helperDirectory)
        XCTAssertTrue(request.helperSearchDirectories.contains(helperDirectory))
    }

    func testMissingYtDlpUsesInstallToolsCopy() async {
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: HelperToolProbe(
                runner: SimulateTitleRunner(),
                locator: HelperToolLocator(
                    managedRoot: URL(fileURLWithPath: "/nonexistent-managed"),
                    systemDirectories: [],
                    isExecutable: { _ in false }
                )
            ),
            jobRunner: SpyJobRunner(),
            settingsStore: FixedSettingsStore(AppSettings(
                outputFolder: StoredFolderLocation(url: URL(fileURLWithPath: "/tmp/out")),
                helperTools: HelperToolSettings(ytDlp: nil)
            )),
            simulateRunner: CapturingSimulateRunner()
        )
        let url = URL(string: "https://example.com/watch?v=ok")!
        do {
            _ = try await useCase.simulateAndEnqueue(
                url: url,
                options: DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"))
            )
            XCTFail("Expected missing error")
        } catch let error as DownloadUseCaseError {
            XCTAssertEqual(error, .ytDlpUnavailable(.missing))
            XCTAssertEqual(error.errorDescription, "yt-dlp is not installed. Use Install Tools, or choose it in Settings → Helpers.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testUnreadableSettingsRefuseSimulateAndDirectDownloadWithThePlainSentence() async throws {
        let suite = "DownloaderUseCaseTests.unreadable.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(#"{"vault":{"spaceIntent":"bogus"}}"#.utf8), forKey: "nikoMusicHub.settings")
        let simulateRunner = SimulateFailureRunner()
        let jobRunner = SpyJobRunner()
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: UserDefaultsSettingsStore(userDefaults: defaults),
            simulateRunner: simulateRunner
        )
        let url = URL(string: "https://example.com/watch?v=unreadable")!
        let options = DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"), retries: 1)

        do {
            _ = try await useCase.simulateAndEnqueue(url: url, options: options)
            XCTFail("Expected a settings refusal")
        } catch {
            XCTAssertEqual(error as? DownloadUseCaseError, .settingsUnreadable)
            XCTAssertEqual(error.localizedDescription, DownloaderCopy.settingsUnreadable)
        }
        do {
            _ = try await useCase.download(
                url: url,
                options: options,
                progress: JobProgress(updateHandler: { _, _ in }, logHandler: { _ in })
            )
            XCTFail("Expected a settings refusal")
        } catch {
            XCTAssertEqual(error as? DownloadUseCaseError, .settingsUnreadable)
            XCTAssertEqual(error.localizedDescription, DownloaderCopy.settingsUnreadable)
        }
        XCTAssertEqual(simulateRunner.runCount, 0)
        XCTAssertEqual(jobRunner.enqueueCount, 0)
    }

    func testDirectDownloadWithAllExistingReturnsURLsInsteadOfThrowing() async throws {
        let existingURL = URL(fileURLWithPath: "/tmp/out/existing-\(UUID().uuidString).mp4")
        let useCase = DownloaderUseCase(
            downloader: SuccessfulDownloader(outputs: [
                VerifiedDownloadOutput(url: existingURL, isAlreadyExisting: true),
            ]),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: SpyJobRunner(),
            settingsStore: downloaderSettingsStore(),
            simulateRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let sourceURL = URL(string: "https://example.com/watch?v=skip")!
        let outputs = try await useCase.download(
            url: sourceURL,
            options: DownloadJobOptions(
                sourceURL: sourceURL,
                outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                retries: 1
            ),
            progress: JobProgress(updateHandler: { _, _ in }, logHandler: { _ in })
        )
        XCTAssertEqual(outputs, [existingURL])
    }

    func testRetrySkipOfSameFileCompletesJobInsteadOfAlreadyExists() async throws {
        let fileURL = URL(fileURLWithPath: "/tmp/out/same-job-\(UUID().uuidString).mp4")
        let jobRunner = JobRunner()
        let useCase = DownloaderUseCase(
            downloader: FreshFailureThenSkipSuccessDownloader(fileURL: fileURL),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(),
            simulateRunner: SimulateTitleRunner(),
            sleep: noBackoff
        )
        let url = URL(string: "https://example.com/watch?v=same")!
        let job = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"), retries: 2)
        )
        let finished = try await waitForJob(job.id, in: jobRunner)
        XCTAssertEqual(finished.state, .completed)
        XCTAssertNil(finished.failureReason)
        XCTAssertEqual(finished.outputFileURLs, [fileURL])
    }

    func testRetryEmptyFinalSuccessFailsWhilePreservingAccumulatedOutput() async throws {
        let fileURL = URL(fileURLWithPath: "/tmp/out/empty-final-\(UUID().uuidString).mp4")
        let downloader = FreshFailureThenEmptySuccessDownloader(fileURL: fileURL)
        let jobRunner = JobRunner()
        let useCase = DownloaderUseCase(
            downloader: downloader,
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: jobRunner,
            settingsStore: downloaderSettingsStore(),
            simulateRunner: SimulateTitleRunner(),
            sleep: noBackoff
        )
        let url = URL(string: "https://example.com/watch?v=empty-final")!
        let job = try await useCase.simulateAndEnqueue(
            url: url,
            options: DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"), retries: 2)
        )
        let finished = try await waitForJob(job.id, in: jobRunner)
        XCTAssertEqual(finished.state, .failed)
        XCTAssertNil(finished.failureReason)
        XCTAssertEqual(finished.outputFileURLs, [fileURL])
        XCTAssertEqual(finished.message, "The retry finished without new files. Files from the earlier attempt were kept.")
        XCTAssertEqual(downloader.attemptCount, 2)
    }

    func testSingleEmptySuccessFailsWithOutputNotFound() async throws {
        let useCase = DownloaderUseCase(
            downloader: SuccessfulDownloader(outputs: []),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: SpyJobRunner(),
            settingsStore: downloaderSettingsStore(),
            simulateRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let sourceURL = URL(string: "https://example.com/watch?v=empty")!

        do {
            _ = try await useCase.download(
                url: sourceURL,
                options: DownloadJobOptions(
                    sourceURL: sourceURL,
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    retries: 2
                ),
                progress: JobProgress(updateHandler: { _, _ in }, logHandler: { _ in })
            )
            XCTFail("Expected outputNotFound")
        } catch let error as DownloadUseCaseError {
            XCTAssertEqual(error, .outputNotFound)
            XCTAssertEqual(error.localizedDescription, "No output files found after download.")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testNonzeroExitWithoutFailureIsFailClosed() async throws {
        let outputURL = URL(fileURLWithPath: "/tmp/out/final-\(UUID().uuidString).mp4")
        let outputs = [VerifiedDownloadOutput(url: outputURL, isAlreadyExisting: false)]
        // Representation is fail-closed: init synthesizes a non-retryable failure.
        let inconsistent = DownloadResult(
            outputs: outputs,
            sourceURL: URL(string: "https://example.com")!,
            exitCode: 1,
            standardError: "boom",
            failure: nil
        )
        XCTAssertNotNil(inconsistent.failure)
        XCTAssertEqual(inconsistent.failure?.isRetryable, false)
        // Direct path through a conformer returning nonzero exit without failure
        // must never be treated as success.
        let conformer = NonzeroNilFailureDownloader(outputs: outputs)
        let failingUseCase = DownloaderUseCase(
            downloader: conformer,
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: SpyJobRunner(),
            settingsStore: downloaderSettingsStore(),
            simulateRunner: FoundationExternalProcessRunner(processGroups: LiveProcessGroupRegistry())
        )
        let sourceURL = URL(string: "https://example.com/watch?v=bad")!
        do {
            _ = try await failingUseCase.download(
                url: sourceURL,
                options: DownloadJobOptions(
                    sourceURL: sourceURL,
                    outputDirectory: URL(fileURLWithPath: "/tmp/out"),
                    retries: 1
                ),
                progress: JobProgress(updateHandler: { _, _ in }, logHandler: { _ in })
            )
            XCTFail("Expected fail-closed failure")
        } catch let error as DownloadUseCaseError {
            guard case let .failed(failure) = error else {
                XCTFail("Expected typed failure, got \(error)")
                return
            }
            XCTAssertFalse(failure.isRetryable)
            XCTAssertEqual(failure.outputs.map(\.url), [outputURL])
        }
    }

    func testSimulateCancellationPropagates() async {
        let useCase = DownloaderUseCase(
            downloader: YtDlpDownloader(runner: NeverCalledDownloadRunner()),
            helperProbe: helperProbe(runner: SimulateTitleRunner()),
            jobRunner: SpyJobRunner(),
            settingsStore: downloaderSettingsStore(),
            simulateRunner: ScriptedProcessRunner(.failure(CancellationError()))
        )
        let url = URL(string: "https://example.com/watch?v=ok")!
        do {
            _ = try await useCase.simulateAndEnqueue(
                url: url,
                options: DownloadJobOptions(sourceURL: url, outputDirectory: URL(fileURLWithPath: "/tmp/out"))
            )
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation preserved through simulation.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    private func waitForJob(_ id: Job.ID, in runner: JobRunner) async throws -> Job {
        try await waitUntil("the download job's end", onEachOf: runner.allUpdates()) {
            runner.job(id: id)?.state.isTerminal == true
        }
        return try XCTUnwrap(runner.job(id: id))
    }
}

/// The retry backoff without the wait, so a retry test runs at once.
private let noBackoff: @Sendable (TimeInterval) async throws -> Void = { _ in }

private final class CapturingSimulateRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var request: ExternalProcessRequest?

    var lastRequest: ExternalProcessRequest? {
        lock.withLock { request }
    }

    func reset() {
        lock.withLock { request = nil }
    }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { self.request = request }
        return ExternalProcessResult(exitCode: 0, standardOutput: "Sample Title", standardError: "")
    }
}

private final class SimulateFailureRunner: ExternalProcessRunning, @unchecked Sendable {
    private(set) var runCount = 0

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        runCount += 1
        XCTAssertTrue(request.arguments.contains("--simulate"))
        return ExternalProcessResult(
            exitCode: 1,
            standardOutput: "",
            standardError: "ERROR: [youtube] abc: Video unavailable"
        )
    }
}

private struct NeverCalledDownloadRunner: ExternalProcessRunning {
    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        XCTFail("Download runner should not run during simulate-only tests: \(request.arguments)")
        return ExternalProcessResult(exitCode: 0, standardOutput: "", standardError: "")
    }
}

private struct SuccessfulDownloader: DownloadRunning {
    let outputs: [VerifiedDownloadOutput]

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        progressHandler("[download] 100.0% of 1.0MiB in 00:01")
        return DownloadResult(
            outputs: outputs,
            sourceURL: request.sourceURL,
            exitCode: 0,
            standardError: ""
        )
    }
}

private final class CapturingDownloader: DownloadRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let outputs: [VerifiedDownloadOutput]
    private var storedRequests: [DownloadRequest] = []

    var requests: [DownloadRequest] {
        lock.withLock { storedRequests }
    }

    init(outputs: [VerifiedDownloadOutput]) {
        self.outputs = outputs
    }

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        lock.withLock {
            storedRequests.append(request)
        }
        progressHandler("[download] 100.0% of 1.0MiB in 00:01")
        return DownloadResult(
            outputs: outputs,
            sourceURL: request.sourceURL,
            exitCode: 0,
            standardError: ""
        )
    }
}

private struct PartialFailureDownloader: DownloadRunning {
    let urls: [VerifiedDownloadOutput]

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        DownloadResult(
            outputs: urls,
            sourceURL: request.sourceURL,
            exitCode: 1,
            standardError: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
            failure: DownloadFailure(
                kind: .processFailed,
                message: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
                isRetryable: false,
                outputs: urls
            )
        )
    }
}

/// Retry 1 fails retryably with a fresh file; retry 2 reports the same file
/// as a skip success. Fresh provenance must win (Downloaded, not all-existing).
private final class FreshFailureThenSkipSuccessDownloader: DownloadRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private var storedAttemptCount = 0

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        let attempt = lock.withLock { () -> Int in
            storedAttemptCount += 1
            return storedAttemptCount
        }
        if attempt == 1 {
            let outputs = [VerifiedDownloadOutput(url: fileURL, isAlreadyExisting: false)]
            return DownloadResult(
                outputs: outputs,
                sourceURL: request.sourceURL,
                exitCode: 1,
                standardError: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
                failure: DownloadFailure(
                    kind: .processFailed,
                    message: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
                    isRetryable: true,
                    outputs: outputs
                )
            )
        }
        return DownloadResult(
            outputs: [VerifiedDownloadOutput(url: fileURL, isAlreadyExisting: true)],
            sourceURL: request.sourceURL,
            exitCode: 0,
            standardError: ""
        )
    }
}

/// Attempt 1: verified fresh output plus retryable failure; attempt 2:
/// exit-0 success with zero outputs. The empty final success must fail
/// while the failed Job keeps the accumulated output.
private final class FreshFailureThenEmptySuccessDownloader: DownloadRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let fileURL: URL
    private var storedAttemptCount = 0

    var attemptCount: Int {
        lock.withLock { storedAttemptCount }
    }

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        let attempt = lock.withLock { () -> Int in
            storedAttemptCount += 1
            return storedAttemptCount
        }
        if attempt == 1 {
            let outputs = [VerifiedDownloadOutput(url: fileURL, isAlreadyExisting: false)]
            return DownloadResult(
                outputs: outputs,
                sourceURL: request.sourceURL,
                exitCode: 1,
                standardError: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
                failure: DownloadFailure(
                    kind: .processFailed,
                    message: "ERROR: unable to download video data: HTTP Error 403: Forbidden",
                    isRetryable: true,
                    outputs: outputs
                )
            )
        }
        return DownloadResult(
            outputs: [],
            sourceURL: request.sourceURL,
            exitCode: 0,
            standardError: ""
        )
    }
}

/// Fail-closed conformer: nonzero exit with nil failure must never succeed.
private struct NonzeroNilFailureDownloader: DownloadRunning {
    let outputs: [VerifiedDownloadOutput]

    func download(
        _ request: DownloadRequest,
        progressHandler: @escaping @Sendable (String) -> Void
    ) async throws -> DownloadResult {
        var result = DownloadResult(
            outputs: outputs,
            sourceURL: request.sourceURL,
            exitCode: 1,
            standardError: "boom",
            failure: nil
        )
        result.failure = nil // Exercise a mutable conformer bypassing initializer normalization.
        return result
    }
}

private final class SpyJobRunner: JobRunning, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var enqueueCount = 0
    private(set) var lastTitle: String?
    private(set) var lastJob: Job?

    func listJobs() -> [Job] { [] }
    func job(id: Job.ID) -> Job? { nil }

    func enqueue(
        title: String,
        sourceToolID: HubTool,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        let job = Job(sourceToolID: sourceToolID, title: title, activityVerb: activityVerb, cancelTarget: cancelTarget)
        lock.withLock {
            enqueueCount += 1
            lastTitle = title
            lastJob = job
        }
        return job
    }

    func cancelJob(id: Job.ID) {}
}

/// Settings with yt-dlp at its Homebrew path and the output folder at `outputRoot`.
private func downloaderSettingsStore(outputRoot: URL = URL(fileURLWithPath: "/tmp/out")) -> FixedSettingsStore {
    FixedSettingsStore(AppSettings(
        outputFolder: StoredFolderLocation(url: outputRoot),
        helperTools: HelperToolSettings(ytDlp: URL(fileURLWithPath: "/opt/homebrew/bin/yt-dlp"))
    ))
}
