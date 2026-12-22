import AVFoundation
import Foundation

/// Reads metadata only; never decodes samples during an archive scan.
enum PreviewWAVDurationReader {
    /// `canonicalPath` is the file's resolved path, as `canonicalPath(of:)` returns it.
    static func shouldReadDuration(canonicalPath: String) -> Bool {
        !canonicalPath.contains("/Library/CloudStorage/")
    }

    static func canonicalPath(of fileURL: URL) -> String {
        fileURL.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func durationSeconds(for fileURL: URL) -> Double? {
        durationSeconds(for: fileURL, openedAs: nil)
    }

    /// `descriptor`, when given, is `fileURL` already opened by the caller (without following
    /// links, see `NoFollowPath`); a WAV header is read from it rather than from the path. Other
    /// formats read the same verified descriptor through `/dev/fd/<descriptor>`, which
    /// duplicates the open file instead of resolving `fileURL` again, so a pathname swapped
    /// for a link after the caller opened the file cannot redirect the read.
    ///
    /// Fully closed when a descriptor is given: there is no path fallback and therefore no
    /// residual open-then-check window. When `AVAudioFile(/dev/fd/<descriptor>)` fails, nil
    /// is returned (fail closed) and `fileURL` is never opened. A nil descriptor keeps the
    /// legacy direct path read. WAV never takes the `/dev/fd` path: its header is always
    /// read from the descriptor itself.
    static func durationSeconds(for fileURL: URL, openedAs descriptor: Int32?) -> Double? {
        if fileURL.pathExtension.lowercased() == "wav" {
            if let descriptor {
                return wavDuration(from: FileHandle(fileDescriptor: descriptor, closeOnDealloc: false))
            }
            guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
            defer { try? handle.close() }
            return wavDuration(from: handle)
        }
        if let descriptor {
            return nonWAVDuration(descriptor: descriptor)
        }
        guard let file = try? AVAudioFile(forReading: fileURL),
              file.length > 0, file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// A non-WAV duration from the caller's verified `descriptor` only. Fail closed:
    /// a `/dev/fd` read failure returns nil without ever opening the path.
    private static func nonWAVDuration(descriptor: Int32) -> Double? {
        guard let file = try? AVAudioFile(forReading: URL(fileURLWithPath: "/dev/fd/\(descriptor)")),
              file.length > 0, file.fileFormat.sampleRate > 0 else { return nil }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    /// Enough for the chunks a DAW writes before the audio (`JUNK`, a `bext` chunk of 602 bytes and more).
    private static let firstBlockSize = 4_096

    /// Most headers lie in the first block, so one read of it replaces a seek and a read per chunk. A header
    /// that needs a byte the block does not hold (long metadata, a short or failed read) is read chunk by chunk.
    private static func wavDuration(from handle: FileHandle) -> Double? {
        let fromFirstBlock = withUnsafeTemporaryAllocation(byteCount: firstBlockSize, alignment: 1) { block in
            let count = pread(handle.fileDescriptor, block.baseAddress, block.count, 0)
            return Result {
                try wavDuration { offset, length in
                    guard Int64(offset) + Int64(length) <= Int64(count) else { throw OutsideFirstBlock() }
                    return Data(block[Int(offset)..<Int(offset) + length])
                }
            }
        }
        if case .success(let duration) = fromFirstBlock { return duration }
        return wavDuration { offset, length in
            guard (try? handle.seek(toOffset: offset)) != nil else { return nil }
            return try? handle.read(upToCount: length)
        }
    }

    private struct OutsideFirstBlock: Error {}

    /// `read` returns the bytes at an offset, fewer or none when the file ends or cannot be read there.
    private static func wavDuration(read: (_ offset: UInt64, _ length: Int) throws -> Data?) rethrows -> Double? {
        guard let header = try read(0, 12), header.count == 12,
              String(data: header[0..<4], encoding: .ascii) == "RIFF",
              String(data: header[8..<12], encoding: .ascii) == "WAVE" else { return nil }
        let riffEnd = UInt64(uint32(header, at: 4)) + 8
        var offset: UInt64 = 12
        var bytesPerSecond: UInt32?
        var dataSize: UInt32?
        // DAW WAVs can contain JUNK, bext, LIST and extended fmt chunks. Seek
        // past their payloads, including RIFF's odd-byte padding, with a bound
        // on work for malformed files. Never assume audio starts at byte 44.
        for _ in 0..<256 {
            guard offset + 8 <= riffEnd,
                  let chunk = try read(offset, 8), chunk.count == 8 else { return nil }
            let size = uint32(chunk, at: 4)
            guard offset + 8 + UInt64(size) <= riffEnd else { return nil }
            let tag = String(data: chunk[0..<4], encoding: .ascii)
            if tag == "fmt " {
                guard size >= 16, let format = try read(offset + 8, 16), format.count == 16 else { return nil }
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
