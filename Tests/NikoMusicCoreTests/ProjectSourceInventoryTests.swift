import NikoMusicCore
import XCTest

final class ProjectSourceInventoryTests: XCTestCase {
    private var root: URL!
    private var folder: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("source-inventory-\(UUID().uuidString)", isDirectory: true)
        folder = root.appendingPathComponent("Mirror", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Restore permissions so the temporary tree can be removed after the unreadable-subfolder case.
        if let enumerator = FileManager.default.enumerator(atPath: root.path) {
            for case let relative as String in enumerator {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent(relative).path)
            }
        }
        try? FileManager.default.removeItem(at: root)
    }

    func testDanglingProjectFileSymlinkIsIncompleteWhileTheScannerStillSkipsIt() throws {
        _ = try writeProjectFile("Mirror.cpr", bytes: 10)
        let dangling = folder.appendingPathComponent("Link.cpr")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: folder.appendingPathComponent("gone.cpr"))
        let cachedListingWithoutTheLink = song(listing: [folder.appendingPathComponent("Mirror.cpr")])

        // Ordinary scanning keeps ignoring it, as before.
        XCTAssertEqual(try ProjectVersionDetector().detectVersions(in: folder).map(\.fileName), ["Mirror.cpr"])
        // Identity must not be derived from a folder whose eligible project file cannot be read.
        XCTAssertEqual(
            try ProjectSourceInventory().collect(in: folder, for: cachedListingWithoutTheLink),
            .incomplete(.unreadableProjectFile(relativePath: "Link.cpr"))
        )
    }

    func testDirectoryNamedLikeAProjectFileStaysIgnoredLikeTheScannerDoes() throws {
        _ = try writeProjectFile("Mirror.cpr", bytes: 10)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Folder.cpr"), withIntermediateDirectories: true)

        XCTAssertEqual(try ProjectVersionDetector().detectVersions(in: folder).map(\.fileName), ["Mirror.cpr"])
        guard case .complete(let evidence, _) = try ProjectSourceInventory().collect(in: folder, for: song()) else {
            return XCTFail("a directory is not a project file and must not block the inventory")
        }
        XCTAssertEqual(evidence.cubaseFiles.map(\.normalizedName), ["mirror.cpr"])
    }

    private func writeProjectFile(_ name: String, bytes: Int) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 0x41, count: bytes).write(to: url)
        return url
    }

    /// A song listing the given files (or everything the scanner would list) as its versions.
    private func song(listing: [URL]? = nil) -> Song {
        let versions: [ProjectVersion]
        if let listing {
            versions = listing.map { ProjectVersion(filePath: $0, fileName: $0.lastPathComponent, modifiedAt: .distantPast) }
        } else {
            versions = (try? ProjectVersionDetector().detectVersions(in: folder)) ?? []
        }
        return Song(
            folderPath: folder,
            originalFolderName: folder.lastPathComponent,
            displayTitle: folder.lastPathComponent,
            projectVersions: versions
        )
    }
}
