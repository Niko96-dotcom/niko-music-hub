import Foundation

/// Reads a song row's JSON exactly as this app writes it, without `JSONDecoder`.
///
/// A 10,000-song snapshot is about 100 MB of JSON, and `JSONDecoder` took nearly all the time of the launch load.
/// The rows come from one writer with sorted keys, no spaces and one spelling per value, so this reader walks the
/// keys in that order and builds the same values. It is not a second JSON parser: anything it does not expect (a
/// missing or unknown key, another order, a `\u` escape, an unusual date, damaged text) is `nil`, and the caller
/// decodes the row with `JSONDecoder`, which stays the only judge of unusual and damaged rows.
///
/// A new stored property of `Song`, `ProjectVersion` or `PreviewCandidate` needs its line here, at its place in the
/// key order. Without it every row takes the slow way; `StoredSongRowReaderTests` fails then.
struct StoredSongRowReader {
    private struct Unexpected: Error {}

    private let bytes: UnsafeBufferPointer<UInt8>
    private var position = 0
    private var unescaped: [UInt8] = []

    static func song(from row: Data) -> Song? {
        row.withUnsafeBytes { raw in
            var reader = StoredSongRowReader(bytes: raw.bindMemory(to: UInt8.self))
            guard let song = try? reader.song(), reader.position == reader.bytes.count else { return nil }
            return song
        }
    }

    private init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    // MARK: - Values, with their keys in stored order

    private mutating func song() throws -> Song {
        try expect("{")
        let aliases = try required("aliases") { try $0.strings() }
        let appNote = try optional("appNote") { try $0.string() }
        let boardPosition = try optional("boardPosition") { try $0.double() }
        let collaboratorIDs = try required("collaboratorIDs") { try $0.strings() }
        let collaboratorNames = try required("collaboratorNames") { try $0.strings() }
        let cprSelectionMode = try required("cprSelectionMode") { try $0.value(CPRSelectionMode.self) }
        let displayTitle = try required("displayTitle") { try $0.string() }
        let exactFileTimes = try optional("exactFileTimes") { try $0.array { try $0.double() } }
        let folderPath = try required("folderPath") { try $0.url() }
        let ignoredCPRVersionIDs = try required("ignoredCPRVersionIDs") { try $0.strings() }
        let ignoredPreviewCandidateIDs = try required("ignoredPreviewCandidateIDs") { try $0.strings() }
        let isIgnored = try required("isIgnored") { try $0.bool() }
        let latestCPR = try optional("latestCPR") { try $0.projectVersion() }
        let mainPreviewCandidateID = try optional("mainPreviewCandidateID") { try $0.string() }
        let manualMainCPRID = try optional("manualMainCPRID") { try $0.string() }
        let originalFolderName = try required("originalFolderName") { try $0.string() }
        let previewCandidates = try required("previewCandidates") { try $0.previewCandidates() }
        let previewSelectionMode = try required("previewSelectionMode") { try $0.value(PreviewSelectionMode.self) }
        let projectVersions = try required("projectVersions") { try $0.array { try $0.projectVersion() } }
        let scanWarnings = try required("scanWarnings") { try $0.strings() }
        let sidecarNotes = try optional("sidecarNotes") { try $0.string() }
        let virtualTitle = try optional("virtualTitle") { try $0.string() }
        let workflowStatus = try optional("workflowStatus") { try $0.value(ProjectWorkflowStatus.self) }
        try expect("}")
        let song = Song(
            folderPath: folderPath,
            originalFolderName: originalFolderName,
            displayTitle: displayTitle,
            projectVersions: projectVersions,
            previewCandidates: previewCandidates,
            scanWarnings: scanWarnings,
            sidecarNotes: sidecarNotes,
            mainPreviewCandidateID: mainPreviewCandidateID,
            latestCPR: latestCPR,
            virtualTitle: virtualTitle,
            aliases: aliases,
            appNote: appNote,
            previewSelectionMode: previewSelectionMode,
            ignoredPreviewCandidateIDs: ignoredPreviewCandidateIDs,
            collaboratorIDs: collaboratorIDs,
            collaboratorNames: collaboratorNames,
            workflowStatus: workflowStatus,
            boardPosition: boardPosition,
            isIgnored: isIgnored,
            cprSelectionMode: cprSelectionMode,
            manualMainCPRID: manualMainCPRID,
            ignoredCPRVersionIDs: ignoredCPRVersionIDs
        )
        return exactFileTimes.map { StoredSongRow(song: song, exactFileTimes: $0).song } ?? song
    }

