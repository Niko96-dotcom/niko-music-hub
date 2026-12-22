import NikoMusicHubKit
import Foundation
import HubTestSupport
import XCTest

final class YouTubeStemSeparationWorkflowTests: XCTestCase {

    func testStartJob_rejectsArchiveOutputBeforeCreatingDownloadDirectoryOrLaunchingDownloader() async throws {
        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("youtube-stem-output-guard-\(UUID().uuidString)", isDirectory: true)
        let archive = base.appendingPathComponent("archive", isDirectory: true)
        let configuredArchiveAlias = base.appendingPathComponent("configured-archive", isDirectory: true)
        defer { try? fileManager.removeItem(at: base) }
        try fileManager.createDirectory(at: archive, withIntermediateDirectories: true)
        try fileManager.createSymbolicLink(at: configuredArchiveAlias, withDestinationURL: archive)

        let runner = JobRunner()
        let backend = MockStemSeparationBackend()
        let service = StemSeparationService(
            backend: backend,
            outputInboxStore: RecordingOutputInboxStore(),
            jobRunner: runner
        )
        let downloader = FakeYouTubeAudioDownloader(fileName: "downloaded.wav")
        let workflow = YouTubeStemSeparationWorkflow(
            downloader: downloader,
            stemService: service,
            jobRunner: runner
        )

        let job = workflow.startJob(
            request: YouTubeStemSeparationRequest(
                sourceURL: URL(string: "https://www.youtube.com/watch?v=test")!,
                destination: .protecting([configuredArchiveAlias], output: archive),
                preset: .fast4
            )
        )
        try await waitUntilEnded(job, on: runner)

        XCTAssertEqual(runner.job(id: job.id)?.state, .failed)
        XCTAssertTrue(downloader.requests.isEmpty)
        XCTAssertTrue(backend.requests.isEmpty)
        XCTAssertFalse(fileManager.fileExists(atPath: archive.appendingPathComponent("Downloads", isDirectory: true).path))
    }
}

private final class FakeYouTubeAudioDownloader: YouTubeAudioDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private let fileName: String
    private var recordedRequests: [URL] = []

    var requests: [URL] { lock.withLock { recordedRequests } }

    init(fileName: String) {
        self.fileName = fileName
    }

    func downloadAudio(
        from sourceURL: URL,
        to outputDirectory: URL,
        progress: JobProgress
    ) async throws -> URL {
        lock.withLock { recordedRequests.append(sourceURL) }
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let outputURL = outputDirectory.appendingPathComponent(fileName)
        FileManager.default.createFile(atPath: outputURL.path, contents: Data("audio".utf8))
        progress.update(progress: 1, message: "Downloaded")
        progress.setOutputFileURLs([outputURL])
        return outputURL
    }
}
