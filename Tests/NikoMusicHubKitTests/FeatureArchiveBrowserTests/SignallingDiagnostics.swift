import NikoMusicHubKit
import CoreTestSupport
import Foundation
import os

/// Records diagnostic lines like `CapturingDiagnostics` and signals each one, so a test can
/// wait for the line the code under test logs at the moment it matters (a rescan that
/// finished or was discarded) instead of polling `lines`.
final class SignallingDiagnostics: Diagnostics {
    private let recorded = OSAllocatedUnfairLock(initialState: [String]())
    private let logged = TestEvent()

    var lines: [String] { recorded.withLock { $0 } }

    func log(_ level: DiagnosticLevel, _ message: String) {
        recorded.withLock { $0.append(message) }
        logged.signal()
    }

    /// Returns once `times` logged lines match, counting the lines logged before the call.
    func waitForLine(
        _ what: String,
        times: Int = 1,
        timeout: TimeInterval = eventWaitTimeout,
        file: StaticString = #filePath,
        line: UInt = #line,
        where matches: @escaping @Sendable (String) -> Bool
    ) async throws {
        while true {
            // Count first: a line logged after this read still ends the wait below.
            let seen = logged.count
            if lines.filter(matches).count >= times { return }
            try await logged.wait(what, times: seen + 1, timeout: timeout, file: file, line: line)
        }
    }
}
