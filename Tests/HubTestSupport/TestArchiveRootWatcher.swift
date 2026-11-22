import NikoMusicHubKit
import Foundation

/// Test double that invokes the watcher callback with explicit changed paths.
package final class TestArchiveRootWatcher: ArchiveRootWatching, @unchecked Sendable {
    /// `onChange` is read and written only under `lock`.
    private let lock = NSLock()
    private var onChange: (@MainActor (ArchiveRootWatchEvent) -> Void)?

    package init() {}

    package func setRoots(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> Bool {
        lock.withLock { self.onChange = onChange }
        return true
    }

    package func stop() {
        lock.withLock { onChange = nil }
    }

    package func simulateFilesystemChange(paths: [URL]) {
        guard let onChange = lock.withLock({ onChange }) else { return }
        Task { @MainActor in
            onChange(.paths(paths))
        }
    }

    /// Simulates an FSEvents overflow/drop where an incremental update would
    /// be incomplete and the consumer must run a full scan.
    package func simulateFilesystemOverflow() {
        guard let onChange = lock.withLock({ onChange }) else { return }
        Task { @MainActor in
            onChange(.fullRescanRequired)
        }
    }
}
