import CoreTestSupport
import Darwin
import XCTest
@testable import NikoMusicCore

/// A rescan with a `RescanBaseline` must give exactly what a full scan gives, whatever happened to the archive.
final class RescanBaselineTests: XCTestCase {
    private let fm = FileManager.default

    // MARK: - Random edits

    /// The archive changes at random between scans, and so do the user's choices. After every step the result must
    /// equal a full scan, and only a folder that changed, or that cannot be proven unchanged, may be read again.
    func testARandomSeriesOfEditsAlwaysGivesTheResultOfAFullScan() throws {
        var kinds: [String: Int] = [:]
        var reused = 0
        for seed in [7, 21, 1_984] as [UInt64] {
            var archive = try RandomArchive(seed: seed, songCount: 18)
            defer { archive.remove() }
            var metadata: [String: SongUserMetadata] = [:]
            var songs: [Song] = []
            var fingerprints: [String: Data] = [:]
            for step in 0..<36 {
                let edits = step == 0 ? 0 : [0, 1, 1, 2, 5].randomElement(using: &archive.random)!
                for _ in 0..<edits { kinds[try archive.edit(), default: 0] += 1 }
                let choicesAtSave = metadata
                if step > 0, Bool.random(using: &archive.random) { chooseAtRandom(&metadata, songs, &archive.random) }
                let terms = Int.random(in: 0..<8, using: &archive.random) == 0 ? ["velvet"] : []

                // As after a launch: the cached songs come from a file, with the choices of the last save already in
                // them (a preview hidden then is gone, also when it is shown again now), and get the current ones.
                let saved = ArchiveMetadataMerger.merge(scanned: songs, metadataByID: choicesAtSave)
                let cached = ArchiveMetadataMerger.merge(
                    scanned: try JSONDecoder().decode([Song].self, from: JSONEncoder().encode(saved)), metadataByID: metadata
                )
                let baseline = RescanBaseline(songs: cached, fingerprints: fingerprints, appBuild: "1", startedAt: .now + 60)
                let rescan = try MusicArchiveScanner(exclusionTerms: terms).scan(roots: [archive.root], reusing: baseline)
                let full = try MusicArchiveScanner(exclusionTerms: terms).scan(roots: [archive.root])
                XCTAssertTrue(rescan.result == full, "seed \(seed), step \(step), \(archive.log.suffix(edits))")
                guard rescan.result == full else { return }
                reused += rescan.reusedSongCount
                songs = full.songs
                fingerprints = rescan.fingerprints

                // Nothing changed since: only folders without a fingerprint are read, one at a time.
                if step % 6 == 0 {
                    let read = Recorder()
                    var scanner = MusicArchiveScanner(exclusionTerms: terms)
                    scanner.raceHooks.songWalked = { read.folders.insert($0.standardizedFileURL.path) }
                    let again = try scanner.scan(
                        roots: [archive.root], reusing: RescanBaseline(songs: songs, fingerprints: fingerprints, appBuild: "1", startedAt: .now + 60)
                    )
                    XCTAssertEqual(again.result, full)
                    XCTAssertEqual(again.fingerprints, fingerprints)
                    XCTAssertEqual(again.reusedSongCount, fingerprints.count)
                    XCTAssertTrue(read.folders.isDisjoint(with: fingerprints.keys))
                }
            }
        }
        XCTAssertEqual(Set(kinds.keys), Set(RandomArchive.Edit.allCases.map(\.rawValue)), "every kind of edit ran")
        XCTAssertGreaterThan(reused, 400, "the test must exercise reuse")
    }

