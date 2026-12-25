import Foundation
import zlib

/// Read-only, bounded reading of Live's gzip-compressed XML.
/// Unsupported or damaged sets still remain browsable and openable in Live.
enum AbletonSetReader {
    static let maximumBytes = 64 * 1024 * 1024

    /// Runs the set through `delegate`. `false` when the set is damaged, unsafe or larger than `maximumBytes` unpacked.
    static func parse(_ url: URL, maximumBytes: Int = maximumBytes, delegate: any XMLParserDelegate) -> Bool {
        guard let file = gzopen(url.path, "rb") else { return false }
        defer { gzclose(file) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            guard !Task.isCancelled else { return false }
            let count = gzread(file, &chunk, UInt32(chunk.count))
            guard count >= 0 else { return false }
            if count == 0 { break }
            guard data.count <= maximumBytes - Int(count) else { return false }
            data.append(contentsOf: chunk.prefix(Int(count)))
        }
        var error: Int32 = Z_OK
        _ = gzerror(file, &error)
        guard error == Z_OK || error == Z_STREAM_END else { return false }
        // Live sets do not need DTDs. Reject them rather than expanding entities.
        guard data.range(of: Data("<!DOCTYPE".utf8)) == nil,
              data.range(of: Data("<!ENTITY".utf8)) == nil else { return false }
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        return parser.parse()
    }
}

/// Walks a Live set and hands the elements named in `sections`, with everything inside them, to `section`.
///
/// Swift copies the attributes of an element into a dictionary for a delegate that uses them, which was half the
/// cost of reading a set of 300,000 elements. This delegate never touches them; `section` sees only its own part.
final class AbletonSectionFinder: NSObject, XMLParserDelegate {
    /// Reads one section at a time. `elements` holds the open elements from the section's own down to the current one.
    class Section: NSObject, XMLParserDelegate {
        fileprivate weak var finder: AbletonSectionFinder?
        fileprivate(set) var elements: [String] = []

        func start(_ name: String, attributes: [String: String]) {}
        func end(_ name: String) {}

        final func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                          attributes: [String: String]) {
            guard let finder, finder.enter(parser) else { return }
            elements.append(name)
            start(name, attributes: attributes)
        }

        final func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            end(name)
            elements.removeLast()
            finder?.depth -= 1
            if elements.isEmpty { parser.delegate = finder }
        }
    }

    private static let maximumDepth = 256
    private let sections: Set<String>
    private let section: Section
    private var depth = 0
    private(set) var isAbleton = false

    init(_ sections: Set<String>, section: Section) {
        self.sections = sections
        self.section = section
        super.init()
        section.finder = self
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes _: [String: String]) {
        if depth == 0 { isAbleton = name == "Ableton" }
        guard isAbleton else { parser.abortParsing(); return }
        guard enter(parser), sections.contains(name) else { return }
        section.elements = [name]
        parser.delegate = section
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        depth -= 1
    }

    /// `false` stops the parser: the task was cancelled or the set is nested too deeply.
    private func enter(_ parser: XMLParser) -> Bool {
        guard !Task.isCancelled, depth < Self.maximumDepth else { parser.abortParsing(); return false }
        depth += 1
        return true
    }
}

/// The plug-in names of a Live set.
enum AbletonPluginSummaryReader {
    static func pluginNames(at url: URL, maximumBytes: Int = AbletonSetReader.maximumBytes) -> [String]? {
        let plugins = PluginNames()
        let finder = AbletonSectionFinder(["VstPluginInfo", "Vst3PluginInfo", "AuPluginInfo"], section: plugins)
        guard AbletonSetReader.parse(url, maximumBytes: maximumBytes, delegate: finder) else { return nil }
        return plugins.names.sorted()
    }
}

private final class PluginNames: AbletonSectionFinder.Section {
    private(set) var names: Set<String> = []

    override func start(_ element: String, attributes: [String: String]) {
        guard element == "PlugName" || element == "Name" || element == "PluginName", let rawName = attributes["Value"] else { return }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name.count <= 256 { names.insert(name) }
    }
}
