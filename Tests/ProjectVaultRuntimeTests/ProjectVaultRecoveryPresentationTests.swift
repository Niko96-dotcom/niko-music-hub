import AppCore
import CoreTestSupport
import Foundation
import NikoMusicCore
import ProjectVaultRuntime
import XCTest

final class ProjectVaultRecoveryPresentationTests: XCTestCase {
    func testAvailabilityIsSeparateFromArchivedState() {
        for (availability, label) in [(Availability.local, "Archived · Local"), (.onlineOnly, "Archived · Online-only"), (.materializing, "Archived · Downloading")] {
            let record = ProjectRecord(canonicalTitle: "Fixture", locations: [
                ProjectLocation(rootID: UUID(), relativePath: "Fixture", kind: .archive, availability: availability)
            ])
            let presentation = ProjectVaultCardPresentation(record: record)
            XCTAssertEqual(presentation.statusLabel, label)
            XCTAssertEqual(presentation.primaryAction, .restoreAndOpen)
            if availability == .local {
                // NMH-091: one name for this action, everywhere: Restore & Open (Get Local & Open until the
                // 2026-09-24 copy pass; the rule is the single name, not the specific words).
                XCTAssertEqual(presentation.primaryAction.label, "Restore & Open")
                XCTAssertEqual(
                    presentation.explanation,
                    "Restore & Open copies this song back to Active Projects, verifies it, and opens the newest version. The Vault copy stays as it is."
                )
            }
        }
        let missing = ProjectRecord(canonicalTitle: "Fixture", locations: [
            ProjectLocation(rootID: UUID(), relativePath: "Fixture", kind: .archive, availability: .missing)
        ])
        let presentation = ProjectVaultCardPresentation(record: missing)
        XCTAssertEqual(presentation.statusLabel, "Needs attention · Unavailable")
        XCTAssertEqual(presentation.primaryAction, .review)
    }

    func testEveryRecoverableRestoreFailureHasAnActionAndStageSpecificExplanation() {
        let record = ProjectRecord(canonicalTitle: "Fixture", locations: [])
        var explanations = Set<String>()
        for phase in VaultRestorePhase.allCases where phase != .superseded {
            var restore = makeRestore(projectID: record.id, phase: phase)
            restore.error = "fixture failure"
            let presentation = ProjectVaultCardPresentation(record: record, restore: restore)
            XCTAssertEqual(presentation.state, .needsAttention)
            XCTAssertEqual(presentation.retryRestoreID, restore.id)
            XCTAssertEqual(presentation.primaryActionLabel, phase == .openingInCubase ? "Retry Open" : "Retry Restore")
            explanations.insert(presentation.explanation)
            restore.failureReason = .activeDestinationIntegrityMismatch
            let unsafe = ProjectVaultCardPresentation(record: record, restore: restore)
            XCTAssertNil(unsafe.retryRestoreID)
            XCTAssertEqual(unsafe.primaryAction, .review)
        }
        XCTAssertEqual(explanations.count, 6)
    }

    func testStoppedRestoreSaysStoppedInsteadOfAStageFailure() {
        let record = ProjectRecord(canonicalTitle: "Fixture", locations: [])
        for phase in VaultRestorePhase.allCases where phase != .superseded {
            var restore = makeRestore(projectID: record.id, phase: phase)
            restore.error = "Restore stopped. The Vault copy is kept. Copied files remain available for retry or review."
            restore.stoppedAt = Date()
            let presentation = ProjectVaultCardPresentation(record: record, restore: restore)
            let retry = phase == .openingInCubase ? "Retry Open" : "Retry Restore"
            XCTAssertEqual(presentation.state, .needsAttention)
            XCTAssertEqual(presentation.retryRestoreID, restore.id)
            XCTAssertEqual(presentation.primaryActionLabel, retry)
            XCTAssertEqual(
                presentation.explanation,
                "The restore was stopped. Every copy was kept. Choose \(retry) to continue."
            )
        }
    }

    /// The archive sidebar line: its own copy for an offline disk, the health summary otherwise, from a
    /// status and from a health value alike.
    func testArchiveSidebarLineNamesAnOfflineDiskAndOtherwiseReusesTheHealthSummary() {
        let offlineLine = "The Project Vault disk is offline. Songs in Active stay on this Mac."
        XCTAssertEqual(ProjectVaultHealthCopy.archiveSidebarLine(.offline), offlineLine)
        XCTAssertEqual(
            ProjectVaultHealthCopy.archiveSidebarLine(ProjectVaultHealth(
                providerStatus: .offline, lastSuccessfulVerificationAt: nil, hasIndependentBackup: false
            )),
            offlineLine
        )
        for status: ProjectVaultProviderStatus in [.notConfigured, .availableLocal, .availableProvider] {
            let expected = ProjectVaultHealth(
                providerStatus: status,
                lastSuccessfulVerificationAt: nil,
                hasIndependentBackup: false
            ).summary
            XCTAssertEqual(ProjectVaultHealthCopy.archiveSidebarLine(status), expected, "\(status)")
        }
        let local = ProjectVaultHealth(
            providerStatus: .availableLocal,
            lastSuccessfulVerificationAt: nil,
            hasIndependentBackup: true
        )
        XCTAssertEqual(ProjectVaultHealthCopy.archiveSidebarLine(local), local.summary)
    }

    private func makeRestore(projectID: ProjectID, phase: VaultRestorePhase) -> VaultRestoreRecord {
        let root = URL(fileURLWithPath: "/tmp/disposable-recovery-presentation")
        return VaultRestoreRecord(projectID: projectID, archiveGenerationURL: root.appendingPathComponent("archive"),
            stagingURL: root.appendingPathComponent("staging"), destinationURL: root.appendingPathComponent("active"),
            manifest: VaultManifest(entries: []), phase: phase)
    }
}
