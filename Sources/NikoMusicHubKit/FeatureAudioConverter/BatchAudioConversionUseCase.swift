import Foundation
import NikoMusicCore

public typealias AudioConversionPipelineFactory = @Sendable (AppSettings) -> any AudioConverting
public typealias BatchAudioConversionProgressHandler = @Sendable (BatchAudioConversionUpdate) -> Void

/// Stored settings could not be read, so a run never starts on defaults.
public enum AudioConverterSettingsError: LocalizedError, Equatable, Sendable {
    case unreadable

    public var errorDescription: String? {
        switch self {
        case .unreadable:
            return AudioConverterCopy.settingsUnreadable
        }
    }
}

public struct BatchAudioConversionUseCase: Sendable {
    private let outputInboxStore: any OutputInboxStore
    private let converterFactory: AudioConversionPipelineFactory
    private let maximumConcurrentFiles: Int

    /// Four files at once measured 2.4 to 2.9 times as fast as one by one. Eight measured 3.8 times, but would take
    /// most cores of a small Mac from a DAW that plays meanwhile.
    public static let defaultMaximumConcurrentFiles = 4

    public init(
        outputInboxStore: any OutputInboxStore,
        maximumConcurrentFiles: Int = defaultMaximumConcurrentFiles,
        converterFactory: @escaping AudioConversionPipelineFactory
    ) {
        precondition(maximumConcurrentFiles > 0)
        self.outputInboxStore = outputInboxStore
        self.maximumConcurrentFiles = maximumConcurrentFiles
        self.converterFactory = converterFactory
    }

    /// Converts up to `maximumConcurrentFiles` files at once. The outcomes come back in input order; files can
    /// finish in another order.
    ///
    /// Explicit-snapshot entry point. The output destination, the converter
    /// factory, and every `ConversionRequest` in the run use this one snapshot, so a
    /// durable settings change that lands mid-run cannot silently re-target
    /// the remaining files. Callers holding durable truth at admission (the
    /// converter pane) pass it here.
    public func convert(
        files: [BatchAudioConversionFile],
        settings: AppSettings,
        stopController: StopAfterCurrentController,
        progress: BatchAudioConversionProgressHandler? = nil
    ) async throws -> [BatchAudioConversionOutcome] {
        guard !files.isEmpty else { return [] }

        let destination = ToolOutputDestination(settings: settings)
        try destination.validate(destination.folder)
        let converter = converterFactory(settings)
        let namer = OutputFileNamer()
        let startedAt = Date()
        var waiting = files.indices.map { (index: $0, nameKey: namer.collisionKey(for: files[$0].sourceURL)) }
        var outcomes = [BatchAudioConversionOutcome?](repeating: nil, count: files.count)
        var finishedCount = 0

        // This loop alone reports progress and writes to the inbox; the child tasks only convert.
        func finish(_ index: Int, _ status: BatchAudioConversionStatus, fileProgress: Double) {
            finishedCount += 1
            let outcome = BatchAudioConversionOutcome(
                file: files[index],
                status: status,
                fileProgress: fileProgress,
                overallProgress: Double(finishedCount) / Double(files.count)
            )
            outcomes[index] = outcome
            progress?(outcome.update)
        }

        await withTaskGroup(of: (index: Int, result: Result<ConversionResult, any Error>).self) { group in
            var nameKeysInFlight: [Int: String] = [:]
            while true {
                // A file that did not run: canceled with the run's Task, or skipped after "Stop After Current Files".
                if Task.isCancelled || stopController.isStopRequested {
                    let status: BatchAudioConversionStatus = Task.isCancelled ? .canceled : .skipped
                    for file in waiting { finish(file.index, status, fileProgress: 0) }
                    waiting = []
                }
                // In input order, except that a file waits while one with the same output name converts: the
                // earlier file gets the plain name and the later one the next free number, as one by one.
                while nameKeysInFlight.count < maximumConcurrentFiles,
                      let next = waiting.firstIndex(where: { !nameKeysInFlight.values.contains($0.nameKey) }) {
                    let (index, nameKey) = waiting.remove(at: next)
                    nameKeysInFlight[index] = nameKey
                    let file = files[index]
                    progress?(BatchAudioConversionUpdate(
                        fileID: file.id,
                        status: .converting,
                        fileProgress: 0,
                        overallProgress: Double(finishedCount) / Double(files.count)
                    ))
                    let request = ConversionRequest(
                        sourceURL: file.sourceURL,
                        outputDirectory: destination.folder,
                        preset: settings.audioPreset,
                        sourceType: file.sourceType
                    )
                    group.addTask {
                        do {
                            return (index, .success(try await converter.convert(request)))
                        } catch {
                            return (index, .failure(Task.isCancelled ? CancellationError() : error))
                        }
                    }
                }

                guard let (index, result) = await group.next() else { break }
                nameKeysInFlight[index] = nil
                switch result {
                case let .success(converted):
                    let status: BatchAudioConversionStatus
                    do {
                        // The inbox sorts by date, so the files of a run keep their input order there.
                        try addOutputInboxItem(
                            for: files[index],
                            result: converted,
                            createdAt: startedAt.addingTimeInterval(Double(index) / 1000)
                        )
                        status = .verified(converted)
                    } catch {
                        status = .verifiedWithHandoffWarning(converted, message: handoffFailureMessage(for: error))
                    }
                    finish(index, status, fileProgress: 1)
                case let .failure(error) where error is CancellationError:
                    // Converters remove their temp output on cancellation, so nothing reaches the inbox.
                    finish(index, .canceled, fileProgress: 0)
                case let .failure(error):
                    finish(
                        index,
                        .failed(message: error.localizedDescription, category: failureCategory(for: error)),
                        fileProgress: 1
                    )
                }
            }
        }

        return outcomes.compactMap { $0 }
    }

