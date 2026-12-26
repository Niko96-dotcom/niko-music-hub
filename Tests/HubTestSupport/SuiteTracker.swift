import Foundation

/// Tracks fixture suites for cleanup without capturing the test case in
/// the injected Sendable factories.
package final class SuiteTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    package init() {}

    package var suites: [String] { lock.withLock { stored } }

    package func append(_ suite: String) {
        lock.withLock { stored.append(suite) }
    }
}
