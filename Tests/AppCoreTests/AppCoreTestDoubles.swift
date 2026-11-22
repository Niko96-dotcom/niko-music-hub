import AppCore
import CoreTestSupport
import Foundation

// Shared stand-ins for the AppCore tests: one parameterized copy of each fake that several test files kept inline.

/// Settings fixed at construction; it can refuse loads, saves and updates.
struct FixedSettingsStore: SettingsStore {
    enum Refusal: Error {
        case unreadable
        case unwritable
    }

    let settings: AppSettings
    var loadFails = false
    var saveFails = false

    init(_ settings: AppSettings = .default, loadFails: Bool = false, saveFails: Bool = false) {
        self.settings = settings
        self.loadFails = loadFails
        self.saveFails = saveFails
    }

    func loadSettings() throws -> AppSettings {
        if loadFails { throw Refusal.unreadable }
        return settings
    }

    func saveSettings(_ settings: AppSettings) throws {
        if saveFails { throw Refusal.unwritable }
    }

    func updateSettings(_ update: @Sendable (inout AppSettings) -> Void) throws {
        if saveFails { throw Refusal.unwritable }
    }
}

struct EmptyOutputInboxStore: OutputInboxStore {
    func listItems() throws -> [OutputInboxItem] { [] }
    func addItem(_ item: OutputInboxItem) throws {}
    func updateItem(_ item: OutputInboxItem) throws {}
    func refreshAvailability() throws {}
}

/// A job runner that lists nothing and runs nothing.
struct IdleJobRunner: JobRunning {
    func listJobs() -> [Job] { [] }
    func job(id: Job.ID) -> Job? { nil }
    func enqueue(
        title: String,
        sourceToolID: HubTool,
        activityVerb: String? = nil,
        cancelTarget: InAppJobCancelTarget? = nil,
        operation: @escaping @Sendable (JobProgress) async throws -> Void
    ) -> Job {
        Job(sourceToolID: sourceToolID, title: title)
    }
    func cancelJob(id: Job.ID) {}
}

/// Every panel is cancelled; reveal does nothing.
struct NoFileActions: FileActions {
    @MainActor func chooseOutputFolder() -> URL? { nil }
    @MainActor func chooseDirectory(prompt: String) -> URL? { nil }
    @MainActor func chooseExecutable(prompt: String) -> URL? { nil }
    @MainActor func chooseAudioFile(prompt: String) -> URL? { nil }
    @MainActor func revealInFinder(_ url: URL) {}
}

struct SilentDiagnostics: Diagnostics {
    func log(_ level: DiagnosticLevel, _ message: String) {}
}

/// Answers every run with one fixed result and records each request.
final class ScriptedProcessRunner: ExternalProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<ExternalProcessResult, any Error>
    private var recorded: [ExternalProcessRequest] = []

    /// Signalled after each run is recorded.
    let ran = TestEvent()

    init(_ result: Result<ExternalProcessResult, any Error>) {
        self.result = result
    }

    convenience init(output: String, exitCode: Int32 = 0, error: String = "") {
        self.init(.success(ExternalProcessResult(exitCode: exitCode, standardOutput: output, standardError: error)))
    }

    var requests: [ExternalProcessRequest] { lock.withLock { recorded } }
    var requestedPaths: [String] { requests.map(\.executableURL.path) }
    var count: Int { lock.withLock { recorded.count } }

    func run(_ request: ExternalProcessRequest) async throws -> ExternalProcessResult {
        lock.withLock { recorded.append(request) }
        ran.signal()
        return try result.get()
    }
}

/// Scratch files for the Output Inbox tests: each call makes a fresh folder under the temporary directory.
enum InboxScratch {
    static func directory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubTests")
            .appendingPathComponent(UUID().uuidString)
    }

    static func existingFile(named name: String) throws -> URL {
        let url = directory().appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: url)
        return url
    }

    static func store() -> JSONOutputInboxStore {
        JSONOutputInboxStore(storageURL: directory().appendingPathComponent("inbox.json"))
    }
}
