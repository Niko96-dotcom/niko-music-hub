import CoreTestSupport
import CryptoKit
import Foundation
import NikoMusicHubKit
import XCTest

/// yt-dlp's folder build: `Tools/yt-dlp/<attempt>/` holds it and `bin/yt-dlp` is a link to it. Only the downloads
/// are stand-ins here; the archives, ditto, the links and the started programs are real.
final class YtDlpFolderInstallTests: XCTestCase {
    func testTheFolderBuildInstallsBehindALinkThatEveryLaterStepCanUse() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.folder(version: "2026.10.26"))

        XCTAssertEqual(tools.server.requests, ["SHA2-256SUMS", "SHA2-256SUMS.sig", "yt-dlp_macos.zip", "ffmpeg.zip", "ffprobe.zip"])
        let folder = try XCTUnwrap(tools.onlyFolder())
        XCTAssertEqual(
            try tools.linkTarget(), "../yt-dlp/\(folder.lastPathComponent)/yt-dlp_macos",
            "relative, so it survives a renamed home folder"
        )
        XCTAssertEqual(tools.locator.resolve(.ytDlp, settings: HelperToolSettings()), tools.ytDlp)
        XCTAssertTrue(tools.installer.isInstalled(.downloadAndConvert))
        let status = await tools.probe().status(of: .ytDlp, settings: HelperToolSettings())
        XCTAssertEqual(status, .ready(version: "2026.10.26"))

        // The downloaded archive carries the quarantine flag; nothing unpacked from it may.
        let paths = try FileManager.default.subpathsOfDirectory(atPath: folder.path)
        XCTAssertEqual(paths.sorted(), ["_internal", "_internal/lib", "_internal/lib/part.so", "_internal/version", "yt-dlp_macos"])
        for path in paths {
            XCTAssertEqual(getxattr(folder.appendingPathComponent(path).path, "com.apple.quarantine", nil, 0, 0, 0), -1, path)
        }
        XCTAssertEqual(try tools.permissions(folder.appendingPathComponent("yt-dlp_macos")), 0o755)
        XCTAssertEqual(try tools.permissions(folder.appendingPathComponent("_internal/lib/part.so")), 0o755)
        XCTAssertEqual(try tools.permissions(folder.appendingPathComponent("_internal/version")), 0o644)
        XCTAssertEqual(tools.stagingLeftovers(), [])
    }

    /// The archive another program made (compressed, with nested folders) gives the same files `ditto` unpacks.
    func testACompressedArchiveUnpacksToTheSameFilesAsDitto() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        let source = tools.root.appendingPathComponent("source", isDirectory: true)
        let parts = source.appendingPathComponent("_internal/deep/er", isDirectory: true)
        try FileManager.default.createDirectory(at: parts, withIntermediateDirectories: true)
        try Data(Self.ytDlpScript.utf8).write(to: source.appendingPathComponent("yt-dlp_macos"))
        try Data("2026.10.26\n".utf8).write(to: source.appendingPathComponent("_internal/version"))
        try Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 7 ^ $0) }).write(to: parts.appendingPathComponent("Größe.bin"))
        try Data().write(to: parts.appendingPathComponent("empty"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.appendingPathComponent("yt-dlp_macos").path)
        let archive = tools.root.appendingPathComponent("made.zip")
        try await tools.run("/usr/bin/ditto", ["-c", "-k", "--norsrc", source.path, archive.path])
        let reference = tools.root.appendingPathComponent("reference", isDirectory: true)
        try await tools.run("/usr/bin/ditto", ["-x", "-k", archive.path, reference.path])

        try await tools.install(.archive(try Data(contentsOf: archive)))

        let folder = try XCTUnwrap(tools.onlyFolder())
        let expected = try FileManager.default.subpathsOfDirectory(atPath: reference.path).sorted()
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted(), expected)
        XCTAssertTrue(expected.contains { $0.hasSuffix(".bin") })
        for path in expected {
            let (ours, theirs) = (folder.appendingPathComponent(path), reference.appendingPathComponent(path))
            XCTAssertEqual(try tools.permissions(ours), try tools.permissions(theirs), path)
            XCTAssertEqual(try? Data(contentsOf: ours), try? Data(contentsOf: theirs), path)
        }
    }

    func testAReleaseThatDoesNotListTheFolderBuildInstallsTheOneFileBuild() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.folder(version: "2026.10.26"))
        try await tools.install(.oneFile(version: "2026.11.02"))

        XCTAssertNil(try? tools.linkTarget(), "bin/yt-dlp must be the file itself")
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.11.02")
        XCTAssertEqual(tools.folders(), [], "the folder build no longer has a link")
    }

    /// The zip must match its own entry: the hash of the one-file build, also in the signed list, does not vouch for it.
    func testTheFolderBuildMustMatchItsOwnEntryInTheSignedList() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.oneFile(version: "2026.10.26"))
        let served = Self.folderArchive(version: "2026.11.02")
        let otherFiles = ["yt-dlp_macos": served, "yt-dlp_macos.zip": Data("another archive".utf8)]
        try await tools.assertRefused(.checksumMismatch(file: "yt-dlp"), served: served, listed: otherFiles)
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.10.26")
    }

    func testAnArchiveWithAnEntryThatIsALinkOrLeavesTheFolderIsRefused() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.oneFile(version: "2026.10.26"))
        let outside = HelperInstallError.untrustedRelease("yt-dlp: the archive holds a file outside its folder")
        let special = HelperInstallError.untrustedRelease("yt-dlp: the archive holds a link or a special file")
        let cases: [(entry: TestZip.Entry, error: HelperInstallError)] = [
            (TestZip.Entry("/tmp/nmh-escaped", "x"), outside),
            (TestZip.Entry("../escaped", "x"), outside),
            (TestZip.Entry("_internal/../../escaped", "x"), outside),
            (TestZip.Entry("_internal/../../escaped/", mode: S_IFDIR | 0o755), outside),
            (TestZip.Entry("_internal/..", "x"), outside),
            (TestZip.Entry("..", "x"), outside),
            (TestZip.Entry("./escaped", "x"), outside),
            (TestZip.Entry("_internal//escaped", "x"), outside),
            (TestZip.Entry("", "x"), outside),
            (TestZip.Entry("/", mode: S_IFDIR | 0o755), outside),
            (TestZip.Entry("escaped\0", "x"), outside),
            (TestZip.Entry("_internal/link", "/etc", mode: S_IFLNK | 0o755), special),
            (TestZip.Entry("_internal/link", "part", mode: S_IFLNK | 0o755), special),
            (TestZip.Entry("_internal/link/", "/etc", mode: S_IFLNK | 0o755), special),
            (TestZip.Entry("_internal/pipe", mode: S_IFIFO | 0o644), special),
            (TestZip.Entry("_internal/device", mode: S_IFCHR | 0o644), special),
            (TestZip.Entry("_internal/folder-without-slash", mode: S_IFDIR | 0o755), special),
        ]
        for (entry, error) in cases {
            let archive = TestZip.data(Self.folderEntries(version: "2026.11.02") + [entry])
            try await tools.assertRefused(error, served: archive, "\(entry)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/tmp/nmh-escaped"))
        let paths = try FileManager.default.subpathsOfDirectory(atPath: tools.root.path)
        XCTAssertEqual(paths.filter { $0.contains("escaped") }, [])
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.10.26")
    }

    func testAnArchiveThatCannotBeReadIsRefused() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.folder(version: "2026.10.26"))
        let installed = try XCTUnwrap(tools.onlyFolder())
        let good = Self.folderArchive(version: "2026.11.02")
        let part = TestZip.Entry("_internal/part", "content")
        var archives: [String: Data] = [
            "no archive": Data("not a zip".utf8),
            "empty": Data(),
            "cut at the end": good.dropLast(30),
            "cut at the start": good.dropFirst(30),
            "no entries": TestZip.data([]),
            "without yt-dlp_macos": TestZip.data([part]),
            "yt-dlp_macos is a folder": TestZip.data([TestZip.Entry("yt-dlp_macos/", mode: S_IFDIR | 0o755)]),
        ]
        for (name, change) in [
            ("encrypted", { $0.flags = 1 }),
            ("unknown compression", { $0.method = 12 }),
            ("compressed data that is not", { $0.method = 8 }),
            ("a wrong size", { $0.statedSize = 3 }),
            ("zip64", { $0.statedSize = .max }),
        ] as [(String, (inout TestZip.Entry) -> Void)] {
            var changed = part
            change(&changed)
            archives[name] = TestZip.data(Self.folderEntries(version: "2026.11.02") + [changed])
        }
        for (name, archive) in archives {
            try await tools.assertRefused(.extractFailed("yt-dlp"), served: archive, name)
        }
        // Two files with one name on a disk that ignores case.
        let twice = TestZip.data(Self.folderEntries(version: "2026.11.02") + [TestZip.Entry("_internal/VERSION", "other")])
        do {
            try await tools.install(.archive(twice))
            XCTFail("Expected a refusal")
        } catch {}
        XCTAssertEqual(tools.onlyFolder(), installed)
        XCTAssertEqual(tools.stagingLeftovers(), [])
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.10.26")
    }

    /// An update from the one-file build and one from a folder build: at every moment `bin/yt-dlp` can be started,
    /// and each update leaves one folder.
    func testUpdatesNeverLeaveAMomentWithoutYtDlpAndKeepOneFolder() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.oneFile(version: "2026.10.26"))
        let watch = ExecutableWatch(tools.ytDlp)
        var folders: [URL] = []
        for version in ["2026.11.02", "2026.11.09"] {
            try await tools.install(.folder(version: version))
            let installed = try await tools.version()
            XCTAssertEqual(installed, version)
            folders.append(try XCTUnwrap(tools.onlyFolder()))
        }
        XCTAssertNotEqual(folders[0], folders[1])
        let (looks, misses) = await watch.stop()
        XCTAssertGreaterThan(looks, 1000)
        XCTAssertEqual(misses, 0, "of \(looks) looks")
    }

    func testAFailedOrCancelledUpdateKeepsTheInstalledFolder() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.folder(version: "2026.10.26"))
        let installed = try XCTUnwrap(tools.onlyFolder())
        let stranded = installed.deletingLastPathComponent().appendingPathComponent("stranded", isDirectory: true)
        try FileManager.default.createDirectory(at: stranded, withIntermediateDirectories: true)

        // The check runs the staged copy: it finds a build that does not start.
        let broken = TestZip.data([TestZip.Entry("yt-dlp_macos", "#!/bin/sh\necho no start >&2\nexit 3\n", mode: S_IFREG | 0o755)])
        try await tools.assertRefused(.verificationFailed("yt-dlp: no start"), served: broken)
        // A later step fails: the FFmpeg build is not the pinned one.
        try await tools.assertRefused(.checksumMismatch(file: "FFmpeg"), served: Self.folderArchive(version: "2026.11.02"), ffmpeg: Data("other".utf8))

        tools.server.hangs = "ffmpeg.zip"
        let cancelled = Task { try await tools.install(.folder(version: "2026.11.02")) }
        try await tools.server.hangStarted.wait("the FFmpeg download")
        cancelled.cancel()
        do {
            try await waitFor("the cancelled install", cancelled)
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}

        XCTAssertEqual(tools.folders(), [installed, stranded].sorted { $0.path < $1.path })
        XCTAssertEqual(tools.stagingLeftovers(), [])
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.10.26")

        // The next install that works also removes the folder of an attempt that was killed half way.
        tools.server.hangs = nil
        try await tools.install(.folder(version: "2026.11.02"))
        XCTAssertNotEqual(try XCTUnwrap(tools.onlyFolder()), installed)
    }

    /// yt-dlp loads parts of its folder while it works, so an update must not take the folder from under a download.
    func testTheFolderOfARunningYtDlpStaysUntilTheNextInstall() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        // A script would run as /bin/sh, so this yt-dlp is a program: it prints a version, or waits when asked to.
        let source = tools.root.appendingPathComponent("program.c")
        let program = tools.root.appendingPathComponent("program")
        try Data("""
        #include <stdio.h>
        #include <unistd.h>
        int main(int count, char **arguments) { puts("2026.10.26"); fflush(stdout); if (count == 1) pause(); return 0; }
        """.utf8).write(to: source)
        try await tools.run("/usr/bin/cc", ["-o", program.path, source.path])
        try await tools.install(.archive(TestZip.data([
            TestZip.Entry("yt-dlp_macos", content: try Data(contentsOf: program), mode: S_IFREG | 0o755),
        ])))
        let used = try XCTUnwrap(tools.onlyFolder())
        let started = TestEvent()
        let download = Task { [runner = tools.runner, ytDlp = tools.ytDlp] in
            try await runner.run(
                ExternalProcessRequest(executableURL: ytDlp, arguments: [], timeoutSeconds: 60),
                onStandardOutput: { _ in started.signal() }, onStandardError: { _ in }
            )
        }
        try await started.wait("the running yt-dlp")

        try await tools.install(.folder(version: "2026.11.02"))
        XCTAssertEqual(tools.folders().count, 2)
        XCTAssertTrue(tools.folders().contains(used))
        let version = try await tools.version()
        XCTAssertEqual(version, "2026.11.02", "a new start uses the new folder")

        download.cancel()
        _ = await download.result
        try await tools.install(.folder(version: "2026.11.09"))
        XCTAssertNotEqual(try XCTUnwrap(tools.onlyFolder()), used)
    }

    /// Quit ends helpers by process group; a yt-dlp started through the link and its child are in that group.
    func testQuitEndsAYtDlpStartedThroughTheLink() async throws {
        let tools = try Tools()
        defer { tools.remove() }
        try await tools.install(.folder(version: "2026.10.26"))
        let child = TestEvent()
        let pid = LockedValue<pid_t>(0)
        let download = Task { [runner = tools.runner, ytDlp = tools.ytDlp] in
            try await runner.run(
                ExternalProcessRequest(executableURL: ytDlp, arguments: ["download"], timeoutSeconds: 60),
                onStandardOutput: { line in
                    guard let number = pid_t(line.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
                    pid.set(number)
                    child.signal()
                },
                onStandardError: { _ in }
            )
        }
        try await child.wait("yt-dlp's child")
        XCTAssertEqual(tools.processGroups.liveGroupIDs.count, 1)

        tools.processGroups.reapLiveProcessGroups()
        let result = try await waitFor("the ended yt-dlp", download)
        XCTAssertNotEqual(result.exitCode, 0)
        // launchd reaps the child a moment after the kill; nothing announces that.
        for _ in 0..<200 where kill(pid.value, 0) == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(kill(pid.value, 0), -1, "yt-dlp's child is still running")
        XCTAssertTrue(tools.processGroups.liveGroupIDs.isEmpty)
    }

    // MARK: - Builds

    /// Answers only when it finds its `_internal` folder next to the real file, as yt-dlp's folder build does.
    fileprivate static let ytDlpScript = """
    #!/bin/sh
    cd "$(dirname "$(readlink -f "$0")")" || exit 1
    if [ "$1" = download ]; then sleep 60 & echo $!; wait; exit 0; fi
    exec cat _internal/version

    """

    fileprivate static func folderEntries(version: String) -> [TestZip.Entry] {
        [
            TestZip.Entry("_internal/", mode: S_IFDIR | 0o755),
            TestZip.Entry("_internal/version", version + "\n"),
            TestZip.Entry("_internal/lib/part.so", "part", mode: S_IFREG | 0o755),
            TestZip.Entry("yt-dlp_macos", ytDlpScript, mode: S_IFREG | 0o755),
        ]
    }

    fileprivate static func folderArchive(version: String) -> Data {
        TestZip.data(folderEntries(version: version))
    }
}

