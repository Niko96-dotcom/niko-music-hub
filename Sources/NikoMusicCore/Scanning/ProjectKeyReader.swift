import Foundation

/// The scale a person set in the key editor of a Cubase project.
///
/// It is a hint, not a fact: a project made from a template keeps the template's scale, and many people set
/// C major for a song in A minor, because the notes are the same. `nil` for a project without a set scale,
/// for scales other than major and minor, and for Ableton Live sets, which nearly always hold the default.
enum ProjectKeyReader {
    private static let rootName = Data("ScaleHelper Root Key\0".utf8)
    private static let scaleName = Data("ScaleHelper Scale Type\0".utf8)
    /// Name, version and value of both settings, which are stored one after the other.
    private static let recordLength = 21 + 10 + 4 + 23 + 10
    private static let chunkLength = 4 << 20

    static func key(at url: URL) -> MusicalKey? {
        guard ProjectFileFormat(url: url) == .cubase, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // The record sits near the end of a file that can be hundreds of megabytes long.
        var tail = Data()
        // The handle autoreleases every chunk: without a pool the whole file stays in memory until the task ends.
        while !Task.isCancelled, let chunk = autoreleasepool(invoking: { try? handle.read(upToCount: chunkLength) }), !chunk.isEmpty {
            let window = tail + chunk
            if let name = window.range(of: rootName) {
                if window.count - name.lowerBound >= recordLength { return key(in: window[name.lowerBound...]) }
                tail = Data(window[name.lowerBound...])
            } else {
                tail = Data(window.suffix(recordLength))
            }
        }
        return nil
    }

    /// Big-endian, at the start of `record`:
    ///
    ///     "ScaleHelper Root Key\0"    version u16  semitones above C i64
    ///     name length u32
    ///     "ScaleHelper Scale Type\0"  version u16  scale i64 (0 major, 1 minor, 29 none)
    static func key(in record: Data) -> MusicalKey? {
        var root = BigEndianReader(record.dropFirst(rootName.count))
        guard record.starts(with: rootName), root.integer(UInt16.self) != nil,
              let tonic = root.integer(Int64.self), (0..<12).contains(tonic),
              root.integer(UInt32.self) == UInt32(scaleName.count) else { return nil }
        let rest = record.dropFirst(rootName.count + 14)
        var scale = BigEndianReader(rest.dropFirst(scaleName.count))
        guard rest.starts(with: scaleName), scale.integer(UInt16.self) != nil,
              let mode = scale.integer(Int64.self).flatMap({ MusicalKey.Mode(rawValue: Int($0)) }) else { return nil }
        return MusicalKey(tonic: Int(tonic), mode: mode)
    }
}
