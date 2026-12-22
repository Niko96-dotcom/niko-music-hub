import NikoMusicCore
@testable import NikoMusicHubKit
import XCTest

final class ArchiveBrowseProjectionTests: XCTestCase {
    func testActiveSearchPreservesRelevanceOrderOverBrowseSort() {
        let older = Song(
            folderPath: URL(fileURLWithPath: "/tmp/older-match"),
            originalFolderName: "Older Match",
            displayTitle: "Older Neon Match"
        )
        let newer = Song(
            folderPath: URL(fileURLWithPath: "/tmp/newer-weak"),
            originalFolderName: "Newer Weak",
            displayTitle: "Zed Track",
            projectVersions: [
                ProjectVersion(
                    filePath: URL(fileURLWithPath: "/tmp/newer-weak/Newer.cpr"),
                    fileName: "Newer.cpr",
                    modifiedAt: Date(timeIntervalSince1970: 9_999_999)
                )
            ]
        )
        // "neon" should keep Older first by relevance even though Newer has a much newer CPR.
        let state = ArchiveBrowseState(
            songs: [newer, older],
            showHiddenSongs: true,
            selectedShelf: .allSongs,
            selectedCollaboratorID: nil,
            searchQuery: "neon",
            browseFilter: [],
            sortMode: .recentCPR,
            skippedScanEntries: []
        )
        let result = ArchiveBrowseProjection.project(state)
        XCTAssertEqual(result.filteredSongs.map(\.id), [older.id])
    }

    func testSkippedSearchCopySeparatesEntriesAndAdvisesOnlyForExclusions() {
        func match(_ kind: SkippedScanEntryKind, _ label: String, _ reason: String) -> SkippedEntrySearchResult {
            SkippedEntrySearchResult(
                entry: SkippedScanEntry(kind: kind, label: label, reason: reason),
                score: 1,
                details: []
            )
        }

        let excluded = ArchiveSkippedSearchCopy.emptyStateBody(matches: [
            match(.unreadableChild, "A", "Excluded by scan settings"),
            match(.unreadableChild, "B", "Excluded by scan settings"),
        ])
        XCTAssertEqual(
            excluded,
            "No songs match. Skipped folders (2): A — Excluded by scan settings; B — Excluded by scan settings."
                + " Change scan exclusions in Settings → Archive to include excluded folders."
        )

        let mixed = ArchiveSkippedSearchCopy.emptyStateBody(matches: [
            match(.nonFolderAtRoot, "LOOSE_FILE.txt", SkippedScanEntry.standardNonFolderAtRootReason),
            match(.unreadableChild, "Locked", "Could not read entry: You don’t have permission to view it."),
        ])
        XCTAssertTrue(mixed.contains("Skipped items (2)"))
        XCTAssertTrue(mixed.contains("view it."))
        XCTAssertFalse(mixed.contains(".."))
        XCTAssertFalse(mixed.contains("Settings → Archive"))
    }


    // MARK: - Fixtures
}