    private func addOutputInboxItem(
        for file: BatchAudioConversionFile,
        result: ConversionResult,
        createdAt: Date
    ) throws {
        let item = OutputInboxItem(
            fileURL: result.outputURL,
            sourceToolID: .wavConverter,
            createdAt: createdAt,
            status: .available,
            metadata: [
                "sourceFile": file.sourceURL.path,
                "sampleRate": "\(result.spec.sampleRate)",
                "bitDepth": "\(result.spec.bitDepth)",
                "channels": "\(result.spec.channelCount)",
                "converter": result.converterPath.displayName,
                "sourceType": file.sourceType.rawValue
            ]
        )
        try outputInboxStore.addItem(item)
    }

    /// Semantic category from the thrown error case, never from message text.
    private func failureCategory(for error: Error) -> AudioConversionFailureCategory? {
        (error as? AudioConversionError)?.failureCategory
    }

    private func handoffFailureMessage(for error: Error) -> String {
        "Verified WAV ready, but Output Inbox could not save the handoff. \(error.localizedDescription)"
    }
}

/// `@unchecked`: `stopRequested` is read and written only under `lock`.
public final class StopAfterCurrentController: @unchecked Sendable {
    private let lock = NSLock()
    private var stopRequested = false

    public init() {}

    public var isStopRequested: Bool {
        lock.withLock { stopRequested }
    }

    public func requestStopAfterCurrent() {
        lock.withLock {
            stopRequested = true
        }
    }
}

public struct BatchAudioConversionFile: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var sourceURL: URL
    public var sourceType: SupportedAudioFileType

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        sourceType: SupportedAudioFileType
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.sourceType = sourceType
    }
}

public enum BatchAudioConversionStatus: Equatable, Sendable {
    case converting
    case verified(ConversionResult)
    case verifiedWithHandoffWarning(ConversionResult, message: String)
    case failed(message: String, category: AudioConversionFailureCategory?)
    case skipped
    case canceled
}

public struct BatchAudioConversionUpdate: Equatable, Sendable {
    public var fileID: UUID
    public var status: BatchAudioConversionStatus
    public var fileProgress: Double
    public var overallProgress: Double
}

public struct BatchAudioConversionOutcome: Equatable, Sendable {
    public var file: BatchAudioConversionFile
    public var status: BatchAudioConversionStatus
    public var fileProgress: Double
    public var overallProgress: Double

    public var update: BatchAudioConversionUpdate {
        BatchAudioConversionUpdate(
            fileID: file.id,
            status: status,
            fileProgress: fileProgress,
            overallProgress: overallProgress
        )
    }
}

public extension AudioConverterPath {
    var displayName: String {
        switch self {
        case .native:
            return "Native"
        case .ffmpeg:
            return "FFmpeg"
        }
    }
}
