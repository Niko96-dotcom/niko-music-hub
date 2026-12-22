import Foundation

/// The DAW is derived from the file, so existing archive snapshots need no migration.
public enum ProjectFileFormat: String, CaseIterable, Sendable, Codable {
    case cubase = "cpr"
    case abletonLive = "als"

    public init?(url: URL) {
        self.init(rawValue: url.pathExtension.lowercased())
    }

    /// False only when `init(url:)` gives nil for a file URL of this path. Making a URL for each of 10,000 stored paths
    /// takes 70 ms; this looks at the last four bytes.
    static func mayName(path: String) -> Bool {
        let end = path.utf8.reversed().drop { $0 == UInt8(ascii: "/") }.prefix(4)
        let suffix = String(decoding: end.reversed(), as: UTF8.self).lowercased()
        return allCases.contains { suffix == ".\($0.rawValue)" }
    }

    public var displayName: String {
        switch self {
        case .cubase: "Cubase"
        case .abletonLive: "Ableton Live"
        }
    }

    public var fileLabel: String { rawValue.uppercased() }
}
