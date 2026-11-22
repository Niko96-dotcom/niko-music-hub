import NikoMusicHubKit
import Foundation

/// Records diagnostic lines for unit tests.
/// Intentionally capture-only: no stdout; this type backs in-process assertions via `lines`.
package final class CapturingDiagnostics: Diagnostics, @unchecked Sendable {
    /// `captured` is read and written only under `lock`.
    private let lock = NSLock()
    private var captured: [String] = []

    package var lines: [String] { lock.withLock { captured } }

    package init() {}

    package func log(_ level: DiagnosticLevel, _ message: String) {
        lock.withLock { captured.append(message) }
    }
}
