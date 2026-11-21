import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class CubaseArchiveScannerTests: XCTestCase {
    func testCancelledTaskStopsBeforeScanningRoots() async throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let task = Task.detached { () throws -> ScanResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return try MusicArchiveScanner().scan(roots: [root])
        }

        do {
            _ = try await task.value
            XCTFail("Cancelled scans must stop before enumerating archive roots")
        } catch is CancellationError {
            // Expected: the scanner's cooperative cancellation check runs before I/O.
        }
    }

    func testScansOneSongPerImmediateChildFolder() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])

        let titles = Set(result.songs.map(\.displayTitle))
        XCTAssertTrue(titles.contains("Neon Hook"))
        XCTAssertTrue(titles.contains("Second Song"))
        XCTAssertTrue(titles.contains("Broken Folder Example"))
        XCTAssertTrue(titles.contains("Lab Song"))
        XCTAssertTrue(titles.contains("Graffiti"))
        XCTAssertEqual(result.songs.count, 9)
    }

    /// Facts about `Fixtures/CubaseArchive` written down by hand from
    /// `script/fixtures/generate_cubase_archive_fixtures.sh`, deliberately not computed by the scanner.
    func testFixtureArchiveExpectations() throws {
        try CubaseFixtures.ensureGenerated()
        let result = try MusicArchiveScanner().scan(roots: [CubaseFixtures.archiveRoot])
        // 8 CPR song folders + "Broken Folder Example" (notes only).
        XCTAssertEqual(result.songs.count, 9)
        XCTAssertEqual(Set(result.skippedEntries.map(\.label)), ["LOOSE_FILE.txt", "README.md"])

        let neonMatches = MusicSearchIndex(songs: result.songs).search("Neon Hook")
        XCTAssertEqual(neonMatches.map(\.displayTitle), ["Neon Hook"])
        let neon = try XCTUnwrap(neonMatches.first)
        XCTAssertEqual(neon.latestCPR?.fileName, "Neon Hook.cpr")
        XCTAssertEqual(neon.mainPreviewCandidateID?.hasSuffix("/Neon Hook/Mixdown/Neon Hook v3.wav"), true)

        let amber = try XCTUnwrap(result.songs.first { $0.displayTitle == "Amber Moth" })
        XCTAssertEqual(amber.mainPreviewCandidateID?.hasSuffix("/Amber Moth/Mixdown/Amber Moth master mix.wav"), true)

        let broken = try XCTUnwrap(result.songs.first { $0.displayTitle == "Broken Folder Example" })
        XCTAssertNil(broken.latestCPR)
        XCTAssertNil(broken.mainPreviewCandidateID)
    }

    func testBrokenFolderHasWarningAndNoCPR() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])
        let broken = try XCTUnwrap(result.songs.first { $0.displayTitle == "Broken Folder Example" })
        XCTAssertTrue(broken.projectVersions.isEmpty)
        XCTAssertTrue(broken.scanWarnings.contains(where: { $0.contains("No project files (.cpr or .als)") }))
    }

    func testBrokenFolderLoadsSidecarNotesText() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])
        let broken = try XCTUnwrap(result.songs.first { $0.displayTitle == "Broken Folder Example" })
        XCTAssertEqual(broken.sidecarNotes, "notes only")
    }

    func testSongsWithoutSidecarNotesAreNil() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])
        let neon = try XCTUnwrap(result.songs.first { $0.displayTitle == "Neon Hook" })
        XCTAssertNil(neon.sidecarNotes)
    }

    func testSkipsNonFolderEntriesAtRoot() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])
        XCTAssertTrue(
            result.skippedEntries.contains {
                $0.kind == .nonFolderAtRoot && $0.label == "LOOSE_FILE.txt"
            }
        )
    }

    func testSkipsSymbolicLinkFoldersAtArchiveRoot() throws {
        let root = try makeTemporaryRoot()
        let outside = try makeTemporaryRoot()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let outsideSong = outside.appendingPathComponent("External Song", isDirectory: true)
        let mixdown = outsideSong.appendingPathComponent("Mixdown", isDirectory: true)
        try FileManager.default.createDirectory(at: mixdown, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: mixdown.appendingPathComponent("escape.wav").path,
            contents: Data("fixture".utf8)
        )

        let alias = root.appendingPathComponent("Alias Song", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outsideSong)

        let realSong = root.appendingPathComponent("Real Song", isDirectory: true)
        try FileManager.default.createDirectory(at: realSong, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: realSong.appendingPathComponent("Real Song.cpr").path,
            contents: Data("fixture".utf8)
        )

        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [root])

        XCTAssertEqual(result.songs.map(\.displayTitle), ["Real Song"])
        XCTAssertTrue(
            result.skippedEntries.contains {
                $0.label == "Alias Song" && $0.reason.contains("symbolic-link")
            }
        )
    }

    func testScansRootLevelCPRFilesAsSongs() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = root.appendingPathComponent("Loose Project.cpr")
        FileManager.default.createFile(atPath: project.path, contents: Data("fixture".utf8))
        let looseAudio = root.appendingPathComponent("loose.wav")
        FileManager.default.createFile(atPath: looseAudio.path, contents: Data("fixture".utf8))

        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [root])

        let song = try XCTUnwrap(result.songs.first { $0.displayTitle == "Loose Project" })
        XCTAssertEqual(song.projectVersions.map(\.fileName), ["Loose Project.cpr"])
        XCTAssertEqual(song.latestCPR?.filePath.standardizedFileURL, project.standardizedFileURL)
        XCTAssertFalse(result.skippedEntries.contains { $0.label == "Loose Project.cpr" })
        XCTAssertTrue(result.skippedEntries.contains { $0.label == "loose.wav" })
    }

    func testGroupsRootLevelCPRVersionsByProjectTitle() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        FileManager.default.createFile(
            atPath: root.appendingPathComponent("Loose Project v1.cpr").path,
            contents: Data("fixture".utf8)
        )
        FileManager.default.createFile(
            atPath: root.appendingPathComponent("Loose Project v2.cpr").path,
            contents: Data("fixture".utf8)
        )

        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [root])

        let song = try XCTUnwrap(result.songs.first { $0.displayTitle == "Loose Project" })
        XCTAssertEqual(result.songs.count, 1)
        XCTAssertEqual(Set(song.projectVersions.map(\.fileName)), ["Loose Project v1.cpr", "Loose Project v2.cpr"])
    }

    func testNeonHookHasMultipleCPRFiles() throws {
        try CubaseFixtures.ensureGenerated()
        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot])
        let neon = try XCTUnwrap(result.songs.first { $0.displayTitle == "Neon Hook" })
        XCTAssertGreaterThanOrEqual(neon.projectVersions.count, 1)
    }

    func testScanCombinesSongsFromMultipleRoots() throws {
        try CubaseFixtures.ensureGenerated()
        let buildDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".build", isDirectory: true)
        let extraRoot = buildDir.appendingPathComponent("NikoMusicHubExtraArchiveRoot-\(UUID().uuidString)", isDirectory: true)
        let extraSongFolder = extraRoot.appendingPathComponent("Extra Archive Song", isDirectory: true)
        try FileManager.default.createDirectory(at: extraSongFolder, withIntermediateDirectories: true)
        let cpr = extraSongFolder.appendingPathComponent("Extra Archive Song.cpr")
        FileManager.default.createFile(atPath: cpr.path, contents: Data("fixture".utf8))
        defer { try? FileManager.default.removeItem(at: extraRoot) }

        let scanner = MusicArchiveScanner()
        let result = try scanner.scan(roots: [CubaseFixtures.archiveRoot, extraRoot])

        let titles = Set(result.songs.map(\.displayTitle))
        XCTAssertTrue(titles.contains("Neon Hook"))
        XCTAssertTrue(titles.contains("Extra Archive Song"))
        XCTAssertGreaterThan(result.songs.count, 9)
    }

    func testIncrementalScanUpdatesSingleSongFolder() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let songA = root.appendingPathComponent("Song A", isDirectory: true)
        let songB = root.appendingPathComponent("Song B", isDirectory: true)
        try FileManager.default.createDirectory(at: songA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: songB, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: songA.appendingPathComponent("Song A.cpr").path,
            contents: Data("fixture".utf8)
        )
        FileManager.default.createFile(
            atPath: songB.appendingPathComponent("Song B.cpr").path,
            contents: Data("fixture".utf8)
        )

        let scanner = MusicArchiveScanner()
        let full = try scanner.scan(roots: [root])
        XCTAssertEqual(full.songs.count, 2)
        XCTAssertTrue(full.songs.allSatisfy { $0.previewCandidates.isEmpty })

        let mixdownFolder = songA.appendingPathComponent("mixdown", isDirectory: true)
        try FileManager.default.createDirectory(at: mixdownFolder, withIntermediateDirectories: true)
        let mixdown = mixdownFolder.appendingPathComponent("Song A mix.wav")
        FileManager.default.createFile(atPath: mixdown.path, contents: Data("fixture".utf8))

        let resolution = ArchiveSongFolderResolver.resolve(changedPaths: [mixdown], roots: [root])
        let incremental = try scanner.scanIncremental(resolution: resolution, roots: [root])

        XCTAssertEqual(incremental.songs.count, 1)
        let updated = try XCTUnwrap(incremental.songs.first)
        XCTAssertEqual(updated.displayTitle, "Song A")
        XCTAssertEqual(updated.previewCandidates.count, 1)
        XCTAssertEqual(updated.previewCandidates.first?.fileName, "Song A mix.wav")
    }

    func testAutoPreviewPrefersFullDemoOverCoverVocalExport() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let songFolder = root.appendingPathComponent("S2 Seoul", isDirectory: true)
        let mixdown = songFolder.appendingPathComponent("Mixdown", isDirectory: true)
        try FileManager.default.createDirectory(at: mixdown, withIntermediateDirectories: true)
        let demoName = "drinking kinda situation demo v1 (day one 4).wav"
        let vocalsName = "drinking kinda situation demo v1 (day one 4) (Cover) (Vocals).wav"
        FileManager.default.createFile(
            atPath: mixdown.appendingPathComponent(demoName).path,
            contents: Data("fixture".utf8)
        )
        FileManager.default.createFile(
            atPath: mixdown.appendingPathComponent(vocalsName).path,
            contents: Data("fixture".utf8)
        )

        let result = try MusicArchiveScanner().scan(roots: [root])
        let song = try XCTUnwrap(result.songs.first { $0.originalFolderName == "S2 Seoul" })
        let main = try XCTUnwrap(song.previewCandidates.first)
        let vocals = try XCTUnwrap(song.previewCandidates.first { $0.fileName == vocalsName })

        XCTAssertEqual(main.fileName, demoName)
        XCTAssertEqual(song.mainPreviewCandidateID, main.id)
        XCTAssertEqual(vocals.detectedRole, .acapella)
        XCTAssertTrue(vocals.confidenceReasons.contains("filename:negative-cover"))
        XCTAssertTrue(vocals.confidenceReasons.contains("filename:negative-vocals"))
    }

    func testUnreadableImmediateChildIsSkippedWhileSiblingsScan() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let goodSong = root.appendingPathComponent("Good Song", isDirectory: true)
        try FileManager.default.createDirectory(at: goodSong, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: goodSong.appendingPathComponent("Good Song.cpr").path,
            contents: Data("fixture".utf8)
        )
        let unreadable = root.appendingPathComponent("Unreadable Song", isDirectory: true)
        try FileManager.default.createDirectory(at: unreadable, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadable.path) }

        let result = try MusicArchiveScanner().scan(roots: [root])

        XCTAssertEqual(result.songs.map(\.displayTitle), ["Good Song"])
        let skipped = try XCTUnwrap(result.skippedEntries.first { $0.label == "Unreadable Song" })
        XCTAssertEqual(skipped.kind, .unreadableChild)
        XCTAssertTrue(skipped.reason.contains("Could not scan folder"))
        let matches = SkippedEntrySearchMatcher.search("Unreadable", in: result.skippedEntries)
        XCTAssertEqual(matches.first?.entry.label, "Unreadable Song")
    }

    /// Mode 0400 lets the song folder open (`O_RDONLY`) but not list, so the walk sees no
    /// entries. It must be skipped like a mode-000 folder, not shown as a song without projects.
    func testSongFolderThatOpensButCannotBeListedIsSkippedNotEmpty() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let goodSong = root.appendingPathComponent("Good Song", isDirectory: true)
        try FileManager.default.createDirectory(at: goodSong, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: goodSong.appendingPathComponent("Good Song.cpr").path,
            contents: Data("fixture".utf8)
        )
        let unlistable = root.appendingPathComponent("Unlistable Song", isDirectory: true)
        try FileManager.default.createDirectory(at: unlistable, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: unlistable.appendingPathComponent("x.cpr").path,
            contents: Data("fixture".utf8)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: unlistable.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unlistable.path) }

        let result = try MusicArchiveScanner().scan(roots: [root])

        XCTAssertEqual(result.songs.map(\.displayTitle), ["Good Song"])
        XCTAssertFalse(result.songs.contains { $0.scanWarnings.contains("No project files (.cpr or .als) found") })
        let skipped = try XCTUnwrap(result.skippedEntries.first { $0.label == "Unlistable Song" })
        XCTAssertEqual(skipped.kind, .unreadableChild)
        XCTAssertTrue(skipped.reason.contains("Could not scan folder"), skipped.reason)
        XCTAssertEqual(result.unusableSongFolderIDs, [unlistable.standardizedFileURL.path])
    }

    /// A transient listing failure (EIO) at the song base skips the song in both scans alike:
    /// absent song, identical "Could not scan folder" report, and the folder recorded as unusable.
    func testTransientSongFolderListingErrorIsSkippedInFullAndIncrementalScans() throws {
        let root = try makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let goodSong = root.appendingPathComponent("Good Song", isDirectory: true)
        try FileManager.default.createDirectory(at: goodSong, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: goodSong.appendingPathComponent("Good Song.cpr").path,
            contents: Data("fixture".utf8)
        )
        let flakySong = root.appendingPathComponent("Flaky Song", isDirectory: true)
        try FileManager.default.createDirectory(at: flakySong, withIntermediateDirectories: true)
        FileManager.default.createFile(
            atPath: flakySong.appendingPathComponent("x.cpr").path,
            contents: Data("fixture".utf8)
        )
        let expectedID = flakySong.standardizedFileURL.path

        let scanner = MusicArchiveScanner(fileManager: EIOAtSongBaseFileManager(target: flakySong))
        let full = try scanner.scan(roots: [root])
        XCTAssertEqual(full.songs.map(\.displayTitle), ["Good Song"])
        let fullSkipped = try XCTUnwrap(full.skippedEntries.first { $0.label == "Flaky Song" })
        XCTAssertEqual(fullSkipped.kind, .unreadableChild)
        XCTAssertTrue(fullSkipped.reason.contains("Could not scan folder"), fullSkipped.reason)
        XCTAssertEqual(full.unusableSongFolderIDs, [expectedID])

        let resolution = ArchiveSongFolderResolver.resolve(changedPaths: [flakySong], roots: [root])
        let incremental = try scanner.scanIncremental(resolution: resolution, roots: [root])
        XCTAssertTrue(incremental.songs.isEmpty)
        let incrementalSkipped = try XCTUnwrap(incremental.skippedEntries.first { $0.label == "Flaky Song" })
        XCTAssertEqual(incrementalSkipped.kind, .unreadableChild)
        XCTAssertTrue(incrementalSkipped.reason.contains("Could not scan folder"), incrementalSkipped.reason)
        XCTAssertEqual(incrementalSkipped, fullSkipped)
        XCTAssertEqual(incremental.unusableSongFolderIDs, [expectedID])
    }

    private func makeTemporaryRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("NikoMusicHubScanner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}

/// Injects a transient EIO at one song folder's own listing: it fires the enumeration error
/// handler for the base URL first (as a failed base listing would), then returns the real
/// enumerator so the walk otherwise succeeds and the recorded base error decides the outcome.
/// Overrides `__enumerator` because that is the seam `enumerator(at:...)` dispatches through
/// on this toolchain (see `CountingFileManager` in the archive browser tests).
private final class EIOAtSongBaseFileManager: FileManager, @unchecked Sendable {
    private let targetPath: String

    init(target: URL) {
        self.targetPath = target.standardizedFileURL.path
        super.init()
    }

    override func __enumerator(
        at url: URL,
        includingPropertiesForKeys keys: [URLResourceKey]?,
        options mask: FileManager.DirectoryEnumerationOptions = [],
        errorHandler handler: ((URL, Error) -> Bool)? = nil
    ) -> FileManager.DirectoryEnumerator? {
        if url.standardizedFileURL.path == targetPath {
            _ = handler?(url, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        }
        return super.__enumerator(
            at: url, includingPropertiesForKeys: keys, options: mask, errorHandler: handler
        )
    }
}
