import Foundation

public enum OutputInboxItemStatus: String, Codable, Sendable, CaseIterable {
    case pending
    case available
    case missing
    case failed
}

public struct OutputInboxItem: Identifiable, Equatable, Codable, Sendable {
    /// The stored ID of the tool that wrote a row, kept exactly as stored. It stays open on
    /// purpose: a row from a tool this build does not know (an older or newer build wrote it)
    /// still decodes, is listed and is written back unchanged, as in 1.9.1. Its synthesized
    /// encoding is 1.9.1's object `{"rawValue": "<id>"}`, so a 1.9.1 build still reads the file
    /// after a downgrade; decoding also accepts a bare string. Route and filter by `tool`.
    public struct SourceToolID: Hashable, Codable, Sendable {
        public let rawValue: String

        public init(_ tool: HubTool) {
            rawValue = tool.rawValue
        }

        public init(from decoder: any Decoder) throws {
            rawValue = try HubTool.storedRawValue(from: decoder)
        }
    }

    public let id: UUID
    public var fileURL: URL
    public var sourceToolID: SourceToolID
    public var createdAt: Date
    public var status: OutputInboxItemStatus
    public var metadata: [String: String]

    /// The tool that wrote the row; nil when this build does not know it.
    public var tool: HubTool? {
        HubTool(rawValue: sourceToolID.rawValue)
    }

    public init(
        id: UUID = UUID(),
        fileURL: URL,
        sourceToolID: HubTool,
        createdAt: Date = Date(),
        status: OutputInboxItemStatus = .pending,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.fileURL = fileURL
        self.sourceToolID = SourceToolID(sourceToolID)
        self.createdAt = createdAt
        self.status = status
        self.metadata = metadata
    }
}
