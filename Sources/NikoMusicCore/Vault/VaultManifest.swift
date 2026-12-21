import Darwin
import Foundation

enum VaultArchiveContentPolicy {
    static let ignoredMetadataFileName = ".DS_Store"

    static func ignoresRegularFile(at url: URL) -> Bool {
        url.lastPathComponent == ignoredMetadataFileName
    }

    static func ignoresRegularFile(relativePath: String) -> Bool {
        relativePath.split(separator: "/", omittingEmptySubsequences: false).last
            == Substring(ignoredMetadataFileName)
    }
}

public struct VaultManifest: Codable, Equatable, Sendable, Identifiable {
    public enum EntryType: String, Codable, Sendable {
        case directory
        case regularFile
    }

    public struct Entry: Codable, Equatable, Sendable {
        public let relativePath: String
        public let type: EntryType
        public let byteCount: Int64
        public let modifiedAt: Date
        public let sha256: String?
        public let allocatedByteCount: Int64?
        public let extendedAttributeBytes: Int64?

        public init(
            relativePath: String,
            type: EntryType,
            byteCount: Int64,
            modifiedAt: Date,
            sha256: String?,
            allocatedByteCount: Int64? = nil,
            extendedAttributeBytes: Int64? = nil
        ) {
            self.relativePath = relativePath
            self.type = type
            self.byteCount = byteCount
            self.modifiedAt = modifiedAt
            self.sha256 = sha256
            self.allocatedByteCount = allocatedByteCount
            self.extendedAttributeBytes = extendedAttributeBytes
        }
    }

    public let id: UUID
    public let createdAt: Date
    public let entries: [Entry]
    public let rootAllocatedByteCount: Int64?
    public let rootExtendedAttributeBytes: Int64?
    public let archiveLayout: VaultArchiveLayout?

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        entries: [Entry],
        rootAllocatedByteCount: Int64? = nil,
        rootExtendedAttributeBytes: Int64? = nil,
        archiveLayout: VaultArchiveLayout? = nil
    ) {
        self.id = id
        self.createdAt = createdAt
        self.entries = entries.sorted { $0.relativePath < $1.relativePath }
        self.rootAllocatedByteCount = rootAllocatedByteCount
        self.rootExtendedAttributeBytes = rootExtendedAttributeBytes
        self.archiveLayout = archiveLayout
    }

    public var totalBytes: Int64 {
        (try? validatedTotalBytes()) ?? Int64.max
    }

    public func validatedTotalBytes() throws -> Int64 {
        var total: Int64 = 0
        for entry in entries {
            guard entry.byteCount >= 0 else { throw VaultManifestError.invalidSize }
            let (next, overflow) = total.addingReportingOverflow(entry.byteCount)
            guard !overflow else { throw VaultManifestError.invalidSize }
            total = next
        }
        return total
    }

    /// Validates that persisted manifest data is safe and complete enough to
    /// serve as immutable content evidence without consulting the filesystem.
    public func validatePersistedContentEnvelope() throws {
        _ = try validatedTotalBytes()

        var allocationEvidenceTotal: Int64 = 0
        func addAllocationEvidence(_ value: Int64?) throws {
            guard let value else { return }
            guard value >= 0 else { throw VaultManifestError.invalidSize }
            let (next, overflow) = allocationEvidenceTotal.addingReportingOverflow(value)
            guard !overflow else { throw VaultManifestError.invalidSize }
            allocationEvidenceTotal = next
        }

        try addAllocationEvidence(rootAllocatedByteCount)
        try addAllocationEvidence(rootExtendedAttributeBytes)

        var typesByPath: [String: EntryType] = [:]
        for entry in entries {
            let components = entry.relativePath.split(
                separator: "/",
                omittingEmptySubsequences: false
            ).map(String.init)
            guard !entry.relativePath.isEmpty,
                  !entry.relativePath.hasPrefix("/"),
                  !entry.relativePath.utf8.contains(0),
                  !components.isEmpty,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  components.joined(separator: "/") == entry.relativePath,
                  typesByPath.updateValue(entry.type, forKey: entry.relativePath) == nil else {
                throw VaultManifestError.invalidRelativePath(entry.relativePath)
            }

            try addAllocationEvidence(entry.allocatedByteCount)
            try addAllocationEvidence(entry.extendedAttributeBytes)

            switch entry.type {
            case .directory:
                guard entry.byteCount == 0, entry.sha256 == nil else {
                    throw VaultManifestError.mismatch
                }
            case .regularFile:
                guard entry.byteCount >= 0,
                      let digest = entry.sha256,
                      Self.isValidSHA256(digest) else {
                    throw VaultManifestError.mismatch
                }
            }
        }
        if archiveLayout != nil {
            try archiveStorageManifest.validatePersistedContentEnvelope()
        }

        // Every folder above an entry must be a directory entry. Walk up only
        // to the first folder met before: the folders above it were checked then.
        var checkedFolders: Set<Substring> = []
        for entry in entries {
            var folder = entry.relativePath[...]
            while let slash = folder.lastIndex(of: "/") {
                folder = folder[..<slash]
                guard checkedFolders.insert(folder).inserted else { break }
                guard typesByPath[String(folder)] == .directory else {
                    throw VaultManifestError.invalidRelativePath(entry.relativePath)
                }
            }
        }
    }

    private static func isValidSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        }
    }
}

