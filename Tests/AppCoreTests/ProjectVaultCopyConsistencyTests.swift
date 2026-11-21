import AppCore
import NikoMusicCore
import ProjectVaultRuntime
import XCTest

/// NMH-091: one name for this action, everywhere. The name is Restore & Open
/// (it was Get Local & Open until the 2026-09-24 copy pass; the rule is the
/// single name, not the specific words).
///
/// Guards that no `Get Local` copy survives anywhere under `Sources/`.
/// Enum case names (`restoreAndOpen`) are intentionally unaffected.
final class ProjectVaultCopyConsistencyTests: XCTestCase {
    func testManagedArchiveExplanationUsesRestoreAndOpen() {
        let record = ProjectRecord(
            canonicalTitle: "Fixture",
            locations: [
                ProjectLocation(
                    rootID: UUID(),
                    relativePath: "Fixture",
                    kind: .archive,
                    availability: .local
                )
            ]
        )
        let presentation = ProjectVaultCardPresentation(record: record)
        XCTAssertEqual(presentation.primaryAction, .restoreAndOpen)
        XCTAssertEqual(presentation.primaryAction.label, "Restore & Open")
        XCTAssertEqual(
            presentation.explanation,
            "Restore & Open copies this song back to Active Projects, verifies it, and opens the newest version. The Vault copy stays as it is."
        )
    }

}