    /// User choices on some songs. The next cached songs carry them, the scan result never does.
    private func chooseAtRandom(_ metadata: inout [String: SongUserMetadata], _ songs: [Song], _ random: inout SeededGenerator) {
        guard let song = songs.randomElement(using: &random) else { return }
        var choice = SongUserMetadata(songID: song.id)
        switch Int.random(in: 0..<6, using: &random) {
        case 0: choice.ignoredPreviewCandidateIDs = song.previewCandidates.randomElement(using: &random).map { [$0.id] } ?? []
        case 1:
            choice.previewSelectionMode = .manual
            choice.manualMainPreviewID = song.previewCandidates.randomElement(using: &random)?.id
        case 2:
            choice.cprSelectionMode = .manual
            choice.manualMainCPRID = song.projectVersions.randomElement(using: &random)?.id
        case 3: choice.ignoredCPRVersionIDs = song.projectVersions.randomElement(using: &random).map { [$0.id] } ?? []
        case 4:
            choice.virtualTitle = "Own Title"
            choice.appNote = "note"
            choice.boardPosition = 3
        default: break
        }
        metadata[song.id] = choice
    }

    private final class Recorder { var folders: Set<String> = [] }

    /// Holds workers until `needs` of them are here at once; gives up after ten seconds.
    private final class WorkerMeeting: @unchecked Sendable {
        private let condition = NSCondition()
        private var ignored: Int
        private var present = 0
        private let needs: Int
        private var gaveUp = false

        init(ignoring: Int, needs: Int) { (ignored, self.needs) = (ignoring, needs) }

        var isComplete: Bool { condition.withLock { present >= needs && !gaveUp } }

        func arrive() {
            condition.withLock {
                if ignored > 0 { ignored -= 1; return }
                present += 1
                condition.broadcast()
                let deadline = Date(timeIntervalSinceNow: 10)
                while present < needs, !gaveUp { if !condition.wait(until: deadline) { gaveUp = true } }
            }
        }
    }

    // MARK: - What is never reused

    func testAFolderInDoubtGetsNoFingerprint() throws {
        try XCTSkipIf(getuid() == 0, "root can open everything")
        let root = try makeRoot()
        let song = { (name: String) in try self.makeSong(name, in: root) }
        _ = try song("Clean")
        let link = try song("With Link")
        try fm.createSymbolicLink(at: link.appendingPathComponent("Mixdown/.hidden link"), withDestinationURL: root.appendingPathComponent("Clean"))
        XCTAssertEqual(mkfifo(try song("With Pipe").appendingPathComponent("pipe").path, 0o600), 0)
        try Data("no audio".utf8).write(to: try song("No Duration").appendingPathComponent("Mixdown/broken mix.wav"))
        let locked = try song("Locked Preview").appendingPathComponent("Mixdown/mix.wav")
        let notes = try song("Locked Notes").appendingPathComponent("Notes.txt")
        try Data("secret".utf8).write(to: notes)
        let folder = try song("Locked Folder").appendingPathComponent("Mixdown")
        for url in [locked, notes, folder] { XCTAssertEqual(chmod(url.path, 0), 0) }
        defer { chmod(folder.path, 0o755) }
        let deep = try song("Deep").appendingPathComponent(Array(repeating: "d", count: 40).joined(separator: "/"))
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)

