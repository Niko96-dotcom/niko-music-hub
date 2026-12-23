import Foundation

/// The tempo a Cubase or Ableton project is set to, read from the project file and never estimated.
///
/// `nil` when the project has more than one tempo, when the file is damaged or when it is laid out in a way
/// this reader does not know: a wrong tempo is worse than none.
public enum ProjectTempoReader {
    /// Two tempo events this close are one tempo: Cubase writes tiny corrections when it follows a recording.
    private static let sameTempo = 1.01
    private static let plausible = 20.0...400.0

    public static func tempo(at url: URL) -> Double? {
        let tempos: [Double]? = switch ProjectFileFormat(url: url) {
        case .cubase: cubaseTempos(at: url)
        case .abletonLive: abletonTempos(at: url)
        case nil: nil
        }
        guard let tempos, let lowest = tempos.min(), let highest = tempos.max(),
              plausible.contains(lowest), highest <= lowest * sameTempo else { return nil }
        return tempos[0]
    }

    // MARK: Cubase

    private static func cubaseTempos(at url: URL) -> [Double]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64 * 1024) else { return nil }
        return cubaseTempos(in: head)
    }

    /// The tempo track record near the start of every `.cpr`, big-endian:
    ///
    ///     "MTempoTrackEvent\0"  version u16  length u32  event count u32
    ///     per event:  seconds per quarter f32  time in seconds f64  position f64 (480 per quarter)  ramp u16
    ///     fixed tempo in BPM f32  fixed tempo is active u16
    ///
    /// Each event's time must follow from the events before it. A file in which it does not is not read.
    static func cubaseTempos(in head: Data) -> [Double]? {
        guard let name = head.range(of: Data("MTempoTrackEvent\0".utf8)) else { return nil }
        var record = BigEndianReader(head[name.upperBound...])
        guard record.integer(UInt16.self) != nil, record.integer(UInt32.self) != nil,
              let count = record.integer(UInt32.self), (1...2_500).contains(count) else { return nil }
        var tempos: [Double] = []
        var previous: (secondsPerQuarter: Double, time: Double, position: Double, ramp: UInt16)?
        for _ in 0..<count {
            guard let secondsPerQuarter = record.float(), secondsPerQuarter > 0,
                  let time = record.double(), let position = record.double(),
                  let ramp = record.integer(UInt16.self) else { return nil }
            let event = (secondsPerQuarter: Double(secondsPerQuarter), time: time, position: position, ramp: ramp)
            if let previous, previous.ramp == 0, ramp == 0 {
                let expected = previous.time + (position - previous.position) / 480 * previous.secondsPerQuarter
                guard abs(expected - time) < 0.05 else { return nil }
            }
            tempos.append(60 / event.secondsPerQuarter)
            previous = event
        }
        guard let fixedTempo = record.float(), let fixedIsActive = record.integer(UInt16.self) else { return nil }
        return fixedIsActive == 1 ? [Double(fixedTempo)] : tempos
    }
}

extension ProjectTempoReader {
    // MARK: Ableton

    /// The main track's tempo, or every value of its automation when the tempo is automated.
    static func abletonTempos(at url: URL) -> [Double]? {
        let delegate = AbletonTempoDelegate()
        guard AbletonSetReader.parse(url, delegate: delegate), let tempo = delegate.tempo else { return nil }
        guard let target = delegate.automationTarget, let automated = delegate.envelopes[target], automated.count > 1 else { return [tempo] }
        return automated
    }
}

/// Live 12 names the track `MainTrack`, older versions `MasterTrack`. Its envelopes come before its mixer.
private final class AbletonTempoDelegate: NSObject, XMLParserDelegate {
    private var elements: [String] = []
    private var mainTrackDepth: Int?
    private var envelopeTarget: String?
    private var envelopeValues: [Double] = []
    private(set) var tempo: Double?
    private(set) var automationTarget: String?
    private(set) var envelopes: [String: [Double]] = [:]

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String]) {
        if Task.isCancelled || elements.count >= 256 || (elements.isEmpty && name != "Ableton") { parser.abortParsing(); return }
        elements.append(name)
        if mainTrackDepth == nil, name == "MainTrack" || name == "MasterTrack" { mainTrackDepth = elements.count }
        guard mainTrackDepth != nil else { return }
        switch (elements.dropLast().last, name) {
        case ("Tempo", "Manual"): tempo = tempo ?? attributes["Value"].flatMap(Double.init)
        case ("Tempo", "AutomationTarget"): automationTarget = automationTarget ?? attributes["Id"]
        case ("EnvelopeTarget", "PointeeId"): envelopeTarget = attributes["Value"]
        case ("Events", "FloatEvent"): attributes["Value"].flatMap(Double.init).map { envelopeValues.append($0) }
        default: break
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "AutomationEnvelope" {
            if let envelopeTarget { envelopes[envelopeTarget] = envelopeValues }
            envelopeTarget = nil
            envelopeValues = []
        }
        if mainTrackDepth == elements.count { mainTrackDepth = nil }
        if !elements.isEmpty { elements.removeLast() }
    }
}
