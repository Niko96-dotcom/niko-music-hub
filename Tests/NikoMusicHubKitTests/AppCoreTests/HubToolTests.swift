import NikoMusicHubKit
import XCTest

/// The closed tool list: identity, sidebar order and sections, titles, Esc, ⌘ digits, launch
/// resolution and the stored shape (ported from the registry, section, shortcut-map and
/// feature metadata tests).
final class HubToolTests: XCTestCase {
    func testRawIDsAreTheStoredIDs() {
        XCTAssertEqual(HubTool.allCases.map(\.rawValue),
                       ["archive-browser", "bpm-tapper", "wav-converter", "audio-recorder", "downloader", "stem-separation"])
        XCTAssertEqual(HubTool.allCases.map(\.id), HubTool.allCases.map(\.rawValue))
    }

    func testTitlesAndSymbolsMatchTheShippedTools() {
        XCTAssertEqual(HubTool.allCases.map(\.title),
                       ["Archive Browser", "BPM Tapper", "WAV Converter", "Audio Recorder", "Downloader", "Stem Separation"])
        XCTAssertEqual(HubTool.allCases.map(\.systemImage),
                       ["music.note.list", "metronome", "waveform", "waveform.circle", "arrow.down.circle", "slider.horizontal.below.rectangle"])
    }

    func testPanesThatKeepEsc() {
        XCTAssertEqual(HubTool.allCases.filter(\.handlesEscape), [.archiveBrowser, .wavConverter, .downloader, .stemSeparation])
    }

    /// The Tools menu lists every tool in sidebar order with ⌘1…⌘6 and puts Settings last, with
    /// no digit (ported from the shortcut-map tests).
    func testToolsMenuEndsWithSettingsWhichHasNoDigit() {
        let menu = HubToolsMenuItem.all
        XCTAssertEqual(menu, HubTool.allCases.map(HubToolsMenuItem.tool) + [.settings])
        XCTAssertEqual(menu.map(\.title),
                       ["Archive Browser", "BPM Tapper", "WAV Converter", "Audio Recorder", "Downloader", "Stem Separation", "Settings"])
        XCTAssertEqual(menu.map(\.commandDigit), ["1", "2", "3", "4", "5", "6", nil])
        XCTAssertEqual(menu.last, .settings)
        XCTAssertNil(HubToolsMenuItem.settings.commandDigit)
    }

    // MARK: - Stored shape

    func testDecodesTheLegacyObjectAndABareString() throws {
        XCTAssertEqual(try decode(#"{"rawValue":"wav-converter"}"#), .wavConverter)
        XCTAssertEqual(try decode(#""stem-separation""#), .stemSeparation)
    }

    func testEncodesTheLegacyObjectSoA191BuildCanReadIt() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(HubTool.downloader)) as? [String: String]
        XCTAssertEqual(object, ["rawValue": "downloader"])
        for tool in HubTool.allCases {
            XCTAssertEqual(try decode(String(decoding: JSONEncoder().encode(tool), as: UTF8.self)), tool)
        }
    }

    func testAnUnknownOrMalformedIDIsADecodingError() {
        for json in [#"{"rawValue":"dev-tool"}"#, #""settings""#, #"{"id":"downloader"}"#, "42"] {
            XCTAssertThrowsError(try decode(json), json) { error in
                XCTAssertTrue(error is DecodingError, "\(json): \(error)")
            }
        }
    }

    private func decode(_ json: String) throws -> HubTool {
        try JSONDecoder().decode(HubTool.self, from: Data(json.utf8))
    }
}

/// A tool's view model is built once and kept (ported from the Stem Separation feature's session test).
@MainActor
final class HubToolSessionsTests: XCTestCase {
    private final class Model {}

    func testAToolKeepsTheModelItsFirstVisitBuilt() {
        let sessions = HubToolSessions()
        var builds = 0
        let first = sessions.model(for: .stemSeparation) { builds += 1; return Model() }
        let second = sessions.model(for: .stemSeparation) { builds += 1; return Model() }
        let other = sessions.model(for: .downloader) { builds += 1; return Model() }

        XCTAssertIdentical(first, second)
        XCTAssertNotIdentical(first, other)
        XCTAssertEqual(builds, 2)
    }
}