/// A temporary Tools folder with an installer that downloads from `server`.
private final class Tools: Sendable {
    enum Build {
        case folder(version: String)
        case oneFile(version: String)
        case archive(Data)
    }

    let root: URL
    let locator: HelperToolLocator
    let installer: HelperToolInstaller
    let server = ReleaseServer()
    let processGroups = LiveProcessGroupRegistry()
    let runner: FoundationExternalProcessRunner

    var ytDlp: URL { locator.managedExecutableURL(for: .ytDlp) }

    init() throws {
        root = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("YtDlpFolderInstallTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        locator = HelperToolLocator(managedRoot: root.appendingPathComponent("Tools", isDirectory: true), systemDirectories: [])
        runner = FoundationExternalProcessRunner(processGroups: processGroups)
        let pinned = { (name: String) in
            PinnedDownload(url: URL(string: "https://pins.example/\(name).zip")!, sha256: sha256Hex(ReleaseServer.program(name)))
        }
        installer = HelperToolInstaller(
            locator: locator,
            pins: HelperToolPins(
                ffmpeg: pinned("ffmpeg"), ffprobe: pinned("ffprobe"), uv: pinned("uv"),
                demucsRequirements: "", ytDlpSigningKey: TestYtDlpSigner.key
            ),
            downloader: server,
            processRunner: runner
        )
    }

    func remove() { try? FileManager.default.removeItem(at: root) }

    func install(_ build: Build) async throws {
        switch build {
        case let .folder(version):
            server.serve(["yt-dlp_macos.zip": YtDlpFolderInstallTests.folderArchive(version: version)])
        case let .archive(archive):
            server.serve(["yt-dlp_macos.zip": archive])
        case let .oneFile(version):
            server.serve(["yt-dlp_macos": Data("#!/bin/sh\necho \(version)\n".utf8)])
        }
        try await installer.install(.downloadAndConvert) { _ in }
    }

    /// Installs a release that serves `served` as the folder build, expects `error`, and checks that no new folder
    /// and no staging stays. `listed` holds what the signed list names, when that is not what is served.
    func assertRefused(
        _ error: HelperInstallError, served: Data, listed: [String: Data]? = nil, ffmpeg: Data? = nil,
        _ message: String = "", file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let before = folders()
        server.serve(["yt-dlp_macos.zip": served], listed: listed, ffmpeg: ffmpeg)
        do {
            try await installer.install(.downloadAndConvert) { _ in }
            XCTFail("Expected \(error) \(message)", file: file, line: line)
        } catch let refusal as HelperInstallError {
            XCTAssertEqual(refusal, error, message, file: file, line: line)
        }
        XCTAssertEqual(folders(), before, message, file: file, line: line)
        XCTAssertEqual(stagingLeftovers(), [], message, file: file, line: line)
    }

    func probe() -> HelperToolProbe {
        let today = DateComponents(calendar: Calendar(identifier: .gregorian), year: 2026, month: 11, day: 10).date
        return HelperToolProbe(runner: runner, referenceDate: today, locator: locator)
    }

    /// What `bin/yt-dlp` answers now.
    func version() async throws -> String {
        try await run(ytDlp.path, ["--version"])
    }

    @discardableResult
    func run(_ path: String, _ arguments: [String]) async throws -> String {
        let result = try await runner.run(ExternalProcessRequest(
            executableURL: URL(fileURLWithPath: path), arguments: arguments, timeoutSeconds: 60
        ))
        XCTAssertEqual(result.exitCode, 0, result.standardError)
        return result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func folders() -> [URL] {
        let directory = locator.managedRoot.appendingPathComponent("yt-dlp", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.sorted().map { directory.appendingPathComponent($0, isDirectory: true) }
    }

    func onlyFolder() -> URL? {
        let folders = folders()
        XCTAssertEqual(folders.count, 1, "\(folders)")
        return folders.first
    }

    func linkTarget() throws -> String {
        try FileManager.default.destinationOfSymbolicLink(atPath: ytDlp.path)
    }

    func permissions(_ url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    func stagingLeftovers() -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: locator.managedRoot.appendingPathComponent(".staging").path)) ?? []
    }
}

/// Serves a signed yt-dlp release and the two pinned FFmpeg archives, each file with the quarantine flag.
private final class ReleaseServer: HelperDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var requested: [String] = []
    private var hanging: String?
    /// Signalled when the download of `hangs` starts; it then ends only when cancelled.
    let hangStarted = TestEvent()