        let rescan = try scan(root, [], [:])
        XCTAssertEqual(rescan.result.songs.count, 8)
        XCTAssertEqual(rescan.fingerprints.keys.map { ($0 as NSString).lastPathComponent }, ["Clean"])
    }

    func testAFolderThatChangedJustNowOrDuringTheScanGetsNoFingerprint() throws {
        let root = try makeRoot()
        let first = try makeSong("First", in: root)
        _ = try makeSong("Second", in: root)
        let recent = try MusicArchiveScanner().scan(
            roots: [root], reusing: RescanBaseline(songs: [], fingerprints: [:], appBuild: "1")
        )
        XCTAssertEqual(recent.fingerprints, [:], "the files are younger than the settling time")

        var scanner = MusicArchiveScanner()
        scanner.raceHooks.songWalked = { folder in
            guard folder.lastPathComponent == "First" else { return }
            try? Data("new".utf8).write(to: first.appendingPathComponent("late.txt"))
        }
        let rescan = try scanner.scan(
            roots: [root], reusing: RescanBaseline(songs: [], fingerprints: [:], appBuild: "1", startedAt: .now + 60)
        )
        XCTAssertEqual(rescan.fingerprints.keys.map { ($0 as NSString).lastPathComponent }, ["Second"])
    }

    func testAnotherBuildADifferentCachedSongAndAUserChoiceAreNotReused() throws {
        let root = try makeRoot()
        _ = try makeSong("Song", in: root)
        let first = try scan(root, [], [:])
        let song = try XCTUnwrap(first.result.songs.first)
        XCTAssertEqual(try scan(root, [song], first.fingerprints).reusedSongCount, 1)
        XCTAssertEqual(try scan(root, [song], first.fingerprints, appBuild: "2").reusedSongCount, 0)
        XCTAssertEqual(try scan(root, [], first.fingerprints).reusedSongCount, 0)

        var changes: [Song] = Array(repeating: song, count: 7)
        // Whole seconds, as an index snapshot without exact file times has them.
        let version = song.projectVersions[0]
        changes[0].projectVersions[0] = ProjectVersion(
            filePath: version.filePath, fileName: version.fileName,
            modifiedAt: Date(timeIntervalSinceReferenceDate: version.modifiedAt.timeIntervalSinceReferenceDate.rounded(.down)),
            detectedVersionNumber: version.detectedVersionNumber
        )
        changes[1].previewCandidates.removeLast()
        changes[2].ignoredPreviewCandidateIDs = ["x"]
        changes[3].previewSelectionMode = .manual
        changes[4].cprSelectionMode = .manual
        changes[5].ignoredCPRVersionIDs = ["x"]
        changes[6].previewCandidates[0].confidenceScore += 1
        for (index, change) in changes.enumerated() {
            let rescan = try scan(root, [change], first.fingerprints)
            XCTAssertEqual(rescan.reusedSongCount, 0, "change \(index)")
            XCTAssertEqual(rescan.result, first.result)
        }

        var titled = song
        titled.virtualTitle = "Own Title"
        titled.workflowStatus = .done
        let rescan = try scan(root, [titled], first.fingerprints)
        XCTAssertEqual(rescan.reusedSongCount, 1)
        XCTAssertEqual(rescan.result, first.result, "the user's own values are left to the metadata merge")
    }

    /// The order of names picks the main preview among equal ones, so another order is another rule.
    func testAnotherLanguageOrListSortOrderIsNotReused() throws {
        let root = try makeRoot()
        _ = try makeSong("Song", in: root)
        func scan(_ nameOrder: [String], _ earlier: (songs: [Song], fingerprints: [String: Data])) throws -> ([Song], [String: Data], Int) {
            let rescan = try MusicArchiveScanner().scan(roots: [root], reusing: RescanBaseline(
                songs: earlier.songs, fingerprints: earlier.fingerprints, appBuild: "1", startedAt: .now + 60, nameOrder: nameOrder
            ))
            return (rescan.result.songs, rescan.fingerprints, rescan.reusedSongCount)
        }
        let (songs, fingerprints, _) = try scan(["de_DE", "de-DE"], ([], [:]))
        XCTAssertEqual(try scan(["de_DE", "de-DE"], (songs, fingerprints)).2, 1)
        XCTAssertEqual(try scan(["de_DE", "de@collation=phonebook"], (songs, fingerprints)).2, 0)
        XCTAssertEqual(try scan(["sv_SE", "de-DE"], (songs, fingerprints)).2, 0)
        XCTAssertEqual(RescanBaseline.nameOrder, [Locale.current.identifier, Locale.current.collatorIdentifier ?? ""])
    }

    /// The rescan after launch leaves the board some room, but not when it has to scan every folder.
    func testARescanThatReusesNothingGetsEveryWorker() throws {
        let background = ScanWorkerBudget.background.maximumWorkers
        try XCTSkipIf(ProcessInfo.processInfo.activeProcessorCount <= background, "needs more cores")
        let root = try makeRoot()
        for index in 0..<100 { _ = try makeSong("Song \(index)", in: root) }
        let first = try scan(root, [], [:])
        for reuses in [false, true] {
            // From the second batch on, a folder waits until more than the small budget are in flight.
            let meeting = WorkerMeeting(ignoring: 32, needs: reuses ? 0 : background + 1)
            var scanner = MusicArchiveScanner(workerBudget: .background)
            scanner.raceHooks.folderWillScan = { _ in meeting.arrive() }
            let rescan = try scanner.scan(roots: [root], reusing: RescanBaseline(
                songs: first.result.songs, fingerprints: reuses ? first.fingerprints : [:], appBuild: "1", startedAt: .now + 60
            ))
            XCTAssertEqual(rescan.result, first.result)
            XCTAssertEqual(rescan.reusedSongCount, reuses ? 100 : 0)
            XCTAssertEqual(meeting.isComplete, true, "reuses: \(reuses)")
        }
    }

    func testCancellationStopsARescanThatReusesEverySong() async throws {
        let root = try makeRoot()
        for index in 0..<40 { _ = try makeSong("Song \(index)", in: root) }
        let first = try scan(root, [], [:])
        XCTAssertEqual(first.fingerprints.count, 40)
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try MusicArchiveScanner().scan(
                roots: [root], reusing: RescanBaseline(songs: first.result.songs, fingerprints: first.fingerprints, appBuild: "1", startedAt: .now + 60)
            ).result
        }
        do {
            _ = try await task.value
            XCTFail("a cancelled rescan must not return")
        } catch is CancellationError {}
    }

    // MARK: - What the fingerprint covers

    /// A new stored property has to be put in one of these lists, and a scanned one into `FingerprintBytes.add(scanned:)`.
    func testEveryScannedValueIsPartOfTheFingerprint() throws {
        let labels = { (value: Any) in Set(Mirror(reflecting: value).children.compactMap { $0.label?.trimmingCharacters(in: ["_"]) }) }
        let date = Date(timeIntervalSinceReferenceDate: 100.5)
        let folder = URL(fileURLWithPath: "/archive/Song", isDirectory: true)
        func version(_ name: String = "a.cpr", _ date: Date = date, _ number: Int? = 1) -> ProjectVersion {
            ProjectVersion(filePath: folder.appendingPathComponent(name), fileName: name, modifiedAt: date, detectedVersionNumber: number)
        }
        func preview(
            _ name: String = "a.wav", path: String? = nil, folderRole: PreviewFolderRole = .root, date: Date = date, role: PreviewDetectedRole = .mainMix,
            ext: String = "wav", number: Int? = 1, duration: Double? = 2, delivery: Date? = nil, score: Double = 1, reasons: [String] = ["r"]
        ) -> PreviewCandidate {
            var preview = PreviewCandidate(
                filePath: folder.appendingPathComponent(path ?? name), fileName: name, folderRole: folderRole, modifiedAt: date, detectedRole: role,
                fileExtension: ext, detectedVersionNumber: number, durationSeconds: duration, confidenceScore: score, confidenceReasons: reasons
            )
            preview.namedDeliveryModifiedAt = delivery
            return preview
        }
        func song(
            _ folder: URL = folder, name: String = "Song", title: String = "Song", versions: [ProjectVersion] = [version()],
            previews: [PreviewCandidate] = [preview()], warnings: [String] = [], notes: String? = nil, main: String? = nil, latest: ProjectVersion? = nil
        ) -> Song {
            Song(folderPath: folder, originalFolderName: name, displayTitle: title, projectVersions: versions, previewCandidates: previews,
                 scanWarnings: warnings, sidecarNotes: notes, mainPreviewCandidateID: main, latestCPR: latest)
        }

        XCTAssertEqual(labels(version()), ["id", "filePath", "fileName", "modifiedAt", "detectedVersionNumber"])
        XCTAssertEqual(labels(preview()), [
            "id", "filePath", "fileName", "folderRole", "modifiedAt", "detectedRole", "fileExtension", "detectedVersionNumber",
            "durationSeconds", "namedDeliveryModifiedAt", "confidenceScore", "confidenceReasons",
        ])
        let userValues: Set = [
            "virtualTitle", "aliases", "appNote", "previewSelectionMode", "ignoredPreviewCandidateIDs", "collaboratorIDs", "collaboratorNames",
            "workflowStatus", "boardPosition", "isIgnored", "cprSelectionMode", "manualMainCPRID", "ignoredCPRVersionIDs",
        ]
        XCTAssertEqual(labels(song()).subtracting(userValues), [
            "id", "folderPath", "originalFolderName", "displayTitle", "projectVersions", "previewCandidates", "scanWarnings", "sidecarNotes",
            "mainPreviewCandidateID", "latestCPR",
        ])

        let later = date + 0.000_001
        let songs = [
            song(), song(URL(fileURLWithPath: "/archive/Other", isDirectory: true)), song(name: "Other"), song(title: "Other"), song(warnings: ["w"]),
            song(warnings: ["w", ""]), song(notes: "n"), song(notes: ""), song(main: "n"), song(latest: version()), song(versions: []),
            song(versions: [version(), version()]), song(versions: [version("b.cpr")]), song(versions: [version("a.cpr", later)]),
            song(versions: [version("a.cpr", date, nil)]), song(versions: [version("a.cpr", date, 2)]), song(previews: []),
        ] + [
            preview("b.wav"), preview(path: "b.wav"), preview(folderRole: .stems), preview(date: later), preview(role: .master), preview(ext: "mp3"),
            preview(number: 2), preview(number: nil), preview(duration: 2.000_001), preview(duration: nil), preview(delivery: date), preview(delivery: later),
            preview(score: 1.000_001), preview(reasons: []), preview(reasons: ["r", "s"]), preview(reasons: ["rs"]),
        ].map { song(previews: [$0]) }
        let digests = songs.map { song in
            var bytes = FingerprintBytes()
            bytes.add(scanned: song)
            return bytes.digest
        }
        XCTAssertEqual(Set(digests).count, songs.count, "two different songs share a fingerprint")
    }

    // MARK: - Helpers

    private func scan(
        _ root: URL, _ songs: [Song], _ fingerprints: [String: Data], appBuild: String = "1"
    ) throws -> (result: ScanResult, fingerprints: [String: Data], reusedSongCount: Int) {
        try MusicArchiveScanner().scan(
            roots: [root], reusing: RescanBaseline(songs: songs, fingerprints: fingerprints, appBuild: appBuild, startedAt: .now + 60)
        )
    }

    private func makeRoot() throws -> URL {
        let root = fm.temporaryDirectory.appendingPathComponent("NMH-Rescan-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeSong(_ name: String, in root: URL) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Mixdown"), withIntermediateDirectories: true)
        try Data("project".utf8).write(to: folder.appendingPathComponent("\(name).cpr"))
        try TestAudio.silentWAV(sampleRate: 1_000, frames: 40_000).write(to: folder.appendingPathComponent("Mixdown/mix.wav"))
        return folder
    }
}

