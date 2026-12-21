import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class CPRPluginSummaryServiceTests: XCTestCase {
    func testParsesEmbeddedMarkerFromFixtureCPR() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugins-\(UUID().uuidString).cpr")
        let contents = "binary\u{0}NIKO_PLUGINS:EQ One,Compressor Pro\u{0}trailer"
        FileManager.default.createFile(atPath: file.path, contents: Data(contents.utf8))
        defer { try? FileManager.default.removeItem(at: file) }

        let summary = await CPRPluginSummaryService.loadPlugins(
            cprURL: file,
            subprocessRunner: { _ in nil }
        )
        XCTAssertEqual(summary.pluginNames, ["Compressor Pro", "EQ One"])
        XCTAssertEqual(summary.source, "marker")
    }

    /// The byte check before the marker search skips only texts the search would not find a marker in.
    func testMarkerByteCheckNeverHidesAMarkerTheTextSearchFinds() async throws {
        CPRPluginSummaryService.clearCache()
        defer { CPRPluginSummaryService.clearCache() }
        let filler = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 197 &+ $0 >> 7) })
        let contents: [(name: String, data: Data, source: String)] = [
            ("utf8 marker", Data("ü\u{0}NIKO_PLUGINS:EQ One,Comp\u{0}".utf8), "marker"),
            ("latin1 marker", Data([0xFF, 0xAD]) + Data("NIKO_PLUGINS:EQ One\n".utf8), "marker"),
            ("marker with the Kelvin sign", Data("NI\u{212A}O_PLUGINS:EQ One\n".utf8), "marker"),
            ("marker in the last window", filler + filler + Data("NIKO_PLUGINS:EQ One\n".utf8), "marker"),
            ("marker between the windows", filler + Data("NIKO_PLUGINS:EQ One\n".utf8) + filler, "empty"),
            ("empty marker, then a name", Data("NIKO_PLUGINS:\u{0}Name=\"Pro-Q 3\"".utf8), "parser"),
            ("other spelling", Data("NIKO_PLUGIN: EQ\u{0}VST3: Serum 2\u{0}".utf8), "parser"),
            ("nothing", filler, "empty"),
        ]
        for content in contents {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("plugins-\(UUID().uuidString).cpr")
            try content.data.write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            let window = try XCTUnwrap(
                CPRPluginSummaryService.readBoundedPrefixAndSuffix(at: file, fileManager: .default)
            )
            let text = try XCTUnwrap(String(data: window, encoding: .utf8) ?? String(data: window, encoding: .isoLatin1))
            let searched = CPRPluginSummaryService.parseEmbeddedMarker(in: text)
                ?? CPRPluginSummaryService.parsePluginNames(in: text)

            let summary = await CPRPluginSummaryService.loadPlugins(cprURL: file)

            XCTAssertEqual(summary.pluginNames, (searched ?? []).sorted(), content.name)
            XCTAssertEqual(summary.source, content.source, content.name)
        }
    }

    func testReturnsEmptyWhenNoPluginsFound() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty-\(UUID().uuidString).cpr")
        FileManager.default.createFile(atPath: file.path, contents: Data("fixture".utf8))
        defer { try? FileManager.default.removeItem(at: file) }

        let summary = await CPRPluginSummaryService.loadPlugins(
            cprURL: file,
            subprocessRunner: { _ in nil }
        )
        XCTAssertTrue(summary.pluginNames.isEmpty)
        XCTAssertEqual(summary.source, "empty")
    }

    func testSkipsInMemoryParserForOversizedCPR() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("large-\(UUID().uuidString).cpr")
        defer { try? FileManager.default.removeItem(at: file) }

        var data = Data(repeating: 0, count: 9 * 1024 * 1024)
        data.append(Data("Name=\"Huge Synth\"".utf8))
        try data.write(to: file)

        let summary = await CPRPluginSummaryService.loadPlugins(
            cprURL: file,
            subprocessRunner: { _ in nil }
        )
        XCTAssertTrue(summary.pluginNames.isEmpty)
        XCTAssertEqual(summary.source, "empty")
    }

    func testParsesSubprocessOutputWithoutCommentsOrBlankLines() {
        XCTAssertEqual(
            CPRPluginSummaryService.parsePluginListOutput("# generated\nEQ One\n\nCompressor Pro\n"),
            ["EQ One", "Compressor Pro"]
        )
    }

    func testCancellationStopsSubprocessPathAndDoesNotCacheEmptyFallback() async throws {
        CPRPluginSummaryService.clearCache()
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugins-cancel-\(UUID().uuidString).cpr")
        let contents = "binary\u{0}NIKO_PLUGINS:Marker Synth\u{0}trailer"
        FileManager.default.createFile(atPath: file.path, contents: Data(contents.utf8))
        defer { try? FileManager.default.removeItem(at: file) }
        let probe = PluginSubprocessProbe()

        let task = Task {
            await CPRPluginSummaryService.loadPlugins(
                cprURL: file,
                subprocessRunner: { _ in await probe.run() }
            )
        }
        try await probe.started.wait("the subprocess path to start")
        XCTAssertTrue(probe.started.hasHappened)
        task.cancel()
        try await probe.canceled.wait("the subprocess path to see the cancel")
        let canceledSummary = await task.value

        XCTAssertTrue(canceledSummary.pluginNames.isEmpty)
        XCTAssertTrue(probe.canceled.hasHappened)

        let uncanceledSummary = await CPRPluginSummaryService.loadPlugins(
            cprURL: file,
            subprocessRunner: { _ in nil }
        )
        XCTAssertEqual(uncanceledSummary.pluginNames, ["Marker Synth"])
        XCTAssertEqual(uncanceledSummary.source, "marker")
    }

    func testFullCacheKeepsJustInsertedOldProject() async throws {
        CPRPluginSummaryService.clearCache()
        defer { CPRPluginSummaryService.clearCache() }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("plugins-lru-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for index in 0..<128 {
            let file = directory.appendingPathComponent("recent-\(index).cpr")
            FileManager.default.createFile(atPath: file.path, contents: Data("fixture".utf8))
            _ = await CPRPluginSummaryService.loadPlugins(cprURL: file, subprocessRunner: { _ in ["Synth"] })
        }

        let oldFile = directory.appendingPathComponent("old.cpr")
        FileManager.default.createFile(atPath: oldFile.path, contents: Data("fixture".utf8))
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 946_684_800)],
            ofItemAtPath: oldFile.path
        )
        let calls = PluginSubprocessCallCounter()
        _ = await CPRPluginSummaryService.loadPlugins(
            cprURL: oldFile,
            subprocessRunner: { _ in await calls.record() }
        )
        let summary = await CPRPluginSummaryService.loadPlugins(
            cprURL: oldFile,
            subprocessRunner: { _ in await calls.record() }
        )

        let callCount = await calls.count
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(summary.pluginNames, ["Old Synth"])
    }
}

private actor PluginSubprocessCallCounter {
    private(set) var count = 0

    func record() -> [String]? {
        count += 1
        return ["Old Synth"]
    }
}

private actor PluginSubprocessProbe {
    nonisolated let started = TestEvent()
    nonisolated let canceled = TestEvent()

    func run() async -> [String]? {
        started.signal()
        do {
            try await runUntilCancelled()
            return ["Should Not Complete"]
        } catch is CancellationError {
            canceled.signal()
            return nil
        } catch {
            return nil
        }
    }
}
