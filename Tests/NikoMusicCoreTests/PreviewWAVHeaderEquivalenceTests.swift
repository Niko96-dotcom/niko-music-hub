import CoreTestSupport
import XCTest
@testable import NikoMusicCore

/// The WAV duration comes from one read of the first block when the whole answer lies in it. The reader it
/// replaced, kept here, reads chunk by chunk: both must give the same duration, or none, for every header.
final class PreviewWAVHeaderEquivalenceTests: XCTestCase {
    private var url: URL!

    override func setUp() { url = TestAudio.temporaryURL("NMH-WAVHeader") }
    override func tearDown() { try? FileManager.default.removeItem(at: url) }

    /// Writes `data`, compares both ways of opening the file with the old reader and returns the duration.
    @discardableResult
    private func duration(of data: Data, _ label: String, line: UInt = #line) throws -> Double? {
        try data.write(to: url)
        let old = try ChunkByChunkReader.duration(of: url)
        let descriptor = open(url.path, O_RDONLY)
        defer { close(descriptor) }
        XCTAssertEqual(PreviewWAVDurationReader.durationSeconds(for: url, openedAs: descriptor), old, label, line: line)
        XCTAssertEqual(PreviewWAVDurationReader.durationSeconds(for: url), old, label, line: line)
        return old
    }

    private func chunk(_ tag: String, _ payload: Data, claiming size: UInt32? = nil, padded: Bool = true) -> Data {
        var data = Data(tag.utf8) + le32(size ?? UInt32(payload.count)) + payload
        if padded, payload.count % 2 == 1 { data.append(0) }
        return data
    }

    private func le32(_ value: UInt32) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }

    private func fmt(encoding: UInt16 = 1, bytesPerSecond: UInt32 = 88_200, extra: Int = 0) -> Data {
        chunk("fmt ", Data([UInt8(encoding & 0xFF), UInt8(encoding >> 8), 1, 0]) + le32(44_100) + le32(bytesPerSecond)
            + Data([2, 0, 16, 0]) + Data(count: extra))
    }

    private func riff(_ chunks: [Data], magic: String = "RIFF", claiming size: UInt32? = nil) -> Data {
        let body = chunks.reduce(Data("WAVE".utf8), +)
        return Data(magic.utf8) + le32(size ?? UInt32(body.count)) + body
    }

    func testHeadersOfEveryShape() throws {
        let audio = chunk("data", Data(count: 882))
        XCTAssertEqual(try duration(of: riff([fmt(), audio]), "plain"), 0.01)
        XCTAssertEqual(try duration(of: riff([audio, fmt()]), "data before fmt"), 0.01)
        XCTAssertEqual(try duration(of: riff([fmt(extra: 24), audio]), "extended fmt"), 0.01)
        XCTAssertEqual(try duration(of: riff([chunk("JUNK", Data(count: 27)), fmt(), audio]), "odd chunk, padded"), 0.01)
        XCTAssertNil(try duration(of: riff([chunk("JUNK", Data(count: 27), padded: false), fmt(), audio]), "odd chunk, unpadded"))
        XCTAssertEqual(try duration(of: riff([chunk("bext", Data(count: 602)), fmt(), audio]), "bext"), 0.01)
        // The answer needs bytes behind the first block, at each boundary around it.
        for size in 4_020...4_110 {
            XCTAssertEqual(try duration(of: riff([chunk("iXML", Data(count: size)), fmt(), audio]), "metadata of \(size)"), 0.01)
            XCTAssertEqual(try duration(of: riff([fmt(), chunk("iXML", Data(count: size)), audio]), "late data, \(size)"), 0.01)
        }
        for encoding: UInt16 in [0, 1, 2, 3, 0x11, 0xFFFD, 0xFFFE, 0xFFFF] {
            try duration(of: riff([fmt(encoding: encoding), audio]), "encoding \(encoding)")
        }
        XCTAssertNil(try duration(of: riff([fmt(bytesPerSecond: 0), audio]), "no rate"))
        XCTAssertEqual(try duration(of: riff([fmt(bytesPerSecond: 0), audio, fmt()]), "a second fmt has the rate"), 0.01)
        XCTAssertNil(try duration(of: riff([fmt(), audio], magic: "RF64"), "RF64"))
        XCTAssertNil(try duration(of: riff([fmt(), audio], magic: "BW64", claiming: .max), "BW64"))
        XCTAssertNil(try duration(of: riff([fmt(), audio], magic: "RIFX"), "big endian"))
        XCTAssertNil(try duration(of: riff([fmt(), audio], claiming: 20), "RIFF size too small"))
        XCTAssertNotNil(try duration(of: riff([fmt(), chunk("data", Data(count: 4), claiming: 900_000)], claiming: .max), "audio cut off"))
        XCTAssertNil(try duration(of: riff([fmt(), chunk("data", Data(), claiming: .max)], claiming: .max), "chunk beyond RIFF"))
        XCTAssertNil(try duration(of: riff([chunk("fmt ", Data(count: 14)), audio]), "short fmt"))
        XCTAssertNil(try duration(of: riff(Array(repeating: chunk("JUNK", Data()), count: 255) + [fmt(), audio]), "255 chunks first"))
        XCTAssertNotNil(try duration(of: riff(Array(repeating: chunk("JUNK", Data()), count: 254) + [fmt(), audio]), "254 chunks first"))
        XCTAssertNil(try duration(of: Data(), "empty"))
    }

    func testTruncatedAndDamagedHeaders() throws {
        let complete = riff([
            chunk("JUNK", Data(count: 27)), chunk("bext", Data(count: 602)), fmt(extra: 2),
            chunk("LIST", Data(count: 33)), chunk("data", Data(count: 200)),
        ])
        for length in 0...complete.count { try duration(of: complete.prefix(length), "cut at \(length)") }
        let long = riff([fmt(), chunk("iXML", Data(count: 4_100)), chunk("data", Data(count: 200))])
        for length in 4_080...long.count { try duration(of: long.prefix(length), "long, cut at \(length)") }

        var generator = SeededRandom(seed: 11)
        var readable = 0
        for round in 0..<1_500 {
            var damaged = complete
            for _ in 0..<Int.random(in: 1...4, using: &generator) {
                damaged[Int.random(in: 0..<damaged.count, using: &generator)] = .random(in: 0...255, using: &generator)
            }
            if try duration(of: damaged, "damaged, round \(round)") != nil { readable += 1 }
        }
        XCTAssertGreaterThan(readable, 400)
        XCTAssertLessThan(readable, 1_500)
    }

    func testRandomChunkSeriesAndRandomBytes() throws {
        var generator = SeededRandom(seed: 12)
        let tags = ["fmt ", "data", "JUNK", "bext", "LIST", "FMT ", "\0\0\0\0", "fmt\u{7F}"]
        for round in 0..<1_500 {
            let chunks = (0..<Int.random(in: 0...6, using: &generator)).map { _ -> Data in
                let sizes = [0, 1, 15, 16, 17, 40, 601, 4_000, 5_000]
                let payload = Data((0..<sizes.randomElement(using: &generator)!).map { _ in UInt8.random(in: 0...3, using: &generator) })
                let claimed: UInt32? = Int.random(in: 0..<8, using: &generator) == 0 ? .random(in: 0...6_000, using: &generator) : nil
                return Bool.random(using: &generator)
                    ? fmt(encoding: [1, 3, 0xFFFE, 7].randomElement(using: &generator)!)
                    : chunk(tags.randomElement(using: &generator)!, payload, claiming: claimed, padded: Bool.random(using: &generator))
            }
            let claimed: UInt32? = Int.random(in: 0..<5, using: &generator) == 0 ? .random(in: 0...9_000, using: &generator) : nil
            try duration(of: riff(chunks, claiming: claimed), "chunks, round \(round)")

            let noise = Data((0..<Int.random(in: 0...80, using: &generator)).map { _ in UInt8.random(in: 0...255, using: &generator) })
            try duration(of: noise, "noise, round \(round)")
            try duration(of: Data("RIFF".utf8) + le32(.random(in: 0...200, using: &generator)) + Data("WAVE".utf8) + noise, "noise in RIFF, round \(round)")
        }
    }

    /// Only a regular file has a header to read; a folder named like one has none.
    func testAFolderHasNoDuration() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertNil(PreviewWAVDurationReader.durationSeconds(for: url))
    }
}

