import Darwin
import XCTest
@testable import NikoMusicCore

final class NoFollowPathTests: XCTestCase {
    func testOpenForLookupFindsNamesButRefusesLinksAndFiles() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("no-follow-\(UUID().uuidString)", isDirectory: true)
        let mixdown = folder.appendingPathComponent("Mixdown", isDirectory: true)
        try FileManager.default.createDirectory(at: mixdown, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("take".utf8).write(to: mixdown.appendingPathComponent("take.wav"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("Link"), withDestinationURL: mixdown)

        let base = NoFollowPath.openForLookup(folder.path)
        XCTAssertGreaterThanOrEqual(base, 0)
        defer { close(base) }
        let parent = NoFollowPath.openForLookup("Mixdown", in: base)
        XCTAssertGreaterThanOrEqual(parent, 0)
        defer { close(parent) }
        let file = openat(parent, "take.wav", O_RDONLY | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(file, 0, "a lookup folder must still open the files in it")
        close(file)

        XCTAssertEqual(NoFollowPath.openForLookup("Link", in: base), -1)
        XCTAssertTrue(errno == ELOOP || errno == ENOTDIR, "a link must read as leaving the base, got \(errno)")
        XCTAssertEqual(NoFollowPath.openForLookup("take.wav", in: parent), -1)
        XCTAssertEqual(errno, ENOTDIR)
        XCTAssertEqual(NoFollowPath.openForLookup("Gone", in: base), -1)
        XCTAssertEqual(errno, ENOENT)
    }
}
