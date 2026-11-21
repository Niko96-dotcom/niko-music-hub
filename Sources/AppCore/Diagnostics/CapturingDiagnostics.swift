import Foundation

/// Records diagnostic lines for unit tests.
/// Intentionally capture-only: no stdout; this type backs in-process assertions via `lines`.
public final class CapturingDiagnostics: Diagnostics, @unchecked Sendable {
    /// `captured` is read and written only under `lock`.
    private let lock = NSLock()
    private var captured: [String] = []

    public var lines: [String] { lock.withLock { captured } }

    public init() {}

    public func log(_ level: DiagnosticLevel, _ message: String) {
        lock.withLock { captured.append(message) }
    }
}
