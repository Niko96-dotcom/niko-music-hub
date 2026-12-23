@testable import NikoMusicHubKit
import CoreTestSupport
import XCTest

/// Esc / ⌘. routing (NMH-009) over the shell job list. The jobs are built as their
/// tools build them, and the panes are the tools' metadata, so these cases pin the
/// same results as the ID-based routing they replaced.
@MainActor
final class InAppJobCancelRoutingTests: XCTestCase {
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