    var requests: [String] { lock.withLock { requested } }
    var hangs: String? {
        get { lock.withLock { hanging } }
        set { lock.withLock { hanging = newValue } }
    }

    /// A zip with one program, `name`, which answers `-version`.
    static func program(_ name: String) -> Data {
        TestZip.data([TestZip.Entry(name, "#!/bin/sh\necho \(name) version 9\n", mode: S_IFREG | 0o755)])
    }

    func serve(_ builds: [String: Data], listed: [String: Data]? = nil, ffmpeg: Data? = nil) {
        let sums = Data((listed ?? builds).map { "\(sha256Hex($0.value))  \($0.key)\n" }.sorted().joined().utf8)
        lock.withLock {
            requested = []
            files = builds.merging([
                "SHA2-256SUMS": sums,
                "SHA2-256SUMS.sig": TestYtDlpSigner.signature(of: sums),
                "ffmpeg.zip": ffmpeg ?? Self.program("ffmpeg"),
                "ffprobe.zip": Self.program("ffprobe"),
            ]) { first, _ in first }
        }
    }

    func download(
        _ url: URL, to destinationFile: URL, progress: @escaping @Sendable (Double?) -> Void
    ) async throws -> URL {
        let name = url.lastPathComponent
        let (file, hangs) = lock.withLock { () -> (Data?, Bool) in
            requested.append(name)
            return (files[name], hanging == name)
        }
        if hangs {
            hangStarted.signal()
            try await runUntilCancelled()
        }
        guard let file else { throw HelperInstallError.downloadFailed(name) }
        try file.write(to: destinationFile)
        let flag = Array("0083;00000000;Safari;".utf8)
        XCTAssertEqual(setxattr(destinationFile.path, "com.apple.quarantine", flag, flag.count, 0, 0), 0)
        return url
    }

