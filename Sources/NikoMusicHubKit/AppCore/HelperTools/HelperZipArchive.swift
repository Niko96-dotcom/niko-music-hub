import Darwin
import Foundation

/// Unpacks a zip that holds a helper as a folder.
///
/// The names and types of all entries are checked before the first file is written, and this type writes the files
/// itself, so what was checked is what lands on disk. A helper folder holds only regular files and folders with
/// names below that folder. It checks no CRC: the caller has already compared the whole archive with a signed hash.
enum HelperZipArchive {
    /// Throws `HelperInstallError.untrustedRelease` for an entry that is a link or leaves `folder`, and
    /// `.extractFailed` for an archive it cannot read. `folder` must not hold any of the files yet.
    static func unpack(_ archive: URL, into folder: URL, displayName: String) throws {
        let reader = Reader(data: try Data(contentsOf: archive, options: .alwaysMapped), displayName: displayName)
        let entries = try reader.entries()
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for entry in entries {
            try Task.checkCancellation()
            let destination = entry.components.reduce(folder) { $0.appendingPathComponent($1) }
            if entry.isFolder {
                try files.createDirectory(at: destination, withIntermediateDirectories: true)
                continue
            }
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Two entries with one name (also "A" and "a") are refused, never merged.
            try reader.content(of: entry).write(to: destination, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: entry.isExecutable ? 0o755 : 0o644], ofItemAtPath: destination.path)
        }
    }
}

private extension HelperZipArchive {
    struct Entry {
        let components: [String]
        let isFolder: Bool
        let isExecutable: Bool
        let isDeflated: Bool
        let packedSize: Int
        let size: Int
        let headerOffset: Int
    }

    /// Reads the zip's directory at its end (PKWARE APPNOTE 4.3.12 and 4.3.16). Zip64, encrypted and multi-part
    /// archives and other compression methods count as unreadable.
    struct Reader {
        let data: Data
        let displayName: String

        private var unreadable: HelperInstallError { .extractFailed(displayName) }

        func entries() throws -> [Entry] {
            let end = try endRecordOffset()
            let count = try number(at: end + 10, bytes: 2)
            var offset = try number(at: end + 16, bytes: 4)
            let directoryEnd = offset + (try number(at: end + 12, bytes: 4))
            var entries: [Entry] = []
            for _ in 0..<count {
                guard try number(at: offset, bytes: 4) == 0x0201_4B50 else { throw unreadable }
                let nameLength = try number(at: offset + 28, bytes: 2)
                let extraLength = try number(at: offset + 30, bytes: 2) + number(at: offset + 32, bytes: 2)
                entries.append(try entry(at: offset, name: try bytes(at: offset + 46, count: nameLength)))
                offset += 46 + nameLength + extraLength
            }
            guard !entries.isEmpty, offset == directoryEnd else { throw unreadable }
            return entries
        }

        func content(of entry: Entry) throws -> Data {
            guard try number(at: entry.headerOffset, bytes: 4) == 0x0403_4B50 else { throw unreadable }
            let nameLength = try number(at: entry.headerOffset + 26, bytes: 2)
            let extraLength = try number(at: entry.headerOffset + 28, bytes: 2)
            let packed = try bytes(at: entry.headerOffset + 30 + nameLength + extraLength, count: entry.packedSize)
            if entry.size == 0 { return Data() }
            let content = entry.isDeflated
                ? (try? (packed as NSData).decompressed(using: .zlib)) as Data?
                : packed
            guard let content, content.count == entry.size else { throw unreadable }
            return content
        }

        private func entry(at offset: Int, name: Data) throws -> Entry {
            let flags = try number(at: offset + 8, bytes: 2)
            let method = try number(at: offset + 10, bytes: 2)
            let sizes = (try number(at: offset + 20, bytes: 4), try number(at: offset + 24, bytes: 4))
            let headerOffset = try number(at: offset + 42, bytes: 4)
            let zip64 = 0xFFFF_FFFF
            guard flags & 1 == 0, method == 0 || method == 8, sizes.0 != zip64, sizes.1 != zip64, headerOffset != zip64,
                  let name = String(data: name, encoding: .utf8)
            else { throw unreadable }

            let isFolder = name.hasSuffix("/")
            let components = (isFolder ? String(name.dropLast()) : name).components(separatedBy: "/")
            guard !name.contains("\0"), components.allSatisfy({ !["", ".", ".."].contains($0) }) else {
                throw HelperInstallError.untrustedRelease("\(displayName): the archive holds a file outside its folder")
            }
            // The upper half holds the Unix mode; an archive made without one leaves the type at 0.
            let mode = mode_t(truncatingIfNeeded: try number(at: offset + 38, bytes: 4) >> 16)
            guard [0, isFolder ? S_IFDIR : S_IFREG].contains(mode & S_IFMT) else {
                throw HelperInstallError.untrustedRelease("\(displayName): the archive holds a link or a special file")
            }
            return Entry(
                components: components,
                isFolder: isFolder,
                isExecutable: mode & 0o111 != 0,
                isDeflated: method == 8,
                packedSize: sizes.0,
                size: sizes.1,
                headerOffset: headerOffset
            )
        }

        /// The record that ends every zip: 22 bytes, then a comment of the length it states.
        private func endRecordOffset() throws -> Int {
            let last = data.count - 22
            for offset in stride(from: last, through: max(0, last - 0xFFFF), by: -1)
            where try number(at: offset, bytes: 4) == 0x0605_4B50 && number(at: offset + 20, bytes: 2) == last - offset {
                return offset
            }
            throw unreadable
        }

        /// A little-endian number.
        private func number(at offset: Int, bytes count: Int) throws -> Int {
            try bytes(at: offset, count: count).reversed().reduce(0) { $0 << 8 | Int($1) }
        }

        private func bytes(at offset: Int, count: Int) throws -> Data {
            guard offset >= 0, offset + count <= data.count else { throw unreadable }
            return data[(data.startIndex + offset)..<(data.startIndex + offset + count)]
        }
    }
}
