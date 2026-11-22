import AppCore
import CoreTestSupport
@testable import FeatureDownloader
import Foundation

final class FakeDownloadStallClock: DownloadStallClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    /// Signaled at each read: a stall check reads the clock once.
    let reads = TestEvent()

    init(start: Date) {
        current = start
    }

    var now: Date {
        defer { reads.signal() }
        return lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(seconds)
        }
    }
}

final class LockedStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func append(_ value: String) {
        lock.downloaderTestWithLock {
            storage.append(value)
        }
    }

    func values() -> [String] {
        lock.downloaderTestWithLock { storage }
    }
}

extension NSLock {
    func downloaderTestWithLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// Answers yt-dlp's `--simulate` title lookup with `title` and every other call (the version check) with a version.
struct SimulateTitleRunner: ExternalProcessRunning {
    var title = "Sample Title"

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        if request.arguments.contains("--simulate") {
            return ExternalProcessResult(exitCode: 0, standardOutput: title, standardError: "")
        }
        return ExternalProcessResult(exitCode: 0, standardOutput: "2026.08.19", standardError: "")
    }
}
