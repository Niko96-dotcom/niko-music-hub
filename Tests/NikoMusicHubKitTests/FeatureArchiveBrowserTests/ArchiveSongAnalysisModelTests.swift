@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import NikoMusicCore
import XCTest

/// The song analysis owner on its own: results land only for the selected song, and the
/// caches follow a catalog change through the changed and removed songs.
@MainActor
final class ArchiveSongAnalysisModelTests: XCTestCase {
    private nonisolated static let sure = MixdownAnalysis(
        tempo: .init(120, isConfirmedByProject: true), key: .init(MusicalKey(tonic: 0, mode: .major), isConfirmedByProject: false))
    private nonisolated static let unsure = MixdownAnalysis(tempo: nil, key: nil)

    private func makeSong(_ name: String, preview: String = "mix", previewModifiedAt: TimeInterval = 1_000,
                          projectModifiedAt: TimeInterval = 1_000) -> Song {
        let folder = URL(fileURLWithPath: "/tmp/song-analysis/\(name)", isDirectory: true)
        let candidate = PreviewCandidate(
            filePath: folder.appendingPathComponent("Mixdown/\(preview).wav"), fileName: "\(preview).wav",
            folderRole: .mixdown, modifiedAt: Date(timeIntervalSince1970: previewModifiedAt), detectedRole: .mainMix)
        let version = ProjectVersion(
            filePath: folder.appendingPathComponent("\(name).cpr"), fileName: "\(name).cpr",
            modifiedAt: Date(timeIntervalSince1970: projectModifiedAt))
        return Song(folderPath: folder, originalFolderName: name, displayTitle: name,
                    projectVersions: [version], previewCandidates: [candidate],
                    mainPreviewCandidateID: candidate.id, latestCPR: version)
    }

    private func makeModel(
        selected: @escaping @MainActor () -> Song?,
        analyzer: @escaping ArchiveSongAnalysisModel.MixdownAnalyzer = { _, _ in sure }
    ) -> ArchiveSongAnalysisModel {
        ArchiveSongAnalysisModel(
            processRunner: TestToolContext.make().processRunner,
            mixdownAnalyzer: analyzer,
            selectedSong: selected
        )
    }

    func testAResultLandsForTheSelectedSongAndPublishes() async throws {
        let song = makeSong("Selected")
        let model = makeModel(selected: { song }, analyzer: { mixdown, project in
            mixdown.lastPathComponent == "mix.wav" && project?.lastPathComponent == "Selected.cpr" ? Self.sure : nil
        })
        var publishes = 0
        let subscription = model.objectWillChange.sink { publishes += 1 }
        defer { subscription.cancel() }

        model.refreshMixdown(for: song)
        try await waitUntil("the selected song's tempo and key", on: model) { model.mixdownAnalysis(for: song) != nil }

        XCTAssertEqual(model.mixdownAnalysis(for: song), Self.sure)
        XCTAssertGreaterThan(publishes, 0, "the view model forwards these publishes to the views")
    }

    func testACloudOnlyMixdownIsAnalyzedOnlyOnceItIsOnThisMac() async throws {
        let song = makeSong("Cloud")
        let waiting = TestEvent(), arrived = TestEvent(), analyzed = TestEvent()
        let model = ArchiveSongAnalysisModel(
            processRunner: TestToolContext.make().processRunner,
            mixdownAnalyzer: { _, _ in analyzed.signal(); return Self.sure },
            waitUntilLocal: { url in
                XCTAssertEqual(url.lastPathComponent, "mix.wav")
                waiting.signal()
                return (try? await arrived.wait("the download")) != nil
            },
            selectedSong: { song }
        )

        model.refreshMixdown(for: song)
        try await waiting.wait("the wait for the file")
        XCTAssertFalse(analyzed.hasHappened, "nothing reads the file while it is only in the cloud")
        XCTAssertNil(model.mixdownAnalysis(for: song))

        arrived.signal()
        await model.mixdownTask?.value
        XCTAssertEqual(model.mixdownAnalysis(for: song), Self.sure, "the song stayed selected, so nobody has to select it again")
    }

    func testLeavingASongWhoseMixdownIsInTheCloudEndsTheWaitWithoutReadingIt() async throws {
        let song = makeSong("Cloud")
        let waiting = TestEvent(), analyzed = TestEvent()
        let model = ArchiveSongAnalysisModel(
            processRunner: TestToolContext.make().processRunner,
            mixdownAnalyzer: { _, _ in analyzed.signal(); return Self.sure },
            waitUntilLocal: { url in
                await CloudOnlyFile.waitUntilLocal(url, isCloudOnly: { _ in waiting.signal(); return true })
            },
            selectedSong: { song }
        )

        model.refreshMixdown(for: song)
        let load = try XCTUnwrap(model.mixdownTask)
        try await waiting.wait("the wait for the file")
        model.clearForRootChange()
        await load.value

        XCTAssertFalse(analyzed.hasHappened)
        XCTAssertTrue(model.mixdownAnalysisByCacheKey.isEmpty, "the next selection tries again")
    }