/// A small archive that is changed at random, one edit at a time.
private struct RandomArchive {
    enum Edit: String, CaseIterable {
        case touch, writeKeepingTime, replaceKeepingSizeAndTime, rename, renameSong, add, remove, addSong, removeSong
        case linkFile, linkFolder, lock, unlock, hide, nestedFolder, moveFolder, notes, junk, rootFile
    }

    let root: URL
    var random: SeededGenerator
    var log: [String] = []
    private var made = 0
    private let fm = FileManager.default

    init(seed: UInt64, songCount: Int) throws {
        root = fm.temporaryDirectory.appendingPathComponent("NMH-RandomRescan-\(UUID().uuidString)", isDirectory: true)
        random = SeededGenerator(seed: seed)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        for _ in 0..<songCount { try addSong() }
    }

    func remove() {
        for path in fm.subpaths(atPath: root.path) ?? [] { chmod(root.appendingPathComponent(path).path, 0o755) }
        try? fm.removeItem(at: root)
    }

    /// Runs one random edit that finds something to change, and names it.
    mutating func edit() throws -> String {
        while true {
            let edit = Edit.allCases.randomElement(using: &random)!
            if let target = try run(edit) {
                log.append("\(edit) \(target)")
                return edit.rawValue
            }
        }
    }

