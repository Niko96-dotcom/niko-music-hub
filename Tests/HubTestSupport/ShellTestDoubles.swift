import NikoMusicHubKit
import Combine
import CoreTestSupport
import Foundation

// Shared stand-ins for the shell collaborators (`ToolContext.testing`): one parameterized copy of each fake
// that the AppCore and Feature test targets kept inline. A test whose double has its own behavior keeps it.

/// Settings fixed at construction: saves and updates are dropped. It can refuse loads, saves and updates.
package struct FixedSettingsStore: SettingsStore {
    package enum Refusal: Error {
        case unreadable
        case unwritable
    }

    package let settings: AppSettings
    package var loadFails = false
    package var saveFails = false

    package init(_ settings: AppSettings = .default, loadFails: Bool = false, saveFails: Bool = false) {
        self.settings = settings
        self.loadFails = loadFails
        self.saveFails = saveFails
    }

    package func loadSettings() throws -> AppSettings {
        if loadFails { throw Refusal.unreadable }
        return settings
    }

    package func saveSettings(_ settings: AppSettings) throws {
        if saveFails { throw Refusal.unwritable }
    }

    package func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        if saveFails { throw Refusal.unwritable }
    }
}

/// Settings held in memory: saves and updates are kept. With `publishesChanges` each write is also sent on
/// `settingsChanges`, as the real store does; without it the publisher never emits.
package final class InMemorySettingsStore: SettingsStore, @unchecked Sendable {
    /// `stored` is read and written only under `lock`.
    private let lock = NSLock()
    private var stored: AppSettings
    private let publishesChanges: Bool
    private let subject = PassthroughSubject<AppSettings, Never>()

    package init(_ settings: AppSettings = .default, publishesChanges: Bool = false) {
        self.stored = settings
        self.publishesChanges = publishesChanges
    }

    /// The stored settings; setting them publishes nothing.
    package var settings: AppSettings {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    package var settingsChanges: AnyPublisher<AppSettings, Never> {
        publishesChanges ? subject.eraseToAnyPublisher() : Empty(completeImmediately: false).eraseToAnyPublisher()
    }

    package func loadSettings() throws -> AppSettings { settings }

    package func saveSettings(_ settings: AppSettings) throws {
        self.settings = settings
        if publishesChanges { subject.send(settings) }
    }

    package func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        let updated = lock.withLock { () -> AppSettings in
            update(&stored)
            return stored
        }
        if publishesChanges { subject.send(updated) }
    }
}

/// The refusal `RecordingOutputInboxStore` throws when a test asks it to.
package enum OutputInboxTestError: LocalizedError {
    case forced

    package var errorDescription: String? { "forced inbox failure" }
}

/// Keeps every added row in memory. `addError` refuses every add; `refusingFirstAdds` refuses only that many
/// adds with `OutputInboxTestError.forced`. `updateItem` replaces a stored row with the same ID; refresh does
/// nothing.
package final class RecordingOutputInboxStore: OutputInboxStore, @unchecked Sendable {
    /// `stored` and `refusalsLeft` are read and written only under `lock`.
    private let lock = NSLock()
    private let addError: (any Error)?
    private var refusalsLeft: Int
    private var stored: [OutputInboxItem] = []
    /// Signalled after each stored row.
    package let added = TestEvent()

    package init(addError: (any Error)? = nil, refusingFirstAdds: Int = 0) {
        self.addError = addError
        self.refusalsLeft = refusingFirstAdds
    }

    package var items: [OutputInboxItem] { lock.withLock { stored } }

    package func listItems() throws -> [OutputInboxItem] { items }

    package func addItem(_ item: OutputInboxItem) throws {
        if let addError { throw addError }
        let refused = lock.withLock { () -> Bool in
            guard refusalsLeft > 0 else { return false }
            refusalsLeft -= 1
            return true
        }
        if refused { throw OutputInboxTestError.forced }
        lock.withLock { stored.append(item) }
        added.signal()
    }

    package func updateItem(_ item: OutputInboxItem) throws {
        lock.withLock {
            guard let index = stored.firstIndex(where: { $0.id == item.id }) else { return }
            stored[index] = item
        }
    }

    package func refreshAvailability() throws {}
}

/// Lists nothing and drops every row.
package struct EmptyOutputInboxStore: OutputInboxStore {
    package init() {}
    package func listItems() throws -> [OutputInboxItem] { [] }
    package func addItem(_ item: OutputInboxItem) throws {}
    package func updateItem(_ item: OutputInboxItem) throws {}
    package func refreshAvailability() throws {}
}

/// A job runner that lists nothing and runs nothing.
package struct IdleJobRunner: JobRunning {
    package init() {}
    package func listJobs() -> [Job] { [] }
    package func job(id: Job.ID) -> Job? { nil }
    package func enqueue(
        title: String,
        sourceToolID: HubTool,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        Job(sourceToolID: sourceToolID, title: title)
    }
    package func cancelJob(id: Job.ID) {}
}

/// Each panel answers with its fixed URL (`nil`: the person cancelled); reveal records the URL.
package final class TestFileActions: FileActions, @unchecked Sendable {
    private let outputFolder: URL?
    private let directory: URL?
    private let executable: URL?
    private let audioFile: URL?
    /// `revealed` is read and written only under `lock`.
    private let lock = NSLock()
    private var revealed: [URL] = []

    package init(outputFolder: URL? = nil, directory: URL? = nil, executable: URL? = nil, audioFile: URL? = nil) {
        self.outputFolder = outputFolder
        self.directory = directory
        self.executable = executable
        self.audioFile = audioFile
    }

    package var revealedURLs: [URL] { lock.withLock { revealed } }

    @MainActor package func chooseOutputFolder() -> URL? { outputFolder }
    @MainActor package func chooseDirectory(prompt: String) -> URL? { directory }
    @MainActor package func chooseExecutable(prompt: String) -> URL? { executable }
    @MainActor package func chooseAudioFile(prompt: String) -> URL? { audioFile }
    @MainActor package func revealInFinder(_ url: URL) { lock.withLock { revealed.append(url) } }
}

package struct SilentDiagnostics: Diagnostics {
    package init() {}
    package func log(_ level: DiagnosticLevel, _ message: String) {}
}

/// Records each request, then answers it with one fixed result or with `handler`.
package final class ScriptedProcessRunner: ExternalProcessRunning, @unchecked Sendable {
    /// `recorded` is read and written only under `lock`.
    private let lock = NSLock()
    private let respond: @Sendable (ExternalProcessRequest) async throws -> ExternalProcessResult
    private var recorded: [ExternalProcessRequest] = []

    /// Signalled after each run is recorded.
    package let ran = TestEvent()

    package init(handler: @escaping @Sendable (ExternalProcessRequest) async throws -> ExternalProcessResult) {
        self.respond = handler
    }

    package convenience init(_ result: Result<ExternalProcessResult, any Error>) {
        self.init { _ in try result.get() }
    }

    package convenience init(output: String, exitCode: Int32 = 0, error: String = "") {
        self.init(.success(ExternalProcessResult(exitCode: exitCode, standardOutput: output, standardError: error)))
    }

    package var requests: [ExternalProcessRequest] { lock.withLock { recorded } }
    package var requestedPaths: [String] { requests.map(\.executableURL.path) }
    package var count: Int { lock.withLock { recorded.count } }

    package func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { recorded.append(request) }
        ran.signal()
        return try await respond(request)
    }
}