public enum VaultManifestError: LocalizedError, Equatable, Sendable {
    case missingRoot
    case enumerationFailed(String)
    case unsupportedSymbolicLink(String)
    case unsupportedFileType(String)
    case invalidRelativePath(String)
    case invalidSize
    case mismatch

    public var errorDescription: String? {
        switch self {
        case .missingRoot:
            return "The project or archive folder is unavailable"
        case .enumerationFailed(let path):
            return "Could not read all files in \(path). Check folder availability and permissions"
        case .unsupportedSymbolicLink(let path):
            return "The project contains a link (symlink) instead of the real file: \(path). Replace it with the actual file"
        case .unsupportedFileType(let path):
            return "This item can’t be archived safely: \(path)"
        case .invalidRelativePath:
            return "A file path isn’t safe to copy"
        case .invalidSize:
            return "A file size isn’t safe to copy"
        case .mismatch:
            return "A file doesn’t match the verified copy. Check the project and the Vault copy before retrying"
        }
    }
}

/// Allocation-only evidence for legacy manifests whose immutable content
/// identity predates allocation/xattr capture. It deliberately contains no
/// hashes, logical sizes, timestamps, or replacement manifest identity.
public struct VaultProjectionSupplement: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let relativePath: String
        public let allocatedByteCount: Int64
        public let extendedAttributeBytes: Int64

        public init(
            relativePath: String,
            allocatedByteCount: Int64,
            extendedAttributeBytes: Int64
        ) {
            self.relativePath = relativePath
            self.allocatedByteCount = allocatedByteCount
            self.extendedAttributeBytes = extendedAttributeBytes
        }
    }

    public let rootAllocatedByteCount: Int64
    public let rootExtendedAttributeBytes: Int64
    public let entries: [Entry]

    public init(
        rootAllocatedByteCount: Int64,
        rootExtendedAttributeBytes: Int64,
        entries: [Entry]
    ) {
        self.rootAllocatedByteCount = rootAllocatedByteCount
        self.rootExtendedAttributeBytes = rootExtendedAttributeBytes
        self.entries = entries.sorted { $0.relativePath < $1.relativePath }
    }

    public func validate(against manifest: VaultManifest) throws {
        guard rootAllocatedByteCount >= 0, rootExtendedAttributeBytes >= 0 else {
            throw VaultProjectionSupplementError.invalidEvidence
        }
        let expectedPaths = manifest.entries.map(\.relativePath).sorted()
        guard entries.map(\.relativePath) == expectedPaths,
              Set(expectedPaths).count == expectedPaths.count,
              entries.allSatisfy({
                  $0.allocatedByteCount >= 0 && $0.extendedAttributeBytes >= 0
              }) else {
            throw VaultProjectionSupplementError.invalidEvidence
        }
    }
}