    private mutating func run(_ edit: Edit) throws -> String? {
        switch edit {
        case .addSong:
            try addSong()
            return "new song"
        case .rootFile:
            let file = root.appendingPathComponent(["Loose Idea.cpr", "readme.txt"].randomElement(using: &random)!)
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) } else { try Data("x".utf8).write(to: file) }
            return file.lastPathComponent
        case .touch, .writeKeepingTime, .replaceKeepingSizeAndTime, .rename, .remove, .hide:
            guard let file = entries(folders: false).randomElement(using: &random) else { return nil }
            return try change(file, edit) ? file.path : nil
        case .lock:
            guard let entry = entries(folders: nil).randomElement(using: &random) else { return nil }
            return chmod(entry.path, 0) == 0 ? entry.path : nil
        case .unlock:
            let locked = entries(folders: nil).filter { mode($0) == 0 }
            guard let entry = locked.randomElement(using: &random) else { return nil }
            return chmod(entry.path, 0o755) == 0 ? entry.path : nil
        case .renameSong, .removeSong, .add, .linkFile, .linkFolder, .nestedFolder, .notes, .junk:
            guard let song = songs.randomElement(using: &random) else { return nil }
            return try changeSong(song, edit)
        case .moveFolder:
            guard let folder = entries(folders: true).randomElement(using: &random), let song = songs.randomElement(using: &random) else { return nil }
            let target = song.appendingPathComponent(nextName("moved"))
            return rename(folder.path, target.path) == 0 ? target.path : nil
        }
    }

    private mutating func change(_ file: URL, _ edit: Edit) throws -> Bool {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o200 != 0 else { return false }
        let times = [info.st_atimespec, info.st_mtimespec]
        // The same size with another duration: the header claims a different number of frames.
        var content = try Data(contentsOf: file)
        if file.pathExtension == "wav", content.count > 44 {
            content.replaceSubrange(0..<44, with: TestAudio.wavHeader(sampleRate: 1_000, frames: Int.random(in: 1_000..<90_000, using: &random)))
        } else if !content.isEmpty {
            content[content.startIndex] = UInt8.random(in: 65...90, using: &random)
        }
        switch edit {
        case .touch:
            let seconds = Int.random(in: 1_600_000_000..<1_700_000_000, using: &random)
            let time = timespec(tv_sec: seconds, tv_nsec: Int.random(in: 0..<1_000_000_000, using: &random))
            return utimensat(AT_FDCWD, file.path, [time, time], 0) == 0
        case .writeKeepingTime:
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: content)
            try handle.close()
            return utimensat(AT_FDCWD, file.path, times, 0) == 0
        case .replaceKeepingSizeAndTime:
            let copy = file.deletingLastPathComponent().appendingPathComponent(".copy")
            try content.write(to: copy)
            guard utimensat(AT_FDCWD, copy.path, times, 0) == 0 else { return false }
            return Darwin.rename(copy.path, file.path) == 0
        case .rename:
            return Darwin.rename(file.path, file.deletingLastPathComponent().appendingPathComponent(nextName("Renamed") + "." + file.pathExtension).path) == 0
        case .hide:
            return chflags(file.path, info.st_flags ^ UInt32(UF_HIDDEN)) == 0
        default:
            return unlink(file.path) == 0
        }
    }

    private mutating func changeSong(_ song: URL, _ edit: Edit) throws -> String? {
        let parent = (entries(folders: true, in: song) + [song]).filter { mode($0) != 0 }.randomElement(using: &random) ?? song
        switch edit {
        case .renameSong:
            guard Darwin.rename(song.path, root.appendingPathComponent(nextName("Hollow")).path) == 0 else { return nil }
        case .removeSong:
            guard songs.count > 12, entries(folders: nil, in: song).allSatisfy({ mode($0) != 0 }) else { return nil }
            try fm.removeItem(at: song)
        case .linkFile:
            guard let target = entries(folders: false).randomElement(using: &random) else { return nil }
            try fm.createSymbolicLink(at: parent.appendingPathComponent(nextName("Link") + ".wav"), withDestinationURL: target)
        case .linkFolder:
            guard let target = songs.randomElement(using: &random) else { return nil }
            try fm.createSymbolicLink(at: parent.appendingPathComponent(nextName("Link")), withDestinationURL: target)
        case .nestedFolder:
            let folder = parent.appendingPathComponent([nextName("Exports"), nextName("Stems"), ".hidden"].randomElement(using: &random)!)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try addPreview(in: folder)
        case .notes:
            let notes = song.appendingPathComponent("notes.txt")
            guard mode(notes) != 0 else { return nil }
            try Data(["", "  ", "Take \(made)", "Other"].randomElement(using: &random)!.utf8).write(to: notes)
        case .junk:
            try Data("junk \(nextName(""))".utf8).write(to: parent.appendingPathComponent([".DS_Store", "session.bak", "broken.wav"].randomElement(using: &random)!))
        default:
            if Bool.random(using: &random) {
                try addPreview(in: parent)
            } else {
                try Data("project".utf8).write(to: parent.appendingPathComponent(nextName("Song v") + ".cpr"))
            }
        }
        return parent.path
    }

    private mutating func addSong() throws {
        let folder = root.appendingPathComponent(nextName(["Amber", "Neon", "Velvet"].randomElement(using: &random)!), isDirectory: true)
        try fm.createDirectory(at: folder.appendingPathComponent("Mixdown"), withIntermediateDirectories: true)
        try Data("project".utf8).write(to: folder.appendingPathComponent("\(folder.lastPathComponent).cpr"))
        for _ in 0..<Int.random(in: 0...3, using: &random) { try addPreview(in: folder.appendingPathComponent("Mixdown")) }
    }

    private mutating func addPreview(in folder: URL) throws {
        let name = nextName(["Amber mix v", "master ", "Neon bounce ", "idea "].randomElement(using: &random)!)
        try (TestAudio.wavHeader(sampleRate: 1_000, frames: Int.random(in: 1_000..<90_000, using: &random)) + Data(count: 64))
            .write(to: folder.appendingPathComponent(name + ".wav"))
    }

    private mutating func nextName(_ prefix: String) -> String {
        made += 1
        return "\(prefix) \(made)"
    }

    private var songs: [URL] {
        ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []).filter(\.hasDirectoryPath).sorted { $0.path < $1.path }
    }

    /// Everything below the song folders (or below `song`), in a fixed order. `folders` nil: files and folders.
    private func entries(folders: Bool?, in song: URL? = nil) -> [URL] {
        (song.map { [$0] } ?? songs).flatMap { song in
            (fm.subpaths(atPath: song.path) ?? []).sorted().map { song.appendingPathComponent($0) }
        }.filter { url in
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { return false }
            return folders == nil || folders == (info.st_mode & S_IFMT == S_IFDIR)
        }
    }

    private func mode(_ url: URL) -> mode_t? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? info.st_mode & 0o777 : nil
    }
}