    private mutating func projectVersion() throws -> ProjectVersion {
        try expect("{")
        let detectedVersionNumber = try optional("detectedVersionNumber") { try $0.integer() }
        let fileName = try required("fileName") { try $0.string() }
        let filePath = try required("filePath") { try $0.url() }
        let id = try required("id") { try $0.string() }
        let modifiedAt = try required("modifiedAt") { try $0.date() }
        try expect("}")
        return ProjectVersion(
            storedID: id,
            filePath: filePath,
            fileName: fileName,
            modifiedAt: modifiedAt,
            detectedVersionNumber: detectedVersionNumber
        )
    }

    private mutating func previewCandidates() throws -> [PreviewCandidate] {
        var candidates = try array { try $0.previewCandidate() }
        let reasons = ConfidenceReasonPool.shared.canonicalLists(candidates.map(\.confidenceReasons))
        for index in candidates.indices { candidates[index].confidenceReasons = reasons[index] }
        return candidates
    }

    private mutating func previewCandidate() throws -> PreviewCandidate {
        try expect("{")
        let confidenceReasons = try required("confidenceReasons") { try $0.strings() }
        let confidenceScore = try required("confidenceScore") { try $0.double() }
        let detectedRole = try required("detectedRole") { try $0.value(PreviewDetectedRole.self) }
        let detectedVersionNumber = try optional("detectedVersionNumber") { try $0.integer() }
        let durationSeconds = try optional("durationSeconds") { try $0.double() }
        let fileExtension = try required("fileExtension") { try $0.string() }
        let fileName = try required("fileName") { try $0.string() }
        let filePath = try required("filePath") { try $0.url() }
        let folderRole = try required("folderRole") { try $0.value(PreviewFolderRole.self) }
        let id = try required("id") { try $0.string() }
        let modifiedAt = try required("modifiedAt") { try $0.date() }
        let namedDeliveryModifiedAt = try optional("namedDeliveryModifiedAt") { try $0.date() }
        try expect("}")
        return PreviewCandidate(
            storedID: id,
            filePath: filePath,
            fileName: fileName,
            folderRole: folderRole,
            modifiedAt: modifiedAt,
            detectedRole: detectedRole,
            fileExtension: fileExtension,
            detectedVersionNumber: detectedVersionNumber,
            durationSeconds: durationSeconds,
            namedDeliveryModifiedAt: namedDeliveryModifiedAt,
            confidenceScore: confidenceScore,
            confidenceReasons: confidenceReasons
        )
    }

    // MARK: - Structure

    /// 0 past the end: no value and no separator starts with it, so a row that stops early is unexpected.
    private var next: UInt8 { position < bytes.count ? bytes[position] : 0 }

    private mutating func expect(_ character: Unicode.Scalar) throws {
        guard next == UInt8(ascii: character) else { throw Unexpected() }
        position += 1
    }

    private mutating func optional<T>(_ key: StaticString, _ value: (inout Self) throws -> T) throws -> T? {
        // Every key but the first of its object follows a comma.
        let isFirst = bytes[position - 1] == UInt8(ascii: "{")
        let start = isFirst ? position : position + 1
        let length = key.utf8CodeUnitCount
        guard isFirst || next == UInt8(ascii: ","), start + length + 3 <= bytes.count,
              bytes[start] == UInt8(ascii: "\""),
              memcmp(bytes.baseAddress! + start + 1, key.utf8Start, length) == 0,
              bytes[start + length + 1] == UInt8(ascii: "\""),
              bytes[start + length + 2] == UInt8(ascii: ":") else { return nil }
        position = start + length + 3
        return try value(&self)
    }

    private mutating func required<T>(_ key: StaticString, _ value: (inout Self) throws -> T) throws -> T {
        guard let value = try optional(key, value) else { throw Unexpected() }
        return value
    }

