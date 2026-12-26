import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class SessionBounceArchiveTests: XCTestCase {
    private let deliveries = [
        (folder: "HENRY DAY 1 ", project: "HENRY DAY 1", file: "sun stays up forever session bounce henry x hailex x niko.wav", title: "Sun Stays Up Forever"),
        (folder: "HENRY DAY 1 IDEA 2", project: "HENRY DAY 2", file: "i said i love you first session bounce henry x hailey x niko.wav", title: "I Said I Love You First"),
    ]

    func testSessionBounceCollaboratorSuffixSuppliesTitleAheadOfAbletonWorkingName() throws {
        let root = try makeArchive()
        let songs = try MusicArchiveScanner().scan(roots: [root]).songs
        for delivery in deliveries {
            let song = try XCTUnwrap(songs.first { $0.originalFolderName == delivery.folder })
            XCTAssertEqual(song.displayTitle, delivery.title)

            var cached = song
            cached.displayTitle = delivery.folder
            let renamed = ArchiveMetadataMerger.merge(
                scanned: cached,
                metadata: SongUserMetadata(songID: song.id, virtualTitle: "My title")
            )
            let refreshed = PreviewAutoSelectionNormalizer.normalizedForLaunch([renamed], snapshotVersion: 1)
            XCTAssertEqual(refreshed.first?.displayTitle, delivery.title)
            XCTAssertEqual(refreshed.first?.effectiveDisplayTitle, "My title")
        }
    }

    private func makeArchive() throws -> URL {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/session-bounce-\(UUID())", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for (index, delivery) in deliveries.enumerated() {
            let folder = root.appendingPathComponent(delivery.folder, isDirectory: true)
            let project = folder.appendingPathComponent(delivery.project + " Project", isDirectory: true)
            for subfolder in ["Backup", "Samples", "Ableton Project Info"] {
                try fm.createDirectory(at: project.appendingPathComponent(subfolder), withIntermediateDirectories: true)
            }
            try Data("<Ableton/>".utf8).write(to: project.appendingPathComponent(delivery.project + ".als"))
            try Data().write(to: project.appendingPathComponent("Icon\r"))
            try TestAudio.silentWAV(sampleRate: 8000, frames: 8000 * 30).write(to: folder.appendingPathComponent(delivery.file))
            let sidecar = index == 0
                ? "sun stays up for ever session bounce henry x hailex x niko.wav.asd"
                : delivery.file + ".asd"
            try Data("Ableton analysis".utf8).write(to: folder.appendingPathComponent(sidecar))
        }
        return root
    }
}
