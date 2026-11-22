import NikoMusicHubKit
import Foundation

/// Test double that simulates watcher startup failure.
package final class FailingArchiveRootWatcher: ArchiveRootWatching, Sendable {
    package init() {}

    package func setRoots(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> Bool {
        false
    }

    package func stop() {}
}
