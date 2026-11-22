@testable import NikoMusicHubKit
import CoreTestSupport
import XCTest

/// Esc / ⌘. routing (NMH-009) over the shell job list. The jobs are built as their
/// tools build them, and the panes are the tools' metadata, so these cases pin the
/// same results as the ID-based routing they replaced.
@MainActor
final class InAppJobCancelRoutingTests: XCTestCase {
    /// Esc cancels the selected pane's own job; a pane that keeps Esc leaves shell work alone; any other pane
    /// (or none) cancels the Vault transfer before the scan; a job without a cancel target is never cancelled.
    func testEscapeCancelsWhatTheSelectedPaneOwns() {
        let sample = ShellJobStatus(id: "sample", title: "Sample Job", activityVerb: "Running", sourceToolID: .bpmTapper)
        let untargeted = ShellJobStatus(id: "untargeted", title: "Track", sourceToolID: .downloader)
        var cases: [(name: String, pane: HubTool?, jobs: [ShellJobStatus], cancelled: [String])] = [
            ("stem pane, stem job", Panes.stems, [stemJob()], [stemJob().id]),
            ("stem pane, no stem job", Panes.stems, [downloadJob(), vaultJob()], []),
            ("stem pane, stem among others", Panes.stems, [downloadJob(), vaultJob(), stemJob()], [stemJob().id]),
            ("no pane, stem job", nil, [stemJob()], []),
            ("converter pane, conversion", Panes.converter, [converterJob()], [converterJob().id]),
            ("converter pane, Vault transfer", Panes.converter, [vaultJob()], []),
            ("converter pane, stem job", Panes.converter, [stemJob()], []),
            ("archive pane keeps Esc while shell work runs", Panes.archive, [vaultJob(), scanJob()], []),
            ("idle downloader pane keeps Esc while shell work runs", Panes.downloader, [vaultJob(), scanJob()], []),
            ("job without a target, BPM pane", .bpmTapper, [sample], []),
            ("job without a target, downloader pane", .downloader, [untargeted], []),
        ]
        for pane in [Panes.downloader, Panes.archive, Panes.bpm, Panes.converter] {
            cases.append(("Esc on \(pane.id) must not cancel a stem separation", pane, [stemJob()], []))
        }
        for pane in [Panes.bpm, Panes.recorder, nil] {
            let name = pane?.id ?? "no pane"
            cases.append(("\(name): the Vault transfer before the scan", pane, [scanJob(), vaultJob(), downloadJob()], [vaultJob().id]))
            cases.append(("\(name): the scan, not a conversion", pane, [scanJob(), converterJob()], [scanJob().id]))
        }
        for testCase in cases {
            XCTAssertEqual(
                InAppJobCancelRouting.escapeJobs(selectedTool: testCase.pane, in: testCase.jobs).map(\.id),
                testCase.cancelled,
                testCase.name
            )
        }
    }

    /// ⌘. cancels the first kind of targeted job in its order, never a job without a target.
    func testCommandPeriodCancelsTheFirstTargetedKind() {
        let sample = ShellJobStatus(id: "sample", title: "Sample Job", activityVerb: "Running", sourceToolID: .bpmTapper)
        let untargeted = ShellJobStatus(id: "untargeted", title: "Track", sourceToolID: .downloader)
        let cases: [(name: String, jobs: [ShellJobStatus], cancelled: [String])] = [
            ("stem job", [stemJob()], [stemJob().id]),
            ("stem before Vault", [vaultJob(), stemJob()], [stemJob().id]),
            ("download before stem", [stemJob(), downloadJob()], [downloadJob().id]),
            ("conversion", [converterJob()], [converterJob().id]),
            ("conversion before Vault", [converterJob(), vaultJob()], [converterJob().id]),
            ("download before conversion", [downloadJob(), converterJob()], [downloadJob().id]),
            ("jobs without a target", [sample, untargeted], []),
        ]
        for testCase in cases {
            XCTAssertEqual(InAppJobCancelRouting.commandPeriodJobs(in: testCase.jobs).map(\.id), testCase.cancelled, testCase.name)
        }
    }

    /// The ⌘. order: downloads, stem separations, the conversion, the Vault transfer, the scan.
    func testCommandPeriodOrderAcrossEveryTarget() {
        var jobs = [scanJob(), vaultJob(), converterJob(), stemJob(), downloadJob(), downloadJob(id: "download-2")]
        for expected in [["download", "download-2"], [stemJob().id], [converterJob().id], [vaultJob().id], [scanJob().id]] {
            let cancelled = InAppJobCancelRouting.commandPeriodJobs(in: jobs).map(\.id)
            XCTAssertEqual(Set(cancelled), Set(expected))
            jobs.removeAll { cancelled.contains($0.id) }
        }
        XCTAssertEqual(InAppJobCancelRouting.commandPeriodJobs(in: jobs), [])
    }

    func testEscapeRoutesCancelThroughShellJobCenterToJobRunner() async throws {
        let runner = JobRunner()
        let center = ShellJobStatusCenter(jobRunner: runner)
        let job = runner.enqueue(
            title: "YouTube to Stems: youtu.be",
            sourceToolID: .stemSeparation,
            activityVerb: "Separating",
            cancelTarget: .stemSeparation
        ) { _ in
            try await runUntilCancelled()
        }
        try await waitUntil("the stem job's row", on: center) { center.jobs.contains { $0.id == job.id.uuidString } }

        let routed = InAppJobCancelRouting.escapeJobs(selectedTool: Panes.stems, in: center.jobs)
        XCTAssertEqual(routed.map(\.id), [job.id.uuidString])
        for status in routed {
            center.cancel(id: status.cancelActionID ?? status.id)
        }

        XCTAssertEqual(runner.job(id: job.id)?.state, .canceled)
        try await waitUntil("the cancelled job's row to leave", on: center) { center.jobs.isEmpty }
    }

    /// The panes below are the real tools (`HubTool.handlesEscape`).
    private enum Panes {
        static let archive = HubTool.archiveBrowser
        static let downloader = HubTool.downloader
        static let stems = HubTool.stemSeparation
        static let converter = HubTool.wavConverter
        static let bpm = HubTool.bpmTapper
        static let recorder = HubTool.audioRecorder
    }

    private func stemJob() -> ShellJobStatus {
        ShellJobStatus(
            id: "8D8E4C0C-5A55-4E36-9A1B-000000000001",
            title: "Song",
            percent: 0.3,
            cancelActionID: "8D8E4C0C-5A55-4E36-9A1B-000000000001",
            activityVerb: "Separating",
            sourceToolID: .stemSeparation,
            cancelTarget: .stemSeparation
        )
    }

    private func downloadJob(id: String = "download") -> ShellJobStatus {
        ShellJobStatus(id: id, title: "Track", sourceToolID: .downloader, cancelTarget: .download)
    }

    private func converterJob() -> ShellJobStatus {
        ShellJobStatus(
            id: ShellJobExtraSourceID.converter.rawValue,
            title: "a.mp3",
            percent: 0.4,
            cancelActionID: ShellJobExtraSourceID.converter.rawValue,
            activityVerb: "Converting",
            sourceToolID: .wavConverter,
            cancelTarget: .conversion
        )
    }

    private func vaultJob() -> ShellJobStatus {
        ShellJobStatusCopy.vaultTransferStatus(songName: "Song", progress: nil)
    }

    private func scanJob() -> ShellJobStatus {
        ShellJobStatusCopy.archiveScanStatus
    }
}
