import CryptoKit
import Darwin
import Foundation

/// Hashes the files of one manifest pass: the calling thread reads them, one
/// after the other in the order it is asked to, and other cores hash.
///
/// One reader, because a Vault can sit on a spinning disk, where several
/// readers at once are slower than one. SHA-256 cannot be split inside a file,
/// so the chunks of a file are hashed in order on that file's own serial queue,
/// while the reader goes on to the next chunk or the next file.
///
/// Cubase projects routinely contain multi-gigabyte audio, so memory is
/// bounded: the reader waits while `ChunkPool.limit` chunks hold bytes that are
/// not hashed yet. Work left over after a throw only hashes bytes that are
/// already in memory; it holds no file open.
struct VaultContentHashPass {
    /// The content of one file, read to its end. Its digest follows as soon as
    /// the last chunk is hashed.
    struct Content {
        let byteCount: Int64
        private let digest: FileDigest

        fileprivate init(byteCount: Int64, digest: FileDigest) {
            self.byteCount = byteCount
            self.digest = digest
        }

        /// A digest that is known already.
        init(byteCount: Int64, sha256: String) {
            self.init(byteCount: byteCount, digest: FileDigest(value: sha256))
        }

        var sha256IfHashed: String? { digest.valueIfFinished }

        /// Waits for the rest of this file's hashing.
        func sha256() -> String { digest.waitForValue() }
    }

    private let chunks = ChunkPool()
    /// Hashing runs at the reader's own priority.
    private let hashingQoS = DispatchQoS(
        qosClass: DispatchQoS.QoSClass(rawValue: qos_class_self()) ?? .default, relativePriority: 0
    )

    /// Each chunk checks for cancellation, so a stopped transfer does not read
    /// on to the end of a multi-gigabyte file. `afterChunk` receives the bytes
    /// read so far.
    func read(_ url: URL, afterChunk: (Int64) throws -> Void) throws -> Content {
        let descriptor = try VaultManifestBuilder.openForReading(url)
        defer { Darwin.close(descriptor) }

        let digest = FileDigest(hashingQoS: hashingQoS)
        var byteCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = chunks.take()
            let readCount = Darwin.read(descriptor, chunk.bytes.baseAddress, chunk.bytes.count)
            if readCount <= 0 {
                let readErrno = errno
                chunks.give(chunk)
                if readCount == 0 { break }
                if readErrno == EINTR { continue }
                throw VaultManifestBuilder.posixError(readErrno, url: url)
            }
            digest.append(chunk, byteCount: readCount, returningTo: chunks)
            let (nextByteCount, overflow) = byteCount.addingReportingOverflow(Int64(readCount))
            guard !overflow else { throw VaultManifestError.invalidSize }
            byteCount = nextByteCount
            try afterChunk(byteCount)
        }
        digest.finish()
        return Content(byteCount: byteCount, digest: digest)
    }
}

/// The running digest of one file.
///
/// `@unchecked`: the reader alone touches `hasher` until it queues a first
/// chunk; from then on only blocks on the serial `queue` do. `queue` itself is
/// used by the reading thread only, and `value` under `lock`.
private final class FileDigest: @unchecked Sendable {
    /// Handing a chunk to another core costs more than hashing one this small.
    private static let inlineByteCount = 65_536

    private let hashingQoS: DispatchQoS
    private var queue: DispatchQueue?
    private var hasher = SHA256()
    private let lock = NSLock()
    private var value: String?

    init(hashingQoS: DispatchQoS) {
        self.hashingQoS = hashingQoS
    }

    init(value: String) {
        self.hashingQoS = .unspecified
        self.value = value
    }

    func append(_ chunk: Chunk, byteCount: Int, returningTo chunks: ChunkPool) {
        if queue == nil, byteCount > Self.inlineByteCount {
            // Not on a global queue: that one starts no thread while every Swift concurrency thread is
            // blocked, and readers block those threads until this queue gives their chunks back.
            queue = DispatchQueue(label: "com.nikomusichub.vault-content-hash", qos: hashingQoS)
        }
        onQueueIfAny {
            self.hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: chunk.bytes[..<byteCount]))
            chunks.give(chunk)
        }
    }

    func finish() {
        onQueueIfAny {
            let hex = self.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            self.lock.withLock { self.value = hex }
        }
    }

    var valueIfFinished: String? { lock.withLock { value } }

    func waitForValue() -> String {
        queue?.sync {}
        guard let value = valueIfFinished else { preconditionFailure("A file digest was read before finish()") }
        return value
    }

    private func onQueueIfAny(_ work: @escaping @Sendable () -> Void) {
        if let queue { queue.async(execute: work) } else { work() }
    }
}

/// Read buffers, reused for the whole pass so that Foundation does not
/// accumulate autoreleased `NSData` on a long-lived Swift concurrency worker.
///
/// `@unchecked`: `free` and `allocated` are used only under `condition`.
private final class ChunkPool: @unchecked Sendable {
    /// 64 MiB in total.
    static let limit = 64

    private let condition = NSCondition()
    private var free: [Chunk] = []
    private var allocated = 0

    /// Waits while every chunk is in use. The hashing blocks that give them
    /// back never wait for anything themselves, and their queues always get a thread.
    func take() -> Chunk {
        condition.withLock {
            while free.isEmpty, allocated == Self.limit { condition.wait() }
            if let chunk = free.popLast() { return chunk }
            allocated += 1
            return Chunk()
        }
    }

    func give(_ chunk: Chunk) {
        condition.withLock { free.append(chunk) }
        condition.signal()
    }
}

/// `@unchecked`: one owner at a time, the reader or one hashing block; the
/// pool's lock and the queue hand it over.
private final class Chunk: @unchecked Sendable {
    let bytes = UnsafeMutableRawBufferPointer.allocate(byteCount: 1_048_576, alignment: 16_384)

    deinit { bytes.deallocate() }
}