    private mutating func array<T>(_ element: (inout Self) throws -> T) throws -> [T] {
        try expect("[")
        var elements: [T] = []
        while next != UInt8(ascii: "]") {
            if !elements.isEmpty { try expect(",") }
            elements.append(try element(&self))
        }
        position += 1
        return elements
    }

    // MARK: - Single values

    private mutating func strings() throws -> [String] {
        try array { try $0.string() }
    }

    private mutating func string() throws -> String {
        try expect("\"")
        unescaped.removeAll(keepingCapacity: true)
        var start = position
        var seen: UInt8 = 0
        while true {
            let byte = next
            guard byte >= 0x20 else { throw Unexpected() }
            if byte == UInt8(ascii: "\"") { break }
            seen |= byte
            position += 1
            guard byte == UInt8(ascii: "\\") else { continue }
            unescaped.append(contentsOf: bytes[start..<(position - 1)])
            switch next {
            case UInt8(ascii: "/"), UInt8(ascii: "\""), UInt8(ascii: "\\"): unescaped.append(next)
            case UInt8(ascii: "n"): unescaped.append(0x0A)
            case UInt8(ascii: "r"): unescaped.append(0x0D)
            case UInt8(ascii: "t"): unescaped.append(0x09)
            case UInt8(ascii: "b"): unescaped.append(0x08)
            case UInt8(ascii: "f"): unescaped.append(0x0C)
            default: throw Unexpected()
            }
            position += 1
            start = position
        }
        let rest = bytes[start..<position]
        position += 1
        if unescaped.isEmpty { return try Self.text(rest, isASCII: seen < 0x80) }
        unescaped.append(contentsOf: rest)
        return try Self.text(unescaped, isASCII: seen < 0x80)
    }

    /// `String(decoding:)` repairs damaged UTF-8; a row with damaged text is for `JSONDecoder` to judge.
    private static func text(_ utf8: some Collection<UInt8>, isASCII: Bool) throws -> String {
        let text = String(decoding: utf8, as: UTF8.self)
        guard isASCII || text.utf8.elementsEqual(utf8) else { throw Unexpected() }
        return text
    }

    private mutating func url() throws -> URL {
        guard let url = URL(string: try string()) else { throw Unexpected() }
        return url
    }

    private mutating func value<T: RawRepresentable<String>>(_: T.Type) throws -> T {
        guard let value = T(rawValue: try string()) else { throw Unexpected() }
        return value
    }

    private mutating func date() throws -> Date {
        try expect("\"")
        guard position + 20 <= bytes.count,
              let date = FastISO8601.date(fromUTF8: .init(rebasing: bytes[position..<(position + 20)])) else {
            throw Unexpected()
        }
        position += 20
        try expect("\"")
        return date
    }

    private mutating func bool() throws -> Bool {
        let value = next == UInt8(ascii: "t")
        for character in (value ? "true" : "false").unicodeScalars { try expect(character) }
        return value
    }

    private mutating func integer() throws -> Int {
        let start = position
        try skipInteger()
        guard let value = Int(String(decoding: bytes[start..<position], as: UTF8.self)) else { throw Unexpected() }
        return value
    }

    private mutating func double() throws -> Double {
        let start = position
        try skipInteger()
        if next == UInt8(ascii: ".") {
            position += 1
            try skipDigits()
        }
        if next == UInt8(ascii: "e") || next == UInt8(ascii: "E") {
            position += 1
            if next == UInt8(ascii: "-") || next == UInt8(ascii: "+") { position += 1 }
            try skipDigits()
        }
        let text = String(decoding: bytes[start..<position], as: UTF8.self)
        // `JSONDecoder` refuses a number that is too large or too small for a `Double`; `Double` makes it infinite or 0.
        guard let value = Double(text), value.isFinite, value != 0 || text == "0" || text == "-0" else { throw Unexpected() }
        return value
    }

    /// An optional minus and digits without a leading zero, as JSON spells an integer.
    private mutating func skipInteger() throws {
        if next == UInt8(ascii: "-") { position += 1 }
        let start = position
        try skipDigits()
        guard position == start + 1 || bytes[start] != UInt8(ascii: "0") else { throw Unexpected() }
    }

    private mutating func skipDigits() throws {
        let start = position
        while (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(next) { position += 1 }
        guard position > start else { throw Unexpected() }
    }
}
