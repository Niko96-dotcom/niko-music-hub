import AppCore
import HubTestSupport
import XCTest

/// Golden backward-compatibility tests for every place a tool ID is persisted. The literals are
/// the exact shapes the shipped 1.9.1 app writes; they must keep decoding in every later build.
///
/// Persisted tool IDs (1.9.1):
/// - `output-inbox.json` and its `output-inbox.trimmed.json` archive: `[OutputInboxItem]`, the tool
///   ID as the legacy object `{"rawValue": "<id>"}`.
/// - The `hub.shell.selectedToolID` preference: the bare raw ID string.
/// Not persisted (in memory only, nothing to decode): navigation history, Quick Access requests,
/// job records (`Job`, `ShellJobStatus`) and the Settings pane. `AppSettings` stores no tool ID.
final class PersistedToolIDGoldenTests: XCTestCase {
    /// An `output-inbox.json` as 1.9.1 writes it (`JSONEncoder`, pretty-printed, sorted keys).
    static let outputInbox191 = #"""
    [
      {
        "createdAt" : 785000000,
        "fileURL" : "file:\/\/\/Volumes\/Studio\/Exports\/Mix%20A.wav",
        "id" : "6F9A1C2E-0B1D-4C55-9E7A-1D2B3C4D5E01",
        "metadata" : {
          "kind" : "conversion"
        },
        "sourceToolID" : {
          "rawValue" : "wav-converter"
        },
        "status" : "available"
      },
      {
        "createdAt" : 785000300,
        "fileURL" : "file:\/\/\/Users\/someone\/Music\/Hub%20Output\/Track.m4a",
        "id" : "6F9A1C2E-0B1D-4C55-9E7A-1D2B3C4D5E02",
        "metadata" : {
          "sourceURL" : "https:\/\/example.com\/watch?v=1"
        },
        "sourceToolID" : {
          "rawValue" : "downloader"
        },
        "status" : "missing"
      },
      {
        "createdAt" : 785000100,
        "fileURL" : "file:\/\/\/Users\/someone\/Music\/Hub%20Output\/Take%201.wav",
        "id" : "6F9A1C2E-0B1D-4C55-9E7A-1D2B3C4D5E03",
        "metadata" : {

        },
        "sourceToolID" : {
          "rawValue" : "audio-recorder"
        },
        "status" : "pending"
      },
      {
        "createdAt" : 785000200,
        "fileURL" : "file:\/\/\/Users\/someone\/Music\/Hub%20Output\/Song%20(Vocals).wav",
        "id" : "6F9A1C2E-0B1D-4C55-9E7A-1D2B3C4D5E04",
        "metadata" : {
          "stemRole" : "vocals"
        },
        "sourceToolID" : {
          "rawValue" : "stem-separation"
        },
        "status" : "failed"
      }
    ]
    """#

    func testOutputInboxWrittenBy191DecodesWithItsToolsAndOrder() throws {
        let storeURL = try writeInbox(Self.outputInbox191)

        let items = try JSONOutputInboxStore(storageURL: storeURL).listItems()

        // Newest first by `createdAt`, as the inbox shows them.
        XCTAssertEqual(items.map { String($0.id.uuidString.suffix(2)) }, ["02", "04", "03", "01"])
        XCTAssertEqual(items.map(\.sourceToolID.rawValue), ["downloader", "stem-separation", "audio-recorder", "wav-converter"])
        XCTAssertEqual(items.map(\.status), [.missing, .failed, .pending, .available])
        XCTAssertEqual(items.map(\.fileURL.lastPathComponent), ["Track.m4a", "Song (Vocals).wav", "Take 1.wav", "Mix A.wav"])
        XCTAssertEqual(items.map(\.createdAt.timeIntervalSinceReferenceDate), [785000300, 785000200, 785000100, 785000000])
        XCTAssertEqual(items[0].metadata, ["sourceURL": "https://example.com/watch?v=1"])
        XCTAssertEqual(items[3].metadata, ["kind": "conversion"])
        XCTAssertEqual(items[2].metadata, [:])
        XCTAssertNil(JSONOutputInboxStore(storageURL: storeURL).takeCorruptionWarning(), "a 1.9.1 inbox is not quarantined")
    }

    /// The trimmed-row archive has the same shape; decoding it directly is what the store does.
    func testTrimmedArchiveShapeWrittenBy191Decodes() throws {
        let items = try JSONDecoder().decode([OutputInboxItem].self, from: Data(Self.outputInbox191.utf8))
        XCTAssertEqual(items.map(\.sourceToolID.rawValue), ["wav-converter", "downloader", "audio-recorder", "stem-separation"])
    }

    /// Encoding keeps the 1.9.1 shape, so a 1.9.1 build still reads the inbox after a downgrade.
    func testReEncodingTheInboxWritesThe191Shape() throws {
        let items = try JSONDecoder().decode([OutputInboxItem].self, from: Data(Self.outputInbox191.utf8))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let reEncoded = try JSONSerialization.jsonObject(with: encoder.encode(items)) as? NSArray
        let golden = try JSONSerialization.jsonObject(with: Data(Self.outputInbox191.utf8)) as? NSArray
        XCTAssertNotNil(golden)
        XCTAssertEqual(reEncoded, golden)
    }

    /// The store writes the tool ID as the legacy object, never as a bare string.
    func testStoreWritesTheToolIDAsTheLegacyObject() throws {
        let storeURL = try writeInbox("[]")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        try store.addItem(OutputInboxItem(
            fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("out.wav"),
            sourceToolID: .wavConverter
        ))

        let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: storeURL)) as? [[String: Any]]
        XCTAssertEqual(rows?.count, 1)
        XCTAssertEqual(rows?.first?["sourceToolID"] as? [String: String], ["rawValue": "wav-converter"])
    }

    /// The `hub.shell.selectedToolID` preference holds the bare raw ID. Each built-in ID restores
    /// its tool; "settings" (the old sidebar row), the retired debug tools and an unknown or empty
    /// value restore the Archive Browser; `-ui-tool` wins over the stored value.
    @MainActor
    func testSelectedToolPreferenceWrittenBy191Restores() throws {
        for raw in ["archive-browser", "bpm-tapper", "wav-converter", "audio-recorder", "downloader", "stem-separation"] {
            XCTAssertEqual(try restoredTool(storedRaw: raw), raw)
        }
        for raw in ["settings", "dev-tool", "design-system-preview", "missing-tool", "  ", ""] {
            XCTAssertEqual(try restoredTool(storedRaw: raw), "archive-browser", "stored \(raw)")
        }
        XCTAssertEqual(try restoredTool(storedRaw: nil), "archive-browser")
        XCTAssertEqual(try restoredTool(storedRaw: " downloader \n"), "downloader")
        XCTAssertEqual(try restoredTool(storedRaw: "downloader", uiTool: "bpm-tapper"), "bpm-tapper")
        XCTAssertEqual(try restoredTool(storedRaw: "downloader", uiTool: "settings"), "archive-browser")
        XCTAssertEqual(try restoredTool(storedRaw: "downloader", uiTool: "  "), "downloader")
    }

    /// A selection is stored as the bare raw ID string, the shape 1.9.1 reads back.
    @MainActor
    func testSelectedToolIsStoredAsTheBareRawID() {
        let preferences = InMemoryPreferenceStore()
        HubShellSession(preferences: preferences).setSelectedToolID(.stemSeparation)
        XCTAssertEqual(preferences.string(forKey: "hub.shell.selectedToolID"), "stem-separation")
    }

    @MainActor
    private func restoredTool(storedRaw: String?, uiTool: String? = nil) throws -> String? {
        let preferences = InMemoryPreferenceStore()
        if let storedRaw { preferences.set(storedRaw, forKey: "hub.shell.selectedToolID") }
        let environment = uiTool.map { ["NIKO_MUSIC_HUB_UI_TOOL": $0] } ?? [:]
        return HubShellSession(preferences: preferences)
            .restoreSelectedToolID(environment: environment).rawValue
    }

    private func writeInbox(_ json: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PersistedToolIDGoldenTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("output-inbox.json")
        try Data(json.utf8).write(to: url)
        return url
    }
}

extension PersistedToolIDGoldenTests {
    /// Up to 1.9.1 a tool ID was an open string, so a row from a tool this build lacks decoded and
    /// was shown. No release build wrote one (only the four output tools write rows). Now the row is
    /// left out and every other row stays; the file is not quarantined.
    func testAnInboxRowFromAnUnknownToolIsLeftOutAndTheRestStay() throws {
        let json = Self.outputInbox191.replacingOccurrences(of: #""rawValue" : "downloader""#, with: #""rawValue" : "dev-tool""#)
        XCTAssertNotEqual(json, Self.outputInbox191)
        let storeURL = try writeInbox(json)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        let items = try store.listItems()

        XCTAssertEqual(items.map(\.sourceToolID), [.stemSeparation, .audioRecorder, .wavConverter])
        XCTAssertNil(store.takeCorruptionWarning(), "an unknown tool is not corruption")
        XCTAssertNil(store.lastQuarantineURL)
        XCTAssertEqual(try Data(contentsOf: storeURL), Data(json.utf8), "reading leaves the file as it was")
    }

    /// Any other undecodable row still sets the whole file aside, as before.
    func testAMalformedInboxRowStillQuarantinesTheFile() throws {
        let json = Self.outputInbox191.replacingOccurrences(of: #""status" : "missing""#, with: #""status" : "exploded""#)
        XCTAssertNotEqual(json, Self.outputInbox191)
        let storeURL = try writeInbox(json)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        XCTAssertEqual(try store.listItems(), [])
        XCTAssertNotNil(store.takeCorruptionWarning())
        XCTAssertNotNil(store.lastQuarantineURL)
    }
}
