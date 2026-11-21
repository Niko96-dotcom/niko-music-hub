import CoreTestSupport
import NikoMusicCore
import XCTest
@testable import FeatureArchiveBrowser

@MainActor
final class ArchiveSongAnalysisCoordinatorTests: XCTestCase {
    func testCancelPropagatesIntoStructuredEstimatorAndPreventsApply() async throws {
        let probe = CancelableEstimatorProbe()
        let coordinator = ArchiveMixdownAnalysisCoordinator(
            bpmEstimator: { _ in await probe.run() },
            keyEstimator: { _ in MixdownKeyEstimate(key: "C major", confidence: "test") }
        )
        let previewURL = URL(fileURLWithPath: "/tmp/cancelable-analysis.wav")
        let preview = PreviewCandidate(
            filePath: previewURL,
            fileName: previewURL.lastPathComponent,
            folderRole: .mixdown,
            modifiedAt: Date(),
            detectedRole: .mainMix
        )
        var song = Song(
            folderPath: URL(fileURLWithPath: "/tmp/cancelable-song"),
            originalFolderName: "Cancelable",
            displayTitle: "Cancelable",
            previewCandidates: [preview]
        )
        song.mainPreviewCandidateID = preview.id
        let cacheKey = try XCTUnwrap(ArchiveMixdownAnalysisCoordinator.cacheKey(for: song))
        let keyCache = [cacheKey: MixdownKeyEstimate(key: "C major", confidence: "cached")]
        var didApply = false

        coordinator.refresh(
            for: song,
            bpmCache: [:],
            keyCache: keyCache,
            isStillSelected: { _, _ in true },
            apply: { _, _, _ in didApply = true }
        )
        let analysis = try XCTUnwrap(coordinator.analysisTask)
        try await probe.started.wait("the estimator to start")
        coordinator.cancel()
        try await probe.canceled.wait("the estimator to see the cancel")
        // The analysis returns from the estimator and ends without applying.
        await analysis.value

        XCTAssertFalse(didApply)
    }
}

/// An estimator that runs until its task is cancelled and signals both ends.
private final class CancelableEstimatorProbe: Sendable {
    let started = TestEvent()
    let canceled = TestEvent()

    func run() async -> MixdownBPMEstimate? {
        started.signal()
        do {
            try await runUntilCancelled()
            return MixdownBPMEstimate(bpm: 120, confidence: "test")
        } catch is CancellationError {
            canceled.signal()
            return nil
        } catch {
            return nil
        }
    }
}
