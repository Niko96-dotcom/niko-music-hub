import Foundation

/// The app's built-in tools, in sidebar order: the Library tool, then the Production tools. The
/// Tools menu, the Dock menu, ⌘1…⌘9 and the sidebar's arrow keys follow this order (`allCases`).
/// Settings is not a tool: the sidebar footer and the Tools menu open the Settings window.
///
/// The raw value is stored (the shell's selection, Output Inbox rows) and typed (`-ui-tool`), so
/// it never changes.
public enum HubTool: String, CaseIterable, Identifiable, Sendable {
    case archiveBrowser = "archive-browser"
    case bpmTapper = "bpm-tapper"
    case wavConverter = "wav-converter"
    case audioRecorder = "audio-recorder"
    case downloader = "downloader"
    case stemSeparation = "stem-separation"

    /// Where a tool sits in the sidebar.
    public enum Section: Sendable {
        case library
        case production
    }

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .archiveBrowser: "Archive Browser"
        case .bpmTapper: "BPM Tapper"
        case .wavConverter: "WAV Converter"
        case .audioRecorder: "Audio Recorder"
        case .downloader: "Downloader"
        case .stemSeparation: "Stem Separation"
        }
    }

    public var systemImage: String {
        switch self {
        case .archiveBrowser: "music.note.list"
        case .bpmTapper: "metronome"
        case .wavConverter: "waveform"
        case .audioRecorder: "waveform.circle"
        case .downloader: "arrow.down.circle"
        case .stemSeparation: "slider.horizontal.below.rectangle"
        }
    }

    public var section: Section {
        self == .archiveBrowser ? .library : .production
    }

    /// The tool's pane keeps Esc: while it is selected, Esc cancels only this tool's own jobs, and
    /// does nothing when none runs (NMH-009, `InAppJobCancelRouting`). On a pane that does not, Esc
    /// cancels shell work. The archive keeps Esc for its own views (clear the selection, close the
    /// detail); its scan and Vault transfer are shell work that Esc cancels from other panes.
    public var handlesEscape: Bool {
        switch self {
        case .archiveBrowser, .wavConverter, .downloader, .stemSeparation: true
        case .bpmTapper, .audioRecorder: false
        }
    }

    /// The Tools menu's ⌘ digit, `"1"`…`"9"` in sidebar order.
    public var commandDigit: Character? {
        guard let index = Self.allCases.firstIndex(of: self), index < 9 else { return nil }
        return Character(String(index + 1))
    }

    /// The tool the shell opens at launch: `-ui-tool` / `NIKO_MUSIC_HUB_UI_TOOL` wins, then the
    /// stored selection. Anything else (nothing stored, the old "settings" row, a retired or unknown
    /// ID) opens the Archive Browser.
    public static func launchTool(storedRaw: String?, environment: [String: String]) -> HubTool {
        if let override = environment["NIKO_MUSIC_HUB_UI_TOOL"].flatMap(trimmedNonEmpty) {
            return HubTool(rawValue: override) ?? .archiveBrowser
        }
        return storedRaw.flatMap(trimmedNonEmpty).flatMap(HubTool.init(rawValue:)) ?? .archiveBrowser
    }

    private static func trimmedNonEmpty(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// In older builds a tool ID was a struct whose synthesized `Codable` wrote the object
/// `{"rawValue": "<id>"}` (Output Inbox rows). Decoding accepts that object and a bare string.
/// Encoding keeps the object, so an older build still reads a file this build wrote (downgrade).
/// An unknown ID is a `DecodingError`.
extension HubTool: Codable {
    private enum LegacyKey: String, CodingKey { case rawValue }

    public init(from decoder: any Decoder) throws {
        let raw = try Self.storedRawValue(from: decoder)
        guard let tool = HubTool(rawValue: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown tool \(raw)"))
        }
        self = tool
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: LegacyKey.self)
        try container.encode(rawValue, forKey: .rawValue)
    }

    /// The stored ID in either shape, whether this build knows it or not.
    public static func storedRawValue(from decoder: any Decoder) throws -> String {
        if let legacy = try? decoder.container(keyedBy: LegacyKey.self) {
            return try legacy.decode(String.self, forKey: .rawValue)
        }
        return try decoder.singleValueContainer().decode(String.self)
    }
}

/// The Tools menu, top to bottom: every tool in sidebar order with its ⌘ digit, then Settings,
/// which has no digit (⌘, is its own shortcut). `HubToolsCommands` builds the menu from this list.
public enum HubToolsMenuItem: Hashable, Sendable {
    case tool(HubTool)
    case settings

    public static let all: [HubToolsMenuItem] = HubTool.allCases.map(Self.tool) + [.settings]

    public var title: String {
        switch self {
        case .tool(let tool): tool.title
        case .settings: "Settings"
        }
    }

    public var commandDigit: Character? {
        switch self {
        case .tool(let tool): tool.commandDigit
        case .settings: nil
        }
    }
}
