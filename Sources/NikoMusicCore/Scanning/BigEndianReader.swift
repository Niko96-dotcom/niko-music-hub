import Foundation

/// Reads big-endian values one after the other; `nil` past the end.
struct BigEndianReader {
    private var bytes: Data.SubSequence

    init(_ bytes: Data.SubSequence) { self.bytes = bytes }

    mutating func integer<Value: FixedWidthInteger>(_: Value.Type) -> Value? {
        let size = MemoryLayout<Value>.size
        guard bytes.count >= size else { return nil }
        defer { bytes = bytes.dropFirst(size) }
        return bytes.prefix(size).reduce(0) { $0 << 8 | Value($1) }
    }

    mutating func float() -> Float? { integer(UInt32.self).map(Float.init(bitPattern:)) }
    mutating func double() -> Double? { integer(UInt64.self).map(Double.init(bitPattern:)) }
}
