import CoreTestSupport
import Foundation
import XCTest
@testable import NikoMusicCore

/// The two settings read from project files, over synthetic records. A record that is damaged or says more
/// than one thing gives no answer.
final class ProjectTempoAndKeyReaderTests: XCTestCase {
    // MARK: Cubase tempo

    func testACubaseProjectWithOneTempoGivesIt() throws {
        XCTAssertEqual(try tempo(of: tempoRecord([(128, 0)])), 128, accuracy: 0.001)
        // Cubase splits a constant tempo into several events.
        XCTAssertEqual(try tempo(of: tempoRecord([(92.5, 0), (92.5, 1_920), (92.6, 3_840)])), 92.5, accuracy: 0.001)
    }

    func testTheFixedTempoReplacesTheTrackOnlyWhileItIsActive() throws {
        XCTAssertEqual(try tempo(of: tempoRecord([(120, 0), (140, 1_920)], fixed: 101, fixedIsActive: true)), 101, accuracy: 0.001)
        XCTAssertEqual(try tempo(of: tempoRecord([(120, 0)], fixed: 101)), 120, accuracy: 0.001)
    }

    func testAProjectThatChangesItsTempoOrIsDamagedGivesNone() throws {
        let good = tempoRecord([(120, 0), (120, 1_920)])
        let records: [(String, Data)] = [
            ("two tempos", tempoRecord([(120, 0), (140, 1_920)])),
            ("a time that does not follow from the tempo", tempoRecord([(120, 0), (120, 1_920)], timeError: 0.5)),
            ("cut off", good.dropLast(8)),
            ("no tempo track", Data(count: 500)),
            ("no event", tempoRecord([])),
        ]
        for (name, record) in records { XCTAssertNil(ProjectTempoReader.tempo(at: try write(record, "cpr")), name) }
        XCTAssertNil(ProjectTempoReader.tempo(at: try write(good, "txt")), "not a project")
    }

    // MARK: Ableton tempo

    func testALiveSetGivesItsTempoUnlessItIsAutomated() throws {
        for track in ["MainTrack", "MasterTrack"] {
            XCTAssertEqual(ProjectTempoReader.tempo(at: try liveSet(track: track, manual: 126, automation: [])), 126, track)
        }
        // Live writes one event for a tempo nobody automated.
        XCTAssertEqual(ProjectTempoReader.tempo(at: try liveSet(track: "MainTrack", manual: 126, automation: [126])), 126)
        XCTAssertEqual(ProjectTempoReader.tempo(at: try liveSet(track: "MainTrack", manual: 126, automation: [90, 90])), 90)
        XCTAssertNil(ProjectTempoReader.tempo(at: try liveSet(track: "MainTrack", manual: 126, automation: [90, 126])))
    }

    // MARK: Cubase key

    func testTheScaleOfTheKeyEditorIsRead() throws {
        XCTAssertEqual(ProjectKeyReader.key(at: try write(keyRecord(root: 6, scale: 1), "cpr")), MusicalKey(tonic: 6, mode: .minor))
        XCTAssertEqual(ProjectKeyReader.key(at: try write(keyRecord(root: 7, scale: 0), "cpr")), MusicalKey(tonic: 7, mode: .major))
    }

    func testNoScaleAnotherScaleAndADamagedRecordGiveNoKey() throws {
        for (name, record) in [("no scale", keyRecord(root: 0, scale: 29)), ("dorian", keyRecord(root: 2, scale: 3)),
                               ("no such note", keyRecord(root: 12, scale: 0)), ("cut off", keyRecord(root: 6, scale: 1).dropLast(3)),
                               ("nothing", Data(count: 500))] {
            XCTAssertNil(ProjectKeyReader.key(at: try write(record, "cpr")), name)
        }
    }

    func testTheKeyIsFoundWhereverTheFileIsCutIntoChunks() throws {
        let record = keyRecord(root: 9, scale: 1)
        for start in stride(from: (4 << 20) - record.count - 1, through: (4 << 20) + 1, by: 1) {
            let file = Data(count: start) + record + Data(count: 100)
            XCTAssertEqual(ProjectKeyReader.key(at: try write(file, "cpr")), MusicalKey(tonic: 9, mode: .minor), "record at \(start)")
        }
    }

