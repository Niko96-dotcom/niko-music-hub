import CryptoKit
import Darwin
import Foundation

/// The state of one song folder on disk, read without opening a file in it: name, type, inode, size, modification
/// time and change time of every entry below the folder, hidden ones included, and of the folder itself.
///
/// APFS sets the change time of a file on every write, rename, permission change and attribute change, and no call
/// sets it back. So two equal states of a folder on a local APFS volume mean that a scan reads the same names, times
/// and file contents. `RescanBaseline` builds on that.
///
/// The initializer returns nil where that conclusion does not hold or could not be checked: another file system, a
/// network or cloud folder, a symbolic link, a mount or a cloud placeholder below the folder, an entry that is
/// neither a file nor a folder, a listing error, or very deep nesting.
///
/// The walk starts at the verified song folder (`NoFollowPath.verifySongBase`) and opens every folder below it with
/// `openat(O_NOFOLLOW)`, so it never leaves the song. `getattrlistbulk` returns the attributes with the listing,
/// which makes it many times faster than one `lstat` per file.
struct SongFolderState: Equatable {
    let digest: Data
    /// The newest modification or change time in the folder, in seconds since 1970.
    let newestTime: Double
    /// A regular `notes.txt` lies directly in the folder (`SidecarNotesReader`).
    let hasSidecarNotes: Bool

    init?(folder: URL) {
        let path = folder.path
        guard case .opened(let base, let device, let inode) = NoFollowPath.verifySongBase(at: path) else { return nil }
        defer { close(base) }
        var info = stat()
        guard Self.isOnLocalAPFS(base), fstat(base, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        var walk = SongFolderWalk(device: device)
        walk.add(modified: info.st_mtimespec, changed: info.st_ctimespec)
        walk.bytes.add(info.st_ino)
        guard walk.addEntries(of: base, depth: 0) else { return nil }
        // As a scan does after its walk: the path must still name the folder that was read.
        var now = stat()
        guard lstat(path, &now) == 0, now.st_dev == device, now.st_ino == inode else { return nil }
        digest = walk.bytes.digest
        newestTime = walk.newestTime
        hasSidecarNotes = walk.hasSidecarNotes
    }

    private static func isOnLocalAPFS(_ descriptor: Int32) -> Bool {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0 else { return false }
        let fileSystem = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard fileSystem == "apfs" else { return false }
        // Files of a cloud drive are not opened for their duration, and their provider owns their times.
        var path = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        guard path.withUnsafeMutableBytes({ fcntl(descriptor, F_GETPATH, $0.baseAddress!) }) == 0 else { return false }
        return PreviewWAVDurationReader.shouldReadDuration(canonicalPath: String(decoding: path.prefix { $0 != 0 }, as: UTF8.self) + "/")
    }
}

private struct SongFolderWalk {
    let device: dev_t
    var bytes = FingerprintBytes()
    var newestTime = -Double.infinity
    var hasSidecarNotes = false
    private let buffer: Buffer

    /// Each level keeps one folder open. Real projects nest four or five levels.
    private static let maximumDepth = 24

    private final class Buffer {
        let raw = UnsafeMutableRawBufferPointer.allocate(byteCount: 64 * 1024, alignment: 8)
        deinit { raw.deallocate() }
    }

    init(device: dev_t) {
        self.device = device
        buffer = Buffer()
    }

