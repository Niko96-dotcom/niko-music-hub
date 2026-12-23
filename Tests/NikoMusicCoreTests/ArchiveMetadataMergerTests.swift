import NikoMusicCore
import XCTest

final class ArchiveMetadataMergerTests: XCTestCase {
    func testIgnoredPreviewRemovedFromCandidates() {
        let folder = URL(fileURLWithPath: "/tmp/song-c", isDirectory: true)
        let keep = PreviewCandidate(
            filePath: folder.appendingPathComponent("keep.wav"),
            fileName: "keep.wav",
            folderRole: .mixdown,
            modifiedAt: Date(),
            detectedRole: .mainMix
        )
        let drop = PreviewCandidate(
            filePath: folder.appendingPathComponent("drop.wav"),
            fileName: "drop.wav",
            folderRole: .mixdown,
            modifiedAt: Date(),
            detectedRole: .mainMix
        )
        let scanned = Song(
            folderPath: folder,
            originalFolderName: "Song",
            displayTitle: "Song",
            previewCandidates: [keep, drop],
            mainPreviewCandidateID: "keep"
        )
        let metadata = SongUserMetadata(
            songID: scanned.id,
            ignoredPreviewCandidateIDs: [drop.id]
        )
        let merged = ArchiveMetadataMerger.merge(scanned: scanned, metadata: metadata)
        XCTAssertEqual(merged.previewCandidates.map(\.id), [keep.id])
    }
}
