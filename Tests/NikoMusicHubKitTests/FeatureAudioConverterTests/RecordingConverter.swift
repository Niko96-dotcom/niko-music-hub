import FeatureAudioConverter
import Foundation

/// Records each request, then answers it with `handler` or with one fixed result.
/// The one converter fake the converter tests share.
final class RecordingConverter: AudioConverting, @unchecked Sendable {
    /// `storedRequests` is read and written only under `lock`.
    private let lock = NSLock()
    private let handler: @Sendable (ConversionRequest) async throws -> ConversionResult
    private var storedRequests: [ConversionRequest] = []

    init(handler: @escaping @Sendable (ConversionRequest) async throws -> ConversionResult) {
        self.handler = handler
    }

    convenience init(result: Result<ConversionResult, any Error>) {
        self.init { _ in try result.get() }
    }

    var requests: [ConversionRequest] { lock.withLock { storedRequests } }
    var convertCallCount: Int { requests.count }

    func convert(_ request: ConversionRequest) async throws -> ConversionResult {
        lock.withLock { storedRequests.append(request) }
        return try await handler(request)
    }
}
