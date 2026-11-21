import AppCore
import Foundation

public struct StemSeparationRequest: Equatable, Sendable {
    public let inputURL: URL
    /// The run's output folder and guard, from one settings read at start.
    public let destination: ToolOutputDestination
    public let preset: StemSeparationPreset
    public let title: String?

    public init(
        inputURL: URL,
        destination: ToolOutputDestination,
        preset: StemSeparationPreset,
        title: String? = nil
    ) {
        self.inputURL = inputURL
        self.destination = destination
        self.preset = preset
        self.title = title
    }
}

public struct StemSeparationBackendRequest: Equatable, Sendable {
    public let inputURL: URL
    public let outputFolderURL: URL
    public let preset: StemSeparationPreset

    public init(
        inputURL: URL,
        outputFolderURL: URL,
        preset: StemSeparationPreset
    ) {
        self.inputURL = inputURL
        self.outputFolderURL = outputFolderURL
        self.preset = preset
    }
}

public enum StemSeparationResult: Equatable, Sendable {
    case success(outputFolderURL: URL, stems: [StemOutput])
    case failed(message: String, reason: JobFailureReason? = nil)
    case canceled
}

public protocol StemSeparationBackend: Sendable {
    var supportedPresets: [StemSeparationPreset] { get }

    func separate(
        request: StemSeparationBackendRequest,
        onProgress: @escaping @Sendable (Double, String?) -> Void
    ) async -> StemSeparationResult

    func cancel()
}

public enum StemSeparationPreset: String, CaseIterable, Codable, Sendable, Identifiable {
    case fast4
    case best4
    case experimental6

    public static let defaultPreset: StemSeparationPreset = .best4

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fast4:
            return "Fast 4-stem"
        case .best4:
            return "Best 4-stem"
        case .experimental6:
            return "Experimental 6-stem"
        }
    }

    public var shortDescription: String {
        switch self {
        case .fast4:
            return "Fast separation into vocals, drums, bass, and other."
        case .best4:
            return "Fine-tuned 4-stem separation with higher-quality inference."
        case .experimental6:
            return "Experimental separation including guitar and piano."
        }
    }

    public var demucsModelID: String {
        switch self {
        case .fast4:
            return "htdemucs"
        case .best4:
            return "htdemucs_ft"
        case .experimental6:
            return "htdemucs_6s"
        }
    }

    public var demucsQualityArguments: [String] {
        switch self {
        case .fast4:
            return ["--overlap", "0.25"]
        case .best4:
            return ["--overlap", "0.50", "--shifts", "2"]
        case .experimental6:
            return ["--overlap", "0.35", "--shifts", "1"]
        }
    }

    public var expectedStemRoles: [StemRole] {
        switch self {
        case .fast4, .best4:
            return [.vocals, .drums, .bass, .other]
        case .experimental6:
            return [.vocals, .drums, .bass, .other, .guitar, .piano]
        }
    }
}

public enum StemRole: String, CaseIterable, Codable, Sendable, Identifiable {
    case vocals
    case drums
    case bass
    case other
    case guitar
    case piano

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .vocals: return "Vocals"
        case .drums: return "Drums"
        case .bass: return "Bass"
        case .other: return "Other"
        case .guitar: return "Guitar"
        case .piano: return "Piano"
        }
    }

    public var typicalFileNames: [String] {
        [rawValue, "\(rawValue)_1", "\(rawValue).stem"]
    }

    public static func role(for filename: String) -> StemRole? {
        let lowercased = filename.lowercased()
        for role in StemRole.allCases {
            for name in role.typicalFileNames {
                if lowercased.hasPrefix(name) {
                    return role
                }
            }
        }
        return nil
    }
}

public struct StemOutput: Equatable, Sendable, Identifiable {
    public let role: StemRole
    public let fileURL: URL

    public init(role: StemRole, fileURL: URL) {
        self.role = role
        self.fileURL = fileURL
    }

    public var id: String { role.rawValue }
}
