import FeatureStemSeparation
import Foundation
import XCTest

final class StemOutputScannerTests: XCTestCase {

    private let scanner = StemOutputScanner()

    func testScan_normalizesFourStemOutputs() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav", "drums.wav", "bass.wav", "other.wav"])
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .success(let stems) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        XCTAssertEqual(stems.map(\.role), [.bass, .drums, .other, .vocals])
    }

    func testScan_reportsMissingStems() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav", "drums.wav", "bass.wav"])
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("Missing stems"))
        XCTAssertTrue(message.contains("Other"))
    }

    func testScan_reportsDuplicateRole() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav", "vocals_2.wav"])
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("Duplicate output"))
    }

    func testScan_rejectsFilesEscapingFolder() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav"])
        let symlinkURL = folder.appendingPathComponent("escape.wav")
        try? FileManager.default.removeItem(at: symlinkURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: URL(fileURLWithPath: NSHomeDirectory()))

        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("escapes"))
    }

    func testScan_rejectsSymlinkIntoSiblingFolderSharingThePrefix() throws {
        // "/x/job-other/vocals.wav" starts with "/x/job" but is outside "/x/job".
        let folder = try createTempFolder(withFiles: ["drums.wav", "bass.wav", "other.wav"])
        let sibling = URL(fileURLWithPath: folder.path + "-other", isDirectory: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sibling) }
        let outsideVocals = sibling.appendingPathComponent("vocals.wav")
        FileManager.default.createFile(atPath: outsideVocals.path, contents: Data("stem".utf8))
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("vocals.wav"),
            withDestinationURL: outsideVocals
        )

        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("escapes"))
    }

    func testScan_ignoresSubdirectoriesAndUnrelatedFiles() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav", "drums.wav", "bass.wav", "other.wav", "readme.txt"])
        let subFolder = folder.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .success(let stems) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        XCTAssertEqual(stems.count, 4)
    }

    func testScan_rejectsRoleFilesThatAreNotReadableAudio() throws {
        for contents in [Data(), Data("not audio".utf8), Data("RIFF".utf8)] {
            let folder = try createTempFolder(withFiles: ["drums.wav", "bass.wav", "other.wav"])
            FileManager.default.createFile(atPath: folder.appendingPathComponent("vocals.wav").path, contents: contents)
            let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
            guard case .failed(let message) = result else {
                XCTFail("Expected failure for \(contents), got \(result)")
                continue
            }
            XCTAssertTrue(message.contains("not readable audio"), "\(contents)")
            XCTAssertTrue(message.contains("vocals.wav"), "\(contents)")
        }
    }

    func testScan_doesNotCountRoleNamedNonAudioFilesAsStems() throws {
        let folder = try createTempFolder(withFiles: ["vocals.txt", "drums.txt", "bass.txt", "other.txt"])
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("Missing stems"))
    }

    func testScan_rejectsSpecialFilesNamedLikeStems() throws {
        let folder = try createTempFolder(withFiles: ["drums.wav", "bass.wav", "other.wav"])
        let fifo = folder.appendingPathComponent("vocals.wav")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.fast4.expectedStemRoles)
        guard case .failed(let message) = result else {
            XCTFail("Expected failure, got \(result)")
            return
        }
        XCTAssertTrue(message.contains("not readable audio"))
    }

    func testScan_supportsExperimentalSixStemRoles() throws {
        let folder = try createTempFolder(withFiles: ["vocals.wav", "drums.wav", "bass.wav", "other.wav", "guitar.wav", "piano.wav"])
        let result = scanner.scan(outputFolderURL: folder, expectedRoles: StemSeparationPreset.experimental6.expectedStemRoles)
        guard case .success(let stems) = result else {
            XCTFail("Expected success, got \(result)")
            return
        }
        let roles = Set(stems.map(\.role))
        XCTAssertEqual(roles, [.vocals, .drums, .bass, .other, .guitar, .piano])
    }
}

private func createTempFolder(withFiles filenames: [String]) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in filenames {
        let contents = name.hasSuffix(".wav") ? StemAudioFixture.wavData : Data("stem".utf8)
        FileManager.default.createFile(atPath: folder.appendingPathComponent(name).path, contents: contents)
    }
    return folder
}