    /// Measured inside the task, before its autorelease pool drains.
    func testALongProjectIsNotKeptInMemory() async throws {
        let url = try write(Data(), "cpr")
        let megabytes = 400
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(megabytes) << 20)
        try handle.close()
        let before = Self.footprint()
        let after = await Task.detached {
            XCTAssertNil(ProjectKeyReader.key(at: url))
            return Self.footprint()
        }.value
        XCTAssertLessThan(after - before, Int64(megabytes / 4) << 20)
    }

    func testKeysHaveNamesMusiciansUse() {
        XCTAssertEqual(MusicalKey(tonic: 6, mode: .minor).name, "F# minor")
        XCTAssertEqual(MusicalKey(tonic: 10, mode: .major).name, "Bb major")
        XCTAssertEqual(MusicalKey(tonic: 0, mode: .major).relative.name, "A minor")
        for tonic in 0..<12 { XCTAssertEqual(MusicalKey(tonic: tonic, mode: .minor).relative.relative.tonic, tonic) }
    }

    private static func footprint() -> Int64 {
        var info = rusage_info_v4()
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return Int64(info.ri_phys_footprint)
    }

    // MARK: Records

    private func tempo(of record: Data) throws -> Double { try XCTUnwrap(ProjectTempoReader.tempo(at: write(record, "cpr"))) }

    /// Tempo and position (480 per quarter note) of each event.
    private func tempoRecord(_ events: [(bpm: Double, position: Double)], fixed: Float = 120, fixedIsActive: Bool = false, timeError: Double = 0) -> Data {
        var data = Data(count: 300) + Data("MTempoTrackEvent\0".utf8) + big(UInt16(4)) + big(UInt32(0)) + big(UInt32(events.count))
        var time = 0.0
        for (index, event) in events.enumerated() {
            if index > 0 { time += (event.position - events[index - 1].position) / 480 * 60 / events[index - 1].bpm + timeError }
            data += big(Float(60 / event.bpm).bitPattern) + big(time.bitPattern) + big(event.position.bitPattern) + big(UInt16(0))
        }
        return data + big(fixed.bitPattern) + big(UInt16(fixedIsActive ? 1 : 0))
    }

    private func keyRecord(root: Int64, scale: Int64) -> Data {
        Data("ScaleHelper Root Key\0".utf8) + big(UInt16(1)) + big(root) + big(UInt32(23))
            + Data("ScaleHelper Scale Type\0".utf8) + big(UInt16(1)) + big(scale)
    }

    private func big<Value: FixedWidthInteger>(_ value: Value) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    private func liveSet(track: String, manual: Double, automation: [Double]) throws -> URL {
        let events = automation.enumerated().map { "<FloatEvent Id=\"\($0)\" Time=\"\($0)\" Value=\"\($1)\" />" }.joined()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Ableton MajorVersion="5"><LiveSet><\(track)>
        <AutomationEnvelopes><Envelopes><AutomationEnvelope Id="0"><EnvelopeTarget><PointeeId Value="8" /></EnvelopeTarget>
        <Automation><Events>\(events)</Events></Automation></AutomationEnvelope></Envelopes></AutomationEnvelopes>
        <DeviceChain><Mixer><Tempo><Manual Value="\(manual)" /><AutomationTarget Id="8" /></Tempo></Mixer></DeviceChain>
        </\(track)></LiveSet></Ableton>
        """
        let url = temporaryURL("als")
        try writeGzip(xml, to: url)
        return url
    }

    private func write(_ data: Data, _ pathExtension: String) throws -> URL {
        let url = temporaryURL(pathExtension)
        try data.write(to: url)
        return url
    }

    private func temporaryURL(_ pathExtension: String) -> URL {
        let url = TestAudio.temporaryURL("project-reader", extension: pathExtension)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}