public enum VaultProjectionSupplementError: Error, Equatable, Sendable {
    case invalidEvidence
    case identityMismatch
    case conflict
}

public struct VaultProjectionSupplementBuilder: Sendable {
    private let manifestBuilder: VaultManifestBuilder
    private let beforeObservedBuild: (@Sendable () throws -> Void)?

    public init(fileManager: FileManager = .default) {
        manifestBuilder = VaultManifestBuilder(fileManager: fileManager)
        beforeObservedBuild = nil
    }

    init(
        fileManager: FileManager = .default,
        beforeObservedBuild: @escaping @Sendable () throws -> Void
    ) {
        manifestBuilder = VaultManifestBuilder(fileManager: fileManager)
        self.beforeObservedBuild = beforeObservedBuild
    }

    public func build(
        at root: URL,
        verifiedAgainst manifest: VaultManifest
    ) throws -> VaultProjectionSupplement {
        try beforeObservedBuild?()
        let observed = try manifestBuilder.build(at: root)
        guard manifest.archiveStorageManifest.hasSameImmutableContent(as: observed) else {
            throw VaultProjectionSupplementError.identityMismatch
        }
        guard let rootAllocatedByteCount = observed.rootAllocatedByteCount,
              let rootExtendedAttributeBytes = observed.rootExtendedAttributeBytes else {
            throw VaultProjectionSupplementError.invalidEvidence
        }
        let observedByPath = Dictionary(uniqueKeysWithValues: observed.entries.map { ($0.relativePath, $0) })
        let supplement = VaultProjectionSupplement(
            rootAllocatedByteCount: rootAllocatedByteCount,
            rootExtendedAttributeBytes: rootExtendedAttributeBytes,
            entries: try manifest.entries.map { logicalEntry in
                guard let entry = observedByPath[manifest.archiveRelativePath(for: logicalEntry.relativePath)],
                      let allocatedByteCount = entry.allocatedByteCount,
                      let extendedAttributeBytes = entry.extendedAttributeBytes else {
                    throw VaultProjectionSupplementError.invalidEvidence
                }
                return .init(
                    relativePath: logicalEntry.relativePath,
                    allocatedByteCount: allocatedByteCount,
                    extendedAttributeBytes: extendedAttributeBytes
                )
            }
        )
        try supplement.validate(against: manifest)
        return supplement
    }
}

extension VaultManifest {
    /// Stable content identity deliberately excludes mutable filesystem metadata
    /// and allocation evidence. Manifest UUID plus this identity is the binding
    /// protected by the projection-supplement transaction.
    public func hasSameImmutableContent(as other: VaultManifest) -> Bool {
        guard entries.count == other.entries.count else { return false }
        return zip(entries, other.entries).allSatisfy { expected, observed in
            expected.relativePath == observed.relativePath
                && expected.type == observed.type
                && expected.byteCount == observed.byteCount
                && expected.sha256 == observed.sha256
        }
    }

    /// Whether two observations of the same live tree agree on everything the
    /// copy carries: paths, types, sizes, modification times, hashes and
    /// extended attributes, the root folder's included. Allocation is left out:
    /// APFS trims a file's preallocated blocks the first time the file is
    /// cloned, so copying the source can change its allocated size without
    /// changing a byte. Directory modification times are left out too: Finder
    /// writing an ignored `.DS_Store` touches them without changing any
    /// archived content.
    func hasSameObservedContent(as other: VaultManifest) -> Bool {
        guard entries.count == other.entries.count,
              rootExtendedAttributeBytes == other.rootExtendedAttributeBytes else { return false }
        return zip(entries, other.entries).allSatisfy { before, after in
            before.relativePath == after.relativePath
                && before.type == after.type
                && before.byteCount == after.byteCount
                && (before.type == .directory || before.modifiedAt == after.modifiedAt)
                && before.sha256 == after.sha256
                && before.extendedAttributeBytes == after.extendedAttributeBytes
        }
    }
}