    func fetchText(_ url: URL) async throws -> String { TestYtDlpSigner.releaseJSON() }
}

/// Writes zip archives entry by entry, also ones no ordinary program makes. It stores the content uncompressed.
private enum TestZip {
    struct Entry: CustomStringConvertible {
        var name: String
        var content: Data
        var mode: mode_t
        var flags: UInt16 = 0
        var method: UInt16 = 0
        var statedSize: UInt32

        init(_ name: String, content: Data, mode: mode_t = S_IFREG | 0o644) {
            (self.name, self.content, self.mode) = (name, content, mode)
            statedSize = UInt32(content.count)
        }

        init(_ name: String, _ content: String = "", mode: mode_t = S_IFREG | 0o644) {
            self.init(name, content: Data(content.utf8), mode: mode)
        }

        var description: String { "\(name.debugDescription) \(String(mode, radix: 8))" }
    }

    static func data(_ entries: [Entry]) -> Data {
        var archive = Data()
        var directory = Data()
        func bytes(_ value: some FixedWidthInteger) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func add(_ values: [any FixedWidthInteger], to data: inout Data) {
            for value in values { data += bytes(value) }
        }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let common: [any FixedWidthInteger] = [
                entry.flags, entry.method, UInt32(0), UInt32(0), UInt32(entry.content.count), entry.statedSize,
                UInt16(name.count), UInt16(0),
            ]
            let offset = UInt32(archive.count)
            add([UInt32(0x0403_4B50), UInt16(20)] + common, to: &archive)
            archive += name + entry.content
            add([UInt32(0x0201_4B50), UInt16(3 << 8 | 20), UInt16(20)] + common, to: &directory)
            add([UInt16(0), UInt16(0), UInt16(0), UInt32(entry.mode) << 16, offset], to: &directory)
            directory += name
        }
        let start = UInt32(archive.count)
        archive += directory
        let count = UInt16(entries.count)
        add([UInt32(0x0605_4B50), UInt16(0), UInt16(0), count, count, UInt32(directory.count), start, UInt16(0)], to: &archive)
        return archive
    }
}

/// Looks, as fast as it can, whether the file can be started.
private final class ExecutableWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var looks = 0
    private var misses = 0
    private let ended = TestEvent()

    init(_ url: URL) {
        Thread.detachNewThread { [self] in
            while !lock.withLock({ stopped }) {
                let missing = access(url.path, X_OK) != 0
                lock.withLock {
                    looks += 1
                    if missing { misses += 1 }
                }
            }
            ended.signal()
        }
    }

    func stop() async -> (looks: Int, misses: Int) {
        lock.withLock { stopped = true }
        try? await ended.wait("the end of the watch")
        return lock.withLock { (looks, misses) }
    }
}

private final class LockedValue<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