/// The reader before the first-block read, unchanged.
private enum ChunkByChunkReader {
    static func duration(of url: URL) throws -> Double? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return wavDuration(from: handle)
    }

    private static func wavDuration(from handle: FileHandle) -> Double? {
        guard let header = try? handle.read(upToCount: 12), header.count == 12,
              String(data: header[0..<4], encoding: .ascii) == "RIFF",
              String(data: header[8..<12], encoding: .ascii) == "WAVE" else { return nil }
        let riffEnd = UInt64(uint32(header, at: 4)) + 8
        var offset: UInt64 = 12
        var bytesPerSecond: UInt32?
        var dataSize: UInt32?
        for _ in 0..<256 {
            guard offset + 8 <= riffEnd,
                  (try? handle.seek(toOffset: offset)) != nil,
                  let chunk = try? handle.read(upToCount: 8), chunk.count == 8 else { return nil }
            let size = uint32(chunk, at: 4)
            guard offset + 8 + UInt64(size) <= riffEnd else { return nil }
            let tag = String(data: chunk[0..<4], encoding: .ascii)
            if tag == "fmt " {
                guard size >= 16, let format = try? handle.read(upToCount: 16), format.count == 16 else { return nil }
                let encoding = UInt16(format[0]) | UInt16(format[1]) << 8
                guard [1, 3, 0xfffe].contains(encoding) else { return nil }
                bytesPerSecond = uint32(format, at: 8)
            } else if tag == "data" {
                dataSize = size
            }
            if let rate = bytesPerSecond, rate > 0, let size = dataSize {
                return Double(size) / Double(rate)
            }
            offset += 8 + UInt64(size) + UInt64(size % 2)
        }
        return nil
    }

    private static func uint32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) | UInt32(data[offset + 1]) << 8
            | UInt32(data[offset + 2]) << 16 | UInt32(data[offset + 3]) << 24
    }
}