    mutating func add(modified: timespec, changed: timespec) {
        for time in [modified, changed] {
            bytes.add(time.tv_sec)
            bytes.add(time.tv_nsec)
            newestTime = max(newestTime, Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
        }
    }

    /// Adds the listing of `folder`, then the listings of its subfolders in the same order. False: no statement.
    mutating func addEntries(of folder: Int32, depth: Int) -> Bool {
        guard depth < Self.maximumDepth else { return false }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | Entry.commonAttributes
        request.fileattr = Entry.fileAttributes
        var subfolders: [(name: [CChar], inode: UInt64)] = []
        while true {
            let count = getattrlistbulk(folder, &request, buffer.raw.baseAddress!, buffer.raw.count, UInt64(FSOPT_PACK_INVAL_ATTRS))
            guard count >= 0 else { return false }
            if count == 0 { break }
            var start = UnsafeRawPointer(buffer.raw.baseAddress!)
            for _ in 0..<count {
                guard let entry = Entry(at: start), entry.device == device, entry.flags & UInt32(SF_DATALESS) == 0 else { return false }
                bytes.add(entry.name)
                bytes.add(entry.type)
                bytes.add(entry.inode)
                bytes.add(entry.size)
                add(modified: entry.modified, changed: entry.changed)
                switch entry.type {
                case Entry.folderType:
                    subfolders.append((entry.name.map(CChar.init(bitPattern:)) + [0], entry.inode))
                case Entry.fileType:
                    // The volume may ignore case, and then so does the open of `notes.txt`.
                    if depth == 0, String(decoding: entry.name, as: UTF8.self).lowercased() == SidecarNotesReader.fileName {
                        hasSidecarNotes = true
                    }
                default:
                    return false
                }
                start += Int(entry.length)
            }
        }
        bytes.addEndOfList()
        for subfolder in subfolders {
            let descriptor = openat(folder, subfolder.name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_dev == device, info.st_ino == subfolder.inode,
                  addEntries(of: descriptor, depth: depth + 1) else { return false }
        }
        return true
    }

    /// One entry of a `getattrlistbulk` buffer. `FSOPT_PACK_INVAL_ATTRS` gives every entry the same layout.
    private struct Entry {
        static let commonAttributes = attrgroup_t(ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_DEVID)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_CHGTIME)
            | attrgroup_t(ATTR_CMN_FLAGS) | attrgroup_t(ATTR_CMN_FILEID)
        static let fileAttributes = attrgroup_t(ATTR_FILE_DATALENGTH)
        /// `VREG` and `VDIR` of `enum vtype`.
        static let fileType: UInt32 = 1
        static let folderType: UInt32 = 2

        let length: UInt32
        let name: UnsafeRawBufferPointer
        let device: dev_t
        let type: UInt32
        let modified: timespec
        let changed: timespec
        let flags: UInt32
        let inode: UInt64
        let size: Int64

        init?(at start: UnsafeRawPointer) {
            length = start.loadUnaligned(as: UInt32.self)
            let returned = start.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            let error = start.loadUnaligned(fromByteOffset: 24, as: UInt32.self)
            let required = Self.commonAttributes & ~attrgroup_t(ATTR_CMN_ERROR)
            guard error == 0, returned.commonattr & required == required else { return nil }
            let nameReference = start.loadUnaligned(fromByteOffset: 28, as: attrreference_t.self)
            guard nameReference.attr_length > 1 else { return nil }
            name = UnsafeRawBufferPointer(
                start: start + 28 + Int(nameReference.attr_dataoffset), count: Int(nameReference.attr_length) - 1
            )
            device = start.loadUnaligned(fromByteOffset: 36, as: dev_t.self)
            type = start.loadUnaligned(fromByteOffset: 40, as: UInt32.self)
            modified = start.loadUnaligned(fromByteOffset: 44, as: timespec.self)
            changed = start.loadUnaligned(fromByteOffset: 60, as: timespec.self)
            flags = start.loadUnaligned(fromByteOffset: 76, as: UInt32.self)
            inode = start.loadUnaligned(fromByteOffset: 80, as: UInt64.self)
            size = start.loadUnaligned(fromByteOffset: 88, as: Int64.self)
            guard type != Self.fileType || returned.fileattr & Self.fileAttributes != 0 else { return nil }
        }
    }
}

/// Values written one after the other so that no two different series give the same bytes: numbers have a fixed
/// width, and text and lists start with their length.
struct FingerprintBytes {
    private var bytes: [UInt8] = []

    var digest: Data { Data(SHA256.hash(data: bytes)) }

    mutating func add(_ value: some FixedWidthInteger) {
        withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
    }

    mutating func add(_ value: Double) { add(value.bitPattern) }

    mutating func add(_ value: UnsafeRawBufferPointer) {
        add(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func add(_ value: Data) { value.withUnsafeBytes { add($0) } }

    mutating func add(_ value: String) {
        var value = value
        value.withUTF8 { add(UnsafeRawBufferPointer($0)) }
    }

    /// Takes the place of a length, which is never this large.
    mutating func addEndOfList() { add(UInt32.max) }

    mutating func add<Value>(optional value: Value?, _ body: (inout Self, Value) -> Void) {
        add(UInt8(value == nil ? 0 : 1))
        if let value { body(&self, value) }
    }

    mutating func add<Value>(list values: [Value], _ body: (inout Self, Value) -> Void) {
        add(UInt32(values.count))
        for value in values { body(&self, value) }
    }
}