public struct VaultManifestBuilder: Sendable {
    typealias ContentHasher = @Sendable (URL) throws -> (byteCount: Int64, sha256: String)

    @SendableFileManager private var fileManager: FileManager
    /// Tests only: hashes one file after the other in place of `VaultContentHashPass`.
    private let contentHasher: ContentHasher?

    public init(fileManager: FileManager = .default) {
        _fileManager = SendableFileManager(fileManager)
        self.contentHasher = nil
    }

    init(
        fileManager: FileManager = .default,
        contentHasher: @escaping ContentHasher
    ) {
        _fileManager = SendableFileManager(fileManager)
        self.contentHasher = contentHasher
    }

    public func build(at root: URL, id: UUID = UUID(), createdAt: Date = Date()) throws -> VaultManifest {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw VaultManifestError.missingRoot
        }

        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
            .fileAllocatedSizeKey, .totalFileAllocatedSizeKey,
            .contentModificationDateKey,
        ]
        let rootMetadata = try metadata(at: root, keys: keys)
        let rootAllocatedByteCount = rootMetadata.allocatedByteCount
        let rootExtendedAttributeBytes = rootMetadata.extendedAttributeBytes
        var enumerationFailure: VaultManifestError?
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { url, error in
                enumerationFailure = .enumerationFailed("\(url.path): \(error.localizedDescription)")
                return false
            }
        ) else { throw VaultManifestError.missingRoot }

        // Completed at the end: a file's digest can still be running while the
        // next files are read.
        var entries: [() -> VaultManifest.Entry] = []
        let hashPass = VaultContentHashPass()
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let metadata = try metadata(at: url, keys: keys)
            let values = metadata.values
            let relativePath = try Self.relativePath(of: url, below: root)
            if values.isSymbolicLink == true {
                throw VaultManifestError.unsupportedSymbolicLink(relativePath)
            }
            if values.isRegularFile == true,
               VaultArchiveContentPolicy.ignoresRegularFile(at: url) {
                continue
            }
            let modifiedAt = values.contentModificationDate ?? .distantPast
            let allocatedByteCount = metadata.allocatedByteCount
            let extendedAttributeBytes = metadata.extendedAttributeBytes
            if values.isDirectory == true {
                entries.append { .init(
                    relativePath: relativePath,
                    type: .directory,
                    byteCount: 0,
                    modifiedAt: modifiedAt,
                    sha256: nil,
                    allocatedByteCount: allocatedByteCount,
                    extendedAttributeBytes: extendedAttributeBytes
                ) }
            } else if values.isRegularFile == true {
                let content = try readContent(of: url, in: hashPass)
                entries.append { .init(
                    relativePath: relativePath,
                    type: .regularFile,
                    byteCount: content.byteCount,
                    modifiedAt: modifiedAt,
                    sha256: content.sha256(),
                    allocatedByteCount: allocatedByteCount,
                    extendedAttributeBytes: extendedAttributeBytes
                ) }
            } else {
                throw VaultManifestError.unsupportedFileType(relativePath)
            }
        }
        if let enumerationFailure { throw enumerationFailure }
        return VaultManifest(
            id: id,
            createdAt: createdAt,
            entries: entries.map { $0() },
            rootAllocatedByteCount: rootAllocatedByteCount,
            rootExtendedAttributeBytes: rootExtendedAttributeBytes
        )
    }

    /// `requireUnchangedWhileHashing` re-takes the inventory after the last
    /// hash and fails when any entry was added, removed, replaced, resized or
    /// rewritten meanwhile. Hashing a large project takes seconds to minutes;
    /// callers that act destructively on a verified tree need that window closed.
    public func verify(
        _ manifest: VaultManifest,
        at root: URL,
        compareModificationTimes: Bool = false,
        requireUnchangedWhileHashing: Bool = false
    ) throws {
        let actual = try verificationInventory(at: root)
        let stampsBeforeHashing = requireUnchangedWhileHashing ? try Self.stabilityStamps(of: actual) : nil
        let expectedEntries = manifest.entries.sorted { $0.relativePath < $1.relativePath }
        let expectedStructure = try expectedEntries.map {
            try Self.verificationEntry($0, compareModificationTimes: compareModificationTimes)
        }
        let actualStructure = try actual.map {
            try Self.verificationEntry($0.entry, compareModificationTimes: compareModificationTimes)
        }
        guard expectedStructure == actualStructure else { throw VaultManifestError.mismatch }

        try verifyContents(of: actual, match: expectedEntries)
        if let stampsBeforeHashing {
            let stampsAfterHashing = try Self.stabilityStamps(of: verificationInventory(at: root))
            guard stampsAfterHashing == stampsBeforeHashing else { throw VaultManifestError.mismatch }
        }
    }

    /// Throws what hashing the files one by one in path order would throw: the
    /// first file that fails decides, also when a later file cannot be read
    /// while the digest of an earlier one is still running.
    private func verifyContents(
        of actual: [VerificationInventoryEntry],
        match expectedEntries: [VaultManifest.Entry]
    ) throws {
        let hashPass = VaultContentHashPass()
        var contents: [(expected: VaultManifest.Entry, actual: VaultContentHashPass.Content)] = []
        var checkedCount = 0
        func checkContents(waiting: Bool) throws {
            while checkedCount < contents.count {
                let (expected, actual) = contents[checkedCount]
                guard let sha256 = waiting ? actual.sha256() : actual.sha256IfHashed else { return }
                guard actual.byteCount == expected.byteCount, sha256 == expected.sha256 else {
                    throw VaultManifestError.mismatch
                }
                checkedCount += 1
            }
        }

        do {
            for (expectedEntry, actualEntry) in zip(expectedEntries, actual) where expectedEntry.type == .regularFile {
                try Task.checkCancellation()
                let content = try readContent(of: actualEntry.url, in: hashPass) { _ in
                    try checkContents(waiting: false)
                }
                contents.append((expectedEntry, content))
                try checkContents(waiting: false)
            }
        } catch {
            try checkContents(waiting: true)
            throw error
        }
        try checkContents(waiting: true)
    }

    private func readContent(
        of url: URL,
        in hashPass: VaultContentHashPass,
        afterChunk: (Int64) throws -> Void = { _ in }
    ) throws -> VaultContentHashPass.Content {
        guard let contentHasher else { return try hashPass.read(url, afterChunk: afterChunk) }
        let hashed = try contentHasher(url)
        return .init(byteCount: hashed.byteCount, sha256: hashed.sha256)
    }

    /// Archive paths may use an explicitly versioned representation. Original
    /// source and restored trees always use `verify`, preserving their names.
    public func verifyArchive(_ manifest: VaultManifest, at root: URL) throws {
        try manifest.validatePersistedContentEnvelope()
        try verify(manifest.archiveStorageManifest, at: root)
    }

    private static func verificationEntry(
        _ entry: VaultManifest.Entry,
        compareModificationTimes: Bool
    ) throws -> VaultManifest.Entry {
        try validateRelativePath(entry.relativePath)
        guard entry.byteCount >= 0 else { throw VaultManifestError.invalidSize }
        return .init(
            relativePath: entry.relativePath,
            type: entry.type,
            byteCount: entry.byteCount,
            modifiedAt: compareModificationTimes ? entry.modifiedAt : .distantPast,
            sha256: nil
        )
    }

    private struct VerificationInventoryEntry {
        let entry: VaultManifest.Entry
        let url: URL
    }

    /// What changes when a file is rewritten, replaced or swapped. Directory
    /// modification times are left out: Finder writing an ignored `.DS_Store`
    /// touches them without changing any archived content.
    private struct StabilityStamp: Equatable {
        let relativePath: String
        let type: VaultManifest.EntryType
        let device: UInt64
        let inode: UInt64
        let byteCount: Int64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    private static func stabilityStamps(of inventory: [VerificationInventoryEntry]) throws -> [StabilityStamp] {
        try inventory.map { item in
            var information = stat()
            let result = item.url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.lstat(path, &information)
            }
            guard result == 0 else { throw posixReadError(url: item.url) }
            let format = information.st_mode & mode_t(S_IFMT)
            let isDirectory = item.entry.type == .directory
            guard format == mode_t(isDirectory ? S_IFDIR : S_IFREG) else { throw VaultManifestError.mismatch }
            return StabilityStamp(
                relativePath: item.entry.relativePath,
                type: item.entry.type,
                device: UInt64(information.st_dev),
                inode: UInt64(information.st_ino),
                byteCount: isDirectory ? 0 : Int64(information.st_size),
                modifiedSeconds: isDirectory ? 0 : information.st_mtimespec.tv_sec,
                modifiedNanoseconds: isDirectory ? 0 : information.st_mtimespec.tv_nsec
            )
        }
    }

    private func verificationInventory(at root: URL) throws -> [VerificationInventoryEntry] {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw VaultManifestError.missingRoot
        }
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        var enumerationFailure: VaultManifestError?
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: { url, error in
                enumerationFailure = .enumerationFailed("\(url.path): \(error.localizedDescription)")
                return false
            }
        ) else { throw VaultManifestError.missingRoot }

        var inventory: [VerificationInventoryEntry] = []
        while let url = enumerator.nextObject() as? URL {
            try Task.checkCancellation()
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: keys)
            } catch {
                throw VaultManifestError.enumerationFailed("\(url.path): \(error.localizedDescription)")
            }
            let relativePath = try Self.relativePath(of: url, below: root)
            if values.isSymbolicLink == true {
                throw VaultManifestError.unsupportedSymbolicLink(relativePath)
            }
            if values.isRegularFile == true,
               VaultArchiveContentPolicy.ignoresRegularFile(at: url) {
                continue
            }
            let modifiedAt = values.contentModificationDate ?? .distantPast
            let entry: VaultManifest.Entry
            if values.isDirectory == true {
                entry = .init(
                    relativePath: relativePath,
                    type: .directory,
                    byteCount: 0,
                    modifiedAt: modifiedAt,
                    sha256: nil
                )
            } else if values.isRegularFile == true {
                guard let size = values.fileSize, size >= 0 else {
                    throw VaultManifestError.invalidSize
                }
                entry = .init(
                    relativePath: relativePath,
                    type: .regularFile,
                    byteCount: Int64(size),
                    modifiedAt: modifiedAt,
                    sha256: nil
                )
            } else {
                throw VaultManifestError.unsupportedFileType(relativePath)
            }
            inventory.append(.init(entry: entry, url: url))
        }
        if let enumerationFailure { throw enumerationFailure }
        return inventory.sorted { $0.entry.relativePath < $1.entry.relativePath }
    }

    /// One file on its own, hashed as a manifest pass hashes it. The injected
    /// hashers of the tests call it, and use `afterChunk` to cancel mid-file.
    static func hashRegularFile(
        at url: URL,
        afterChunk: (Int64) -> Void = { _ in }
    ) throws -> (byteCount: Int64, sha256: String) {
        let content = try VaultContentHashPass().read(url, afterChunk: afterChunk)
        return (content.byteCount, content.sha256())
    }

    /// The inventory already refused symlinks, but a file can be swapped for
    /// one before it is opened. Never follow it, and hash only a regular file.
    /// `O_NONBLOCK` keeps a swapped-in FIFO from blocking the open; it is
    /// cleared again once the descriptor is known to be a regular file.
    static func openForReading(_ url: URL) throws -> Int32 {
        let (descriptor, openErrno) = url.withUnsafeFileSystemRepresentation { path -> (Int32, Int32) in
            guard let path else { return (-1, EINVAL) }
            let descriptor = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            return (descriptor, descriptor >= 0 ? 0 : errno)
        }
        guard descriptor >= 0 else {
            if openErrno == ELOOP { throw VaultManifestError.unsupportedSymbolicLink(url.path) }
            throw Self.posixError(openErrno, url: url)
        }
        var information = stat()
        guard Darwin.fstat(descriptor, &information) == 0 else {
            let error = Self.posixReadError(url: url)
            Darwin.close(descriptor)
            throw error
        }
        guard (information.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            Darwin.close(descriptor)
            throw VaultManifestError.unsupportedFileType(url.path)
        }
        let flags = Darwin.fcntl(descriptor, F_GETFL)
        guard flags >= 0, Darwin.fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
            let error = Self.posixReadError(url: url)
            Darwin.close(descriptor)
            throw error
        }
        return descriptor
    }

    private static func posixReadError(url: URL) -> NSError {
        posixError(errno, url: url)
    }

    static func posixError(_ code: Int32, url: URL) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [NSFilePathErrorKey: url.path]
        )
    }

    private static func allocatedByteCount(_ values: URLResourceValues) throws -> Int64 {
        let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        guard allocated >= 0 else { throw VaultManifestError.invalidSize }
        return allocated
    }

    private func metadata(
        at url: URL,
        keys: Set<URLResourceKey>
    ) throws -> (
        values: URLResourceValues,
        allocatedByteCount: Int64,
        extendedAttributeBytes: Int64
    ) {
        do {
            let values = try url.resourceValues(forKeys: keys)
            return (
                values,
                try Self.allocatedByteCount(values),
                try Self.extendedAttributeBytes(at: url)
            )
        } catch VaultManifestError.invalidSize {
            throw VaultManifestError.invalidSize
        } catch {
            throw VaultManifestError.enumerationFailed(
                "\(url.path): \(error.localizedDescription)"
            )
        }
    }

    /// Never follows a symlink: the entry is refused as a link right after this,
    /// and reading through a dangling or unreadable link would turn that into
    /// an enumeration failure with the wrong advice.
    private static func extendedAttributeBytes(at url: URL) throws -> Int64 {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw VaultManifestError.enumerationFailed(url.path) }
            let nameBytes = listxattr(path, nil, 0, XATTR_NOFOLLOW)
            guard nameBytes >= 0 else { throw posixReadError(url: url) }
            guard nameBytes > 0 else { return 0 }
            var names = [CChar](repeating: 0, count: nameBytes)
            guard listxattr(path, &names, names.count, XATTR_NOFOLLOW) == nameBytes else {
                throw posixReadError(url: url)
            }
            var total = Int64(nameBytes)
            var offset = 0
            try names.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                while offset < nameBytes {
                    let name = base.advanced(by: offset)
                    let length = strlen(name)
                    guard length > 0 else { break }
                    let valueBytes = getxattr(path, name, nil, 0, 0, XATTR_NOFOLLOW)
                    guard valueBytes >= 0 else { throw posixReadError(url: url) }
                    let (nextTotal, overflow) = total.addingReportingOverflow(Int64(valueBytes))
                    guard !overflow else { throw VaultManifestError.invalidSize }
                    total = nextTotal
                    offset += length + 1
                }
            }
            return total
        }
    }

    private static func relativePath(of child: URL, below root: URL) throws -> String {
        let rootComponents = root.standardizedFileURL.pathComponents
        let childComponents = child.standardizedFileURL.pathComponents
        guard childComponents.count > rootComponents.count,
              Array(childComponents.prefix(rootComponents.count)) == rootComponents else {
            throw VaultManifestError.invalidRelativePath(child.path)
        }
        let components = childComponents.dropFirst(rootComponents.count)
        guard !components.contains("..") else { throw VaultManifestError.invalidRelativePath(child.path) }
        return components.joined(separator: "/")
    }

    private static func validateRelativePath(_ relativePath: String) throws {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw VaultManifestError.invalidRelativePath(relativePath)
        }
    }
}
