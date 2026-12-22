import Foundation
@testable import NikoMusicCore
import XCTest

/// `StoredSongRowReader` against `JSONDecoder`: the same song for every row it reads, and no answer for the rest.
final class StoredSongRowReaderTests: XCTestCase {
    /// A property that the reader does not know makes it leave every row to the slow decoder. The song here has a
    /// value in every stored property, so a new one fails this test until the reader and the song below have it.
    func testReadsASongWithEveryPropertySet() throws {
        let song = Self.fullSong()
        for value in [song, song.projectVersions[0], song.latestCPR as Any, song.previewCandidates[0]] {
            for property in Mirror(reflecting: value).children {
                let text = String(describing: property.value)
                XCTAssertFalse(["nil", "[]", ""].contains(text), "\(property.label ?? "") has no value in this song")
            }
        }
        let row = try Self.row(song)
        let read = try XCTUnwrap(StoredSongRowReader.song(from: row), "the reader does not know this row")
        XCTAssertEqual(read, song)
        XCTAssertEqual(try Self.row(read), row)
    }

    func testReadsASongWithNoOptionalProperty() throws {
        let song = Song(folderPath: URL(fileURLWithPath: "/archive/Empty", isDirectory: true), originalFolderName: "", displayTitle: "")
        XCTAssertEqual(StoredSongRowReader.song(from: try Self.row(song)), song)
    }

    func testRandomSongsEqualTheDecodedOnes() throws {
        var random = Random(state: 20_261_222)
        var readRows = 0
        for _ in 0..<400 {
            let row = try Self.row(random.song())
            let decoded = try Self.decoder.decode(Song.self, from: row)
            // `\u` escapes are the one spelling of the encoder that the reader leaves to `JSONDecoder`.
            guard let read = StoredSongRowReader.song(from: row) else {
                XCTAssertTrue(String(decoding: row, as: UTF8.self).contains("\\u"), String(decoding: row, as: UTF8.self))
                continue
            }
            readRows += 1
            XCTAssertEqual(read, decoded)
            // Equal strings can differ in their bytes (composed and decomposed letters): encoded again, they cannot.
            XCTAssertEqual(try Self.row(read), try Self.row(decoded))
            XCTAssertEqual(Array(read.id.utf8), Array(decoded.id.utf8))
        }
        XCTAssertGreaterThan(readRows, 200)
    }

