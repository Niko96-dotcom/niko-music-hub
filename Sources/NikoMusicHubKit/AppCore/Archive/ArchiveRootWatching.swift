import Foundation

/// A debounced archive-root filesystem change.
///
/// `fullRescanRequired` is intentionally distinct from a root-path change: it
/// means exact event paths were lost or exceeded the watcher budget, so an
/// incremental scan would be incomplete.
public enum ArchiveRootWatchEvent: Sendable, Equatable {
    case paths([URL])
    case fullRescanRequired
}

/// How a watcher took new roots: at once, or with a start that still runs off the caller's thread.
public enum ArchiveRootWatchStart: Sendable {
    /// `false` when the watcher could not start.
    case settled(Bool)
    /// The value is the same answer, once events arrive (or never will). A start that newer roots
    /// or `stop()` replaced answers `true`: it did not fail.
    case pending(Task<Bool, Never>)
}

public protocol ArchiveRootWatching: Sendable {
    /// Observe `roots`; call `onChange` on the main queue after debounced filesystem events.
    /// A `fullRescanRequired` event is a correctness fallback when the watcher
    /// cannot provide a complete bounded path batch.
    /// Returns `false` when the watcher could not start (for example FSEventStreamCreate failed).
    @discardableResult
    func setRoots(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> Bool
    /// `setRoots` for the main actor: it returns without waiting for the system. On return no event of
    /// the previous roots is delivered any more; a change to the new roots is an event only once the
    /// start has settled, so a scan that must miss nothing reads the folders after that.
    func startWatching(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> ArchiveRootWatchStart
    func stop()
}

extension ArchiveRootWatching {
    /// For a watcher whose `setRoots` does not block.
    public func startWatching(
        _ roots: [URL],
        onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void
    ) -> ArchiveRootWatchStart {
        .settled(setRoots(roots, onChange: onChange))
    }
}

/// Test double — no filesystem events.
public struct NoopArchiveRootWatcher: ArchiveRootWatching, Sendable {
    public init() {}

    public func setRoots(_ roots: [URL], onChange: @escaping @MainActor (ArchiveRootWatchEvent) -> Void) -> Bool { true }

    public func stop() {}
}
