import CoreTestSupport
import XCTest
@testable import NikoMusicCore

final class CPRPluginSummaryServiceTests: XCTestCase {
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

    func testParsesSubprocessOutputWithoutCommentsOrBlankLines() {
        XCTAssertEqual(
            CPRPluginSummaryService.parsePluginListOutput("# generated\nEQ One\n\nCompressor Pro\n"),
            ["EQ One", "Compressor Pro"]
        )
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