    func testAnUnsureResultIsKeptAndShowsNoLine() async throws {
        let song = makeSong("Unsure")
        let runs = TestEvent()
        let model = makeModel(selected: { song }, analyzer: { _, _ in runs.signal(); return Self.unsure })

        model.refreshMixdown(for: song)
        try await waitUntil("the unsure result", on: model) { model.mixdownAnalysis(for: song) != nil }
        model.refreshMixdown(for: song)

        XCTAssertNil(model.mixdownTask, "the same file is not analyzed again")
        XCTAssertNil(model.mixdownAnalysis(for: song)?.tempoLabel)
        XCTAssertNil(model.mixdownAnalysis(for: song)?.keyLabel)
    }

    func testTheLabelsSayWhatIsAnEstimate() {
        XCTAssertEqual(Self.sure.tempoLabel, "120 BPM")
        XCTAssertEqual(Self.sure.keyLabel, "C major (estimated)")
        XCTAssertEqual(MixdownAnalysis(tempo: .init(142.98, isConfirmedByProject: false), key: nil).tempoLabel, "143 BPM (estimated)")
        XCTAssertEqual(MixdownAnalysis(tempo: .init(92.5, isConfirmedByProject: true), key: nil).tempoLabel, "92.5 BPM")
    }

    func testFollowDropsAChangedPreviewOrProjectAndPrunesRemovedSongsOnly() throws {
        let changed = makeSong("Changed")
        let savedAgain = makeSong("Saved Again")
        let kept = makeSong("Kept")
        let removed = makeSong("Removed")
        let model = makeModel(selected: { nil })
        for song in [changed, savedAgain, kept, removed] {
            let key = try XCTUnwrap(ArchiveSongAnalysisModel.mixdownCacheKey(for: song))
            model.storeMixdownAnalysis(Self.sure, cacheKey: key)
            let path = try XCTUnwrap(song.effectiveLatestCPR).filePath.standardizedFileURL.path
            model.storePluginSummary(CPRPluginSummary(pluginNames: ["EQ"], source: "fixture"), forCPRPath: path)
        }
        let after = makeSong("Changed", previewModifiedAt: 2_000)

        model.follow(
            SongCatalogChange(
                scannedChanged: true, visibleChanged: true,
                changed: [.init(before: changed, after: after),
                          .init(before: savedAgain, after: makeSong("Saved Again", projectModifiedAt: 2_000))],
                removed: [removed]
            ),
            remainingSongIDs: { [changed.id, savedAgain.id, kept.id] },
            pluginsSectionExpanded: false
        )

        XCTAssertNil(model.mixdownAnalysis(for: changed), "a changed main preview drops its tempo and key")
        XCTAssertNil(model.mixdownAnalysis(for: savedAgain), "the project is a witness for tempo and key")
        XCTAssertNotNil(model.mixdownAnalysis(for: kept))
        XCTAssertNil(model.mixdownAnalysis(for: removed), "a removed song leaves the cache")
        XCTAssertNotNil(model.pluginSummary(for: changed), "the project did not change")
        XCTAssertNotNil(model.pluginSummary(for: kept))
        XCTAssertNil(model.pluginSummary(for: removed))
    }

    func testCancelPropagatesIntoTheAnalyzerAndPreventsApply() async throws {
        let probe = CancelableAnalyzerProbe()
        let song = makeSong("Cancelable")
        let model = makeModel(selected: { song }, analyzer: { _, _ in await probe.run() })

        model.refreshMixdown(for: song)
        let analysis = try XCTUnwrap(model.mixdownTask)
        try await probe.started.wait("the analyzer to start")
        model.clearForRootChange()
        try await probe.canceled.wait("the analyzer to see the cancel")
        // The analyzer still answers with a valid result after it saw the cancel; the song stays selected, so
        // only the cancellation guard keeps the cancelled load's result out of the cache.
        await analysis.value

        XCTAssertTrue(model.mixdownAnalysisByCacheKey.isEmpty, "a cancelled load's result is never published or cached")
    }
}

/// An analyzer that runs until its task is cancelled, signals both ends, and then still returns a valid
/// result, as one that ignores cancellation would.
private final class CancelableAnalyzerProbe: Sendable {
    let started = TestEvent()
    let canceled = TestEvent()

    func run() async -> MixdownAnalysis? {
        started.signal()
        do {
            try await runUntilCancelled()
        } catch {
            canceled.signal()
        }
        return MixdownAnalysis(tempo: .init(77, isConfirmedByProject: false), key: nil)
    }
}
