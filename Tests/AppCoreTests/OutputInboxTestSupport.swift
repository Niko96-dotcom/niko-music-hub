import AppCore
import CoreTestSupport
import XCTest

extension XCTestCase {
    /// Expects `.outputInboxDidChange` from the store at `storageURL` only.
    ///
    /// The whole suite shares one process and `NotificationCenter.default`. A store changed off
    /// the main thread posts later through `DispatchQueue.main.async`, so an earlier test's posts
    /// can still be queued when this test first spins the run loop. An expectation that matches
    /// any sender lets those stray posts fulfill it (or fulfill an inverted one).
    func expectOutputInboxChange(storageURL: URL) -> XCTestExpectation {
        let ownURL = storageURL.standardizedFileURL
        return expectation(forNotification: .outputInboxDidChange, object: nil) { notification in
            notification.outputInboxStorageURL == ownURL
        }
    }

    /// Counts the `.outputInboxDidChange` posts from the store at `storageURL` that `body`
    /// makes. A store called on the main thread posts before it returns, and one called off
    /// it queues its post on the main queue, which the drain at the end delivers; so a zero
    /// shows that no post came, with no time window.
    @MainActor
    func outputInboxChanges(storageURL: URL, during body: () throws -> Void) async rethrows -> Int {
        let ownURL = storageURL.standardizedFileURL
        let posts = TestEvent()
        let observer = NotificationCenter.default.addObserver(
            forName: .outputInboxDidChange,
            object: nil,
            queue: nil
        ) { notification in
            if notification.outputInboxStorageURL == ownURL { posts.signal() }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try body()
        await drainMainQueue()
        return posts.count
    }

    /// Delivers every `.outputInboxDidChange` post already queued on the main queue.
    ///
    /// Call it at the end of an async test whose stores changed off the main thread, so its posts
    /// reach the run loop now and not inside a later test. The main actor runs on the serial main
    /// queue, so this hop runs after every post enqueued before it.
    func drainQueuedOutputInboxPosts() async {
        await MainActor.run {}
    }
}