    /// Damaged and unusual rows: no song, or the one `JSONDecoder` finds.
    func testDamagedRowsAreNeverReadDifferently() throws {
        let row = try Self.row(Self.fullSong())
        for length in 0..<row.count {
            XCTAssertNil(StoredSongRowReader.song(from: row.prefix(length)), "cut to \(length) bytes")
        }
        var random = Random(state: 7)
        for _ in 0..<4_000 {
            var damaged = row
            let position = random.below(row.count)
            switch random.below(3) {
            case 0: damaged[position] = UInt8(random.below(256))
            case 1: damaged.remove(at: position)
            default: damaged.insert(random.pick(Array(#"0-.e,:"{}[]\n "#.utf8)), at: position)
            }
            guard let read = StoredSongRowReader.song(from: damaged) else { continue }
            let decoded = try? Self.decoder.decode(Song.self, from: damaged)
            XCTAssertEqual(read, decoded, "\(position): \(String(decoding: damaged, as: UTF8.self))")
        }
    }

    func testUnusualSpellingsAreLeftToJSONDecoder() throws {
        let row = String(decoding: try Self.row(Self.fullSong()), as: UTF8.self)
        for (usual, unusual) in [
            (#"{"aliases":"#, #"{ "aliases":"#), (#""isIgnored":true"#, #""isIgnored":1"#), (#""isIgnored":true,"#, ""),
            (#""aliases":"#, #""zUnknown":1,"aliases":"#), (#""appNote":"A note""#, #""appNote":null"#),
            ("2023-11-14T22:13:20Z", "2023-11-14T22:13:20.5Z"), (#""boardPosition":697.7"#, #""boardPosition":0697.7"#),
            ("A note", #"A \u006eote"#), (#""boardPosition":697.7"#, #""boardPosition":1e-400"#), (#""cprSelectionMode":"manual""#, #""cprSelectionMode":"other""#),
        ] {
            XCTAssertTrue(row.contains(usual), usual)
            XCTAssertNil(StoredSongRowReader.song(from: Data(row.replacingOccurrences(of: usual, with: unusual).utf8)), unusual)
        }
        XCTAssertNil(StoredSongRowReader.song(from: Data((row + " ").utf8)))
    }

    // MARK: - Rows

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// The bytes `SQLiteArchiveIndexStore` stores for `song`.
    private static func row(_ song: Song) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(song)
    }

    private static func fullSong() -> Song {
        let folder = URL(fileURLWithPath: "/archive/Glühwurm \"7\"", isDirectory: true)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let version = ProjectVersion(filePath: folder.appendingPathComponent("Glühwurm v3.cpr"), fileName: "Glühwurm v3.cpr",
                                     modifiedAt: date, detectedVersionNumber: 3)
        var candidate = PreviewCandidate(
            filePath: folder.appendingPathComponent("Artist - Glühwurm mix.wav"), fileName: "Artist - Glühwurm mix.wav", folderRole: .mixdown,
            modifiedAt: date.addingTimeInterval(1), detectedRole: .mainMix, detectedVersionNumber: 2, durationSeconds: 181.25,
            confidenceScore: 8.5, confidenceReasons: ["folder:mixdown", "recency"]
        )
        candidate.namedDeliveryModifiedAt = date.addingTimeInterval(2)
        return Song(
            folderPath: folder, originalFolderName: "Glühwurm", displayTitle: "Glühwurm 🔥", projectVersions: [version],
            previewCandidates: [candidate], scanWarnings: ["A warning"], sidecarNotes: "Line 1\nLine 2\t\\ end\r\n",
            mainPreviewCandidateID: candidate.id, latestCPR: version, virtualTitle: "A/B", aliases: ["Worm"], appNote: "A note",
            previewSelectionMode: .manual, ignoredPreviewCandidateIDs: ["/ignored.wav"], collaboratorIDs: ["id-1"],
            collaboratorNames: ["Lena"], workflowStatus: .prod, boardPosition: 697.7, isIgnored: true, cprSelectionMode: .manual,
            manualMainCPRID: version.id, ignoredCPRVersionIDs: ["/ignored.cpr"]
        )
    }

    private struct Random {
        var state: UInt64

        mutating func below(_ limit: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(limit))
        }

        mutating func pick<T>(_ values: [T]) -> T { values[below(values.count)] }
        mutating func maybe<T>(_ value: T) -> T? { below(2) == 0 ? value : nil }

        mutating func text() -> String {
            (0..<below(5)).map { _ in
                pick(["Neon", " ", "/", "\"", "\\", "\n", "\t", "\r", "ü", "u\u{308}", "한글", "👩🏽‍🎤", "\u{FEFF}", "%20", "#", "?", "{", "]", ",", ":",
                      below(12) == 0 ? "\u{1}" : "x", below(2) == 0 ? "\u{8}" : "\u{C}", "é", "\u{7F}", "\u{2028}"])
            }.joined()
        }

        mutating func texts() -> [String] { (0..<below(3)).map { _ in text() } }

        mutating func number() -> Double {
            pick([0, -0.0, 1, 8, -3, 0.1, 1.0 / 3, 697.7, 1e-7, 1e21, -2.5e-300, .greatestFiniteMagnitude, .leastNonzeroMagnitude, 123_456_789.125])
        }

        mutating func date() -> Date {
            Date(timeIntervalSince1970: Double(below(2_000_000_000)))
        }

        mutating func url(isDirectory: Bool = false) -> URL {
            let name = text().replacingOccurrences(of: "/", with: "-")
            return URL(fileURLWithPath: "/archive/\(name)x", isDirectory: isDirectory)
        }

        mutating func version() -> ProjectVersion {
            ProjectVersion(filePath: url(), fileName: text(), modifiedAt: date(), detectedVersionNumber: maybe(pick([0, 1, -7, .max, .min])))
        }

        mutating func candidate() -> PreviewCandidate {
            var candidate = PreviewCandidate(
                filePath: url(), fileName: text(), folderRole: pick([.mixdown, .stems, .samples, .root, .other]), modifiedAt: date(),
                detectedRole: pick([.mainMix, .master, .preview, .instrumental, .acapella, .stems, .unknown]), fileExtension: maybe(text()),
                detectedVersionNumber: maybe(below(100)), durationSeconds: maybe(number()), confidenceScore: number(), confidenceReasons: texts()
            )
            candidate.namedDeliveryModifiedAt = maybe(date())
            return candidate
        }

        mutating func song() -> Song {
            Song(
                folderPath: url(isDirectory: true), originalFolderName: text(), displayTitle: text(),
                projectVersions: (0..<below(4)).map { _ in version() }, previewCandidates: (0..<below(4)).map { _ in candidate() },
                scanWarnings: texts(), sidecarNotes: maybe(text()), mainPreviewCandidateID: maybe(text()), latestCPR: maybe(version()),
                virtualTitle: maybe(text()), aliases: texts(), appNote: maybe(text()), previewSelectionMode: pick([.auto, .manual]),
                ignoredPreviewCandidateIDs: texts(), collaboratorIDs: texts(), collaboratorNames: texts(),
                workflowStatus: maybe(pick(ProjectWorkflowStatus.allCases)), boardPosition: maybe(number()), isIgnored: below(2) == 0,
                cprSelectionMode: pick([.auto, .manual]), manualMainCPRID: maybe(text()), ignoredCPRVersionIDs: texts()
            )
        }
    }
}
