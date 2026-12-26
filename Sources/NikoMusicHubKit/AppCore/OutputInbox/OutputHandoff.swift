import Foundation

public enum OutputHandoff {
    private static let downloaderRevealExtensions: Set<String> = ["mp3", "m4a", "mp4", "wav", "webm"]
    private static let downloaderDragExtensions: Set<String> = ["mp3", "m4a", "mp4", "wav"]

    /// Returns true when the output can be opened in Finder as a ready handoff file.
    public static func isRevealable(
        _ item: OutputInboxItem,
        fileManager: FileManager = .default
    ) -> Bool {
        handoffURL(for: item, downloaderExtensions: downloaderRevealExtensions, fileManager: fileManager) != nil
    }

    /// Returns the verified file URL to expose through NSItemProvider.
    public static func dragFileURL(
        for item: OutputInboxItem,
        fileManager: FileManager = .default
    ) -> URL? {
        handoffURL(for: item, downloaderExtensions: downloaderDragExtensions, fileManager: fileManager)
    }

    /// Builds a drag provider that preserves the original filename in Finder.
    /// Uses a file URL object (not file DATA), so the drop keeps `lastPathComponent`.
    public static func dragItemProvider(for fileURL: URL) -> NSItemProvider {
        let provider = NSItemProvider(object: fileURL as NSURL)
        provider.suggestedName = fileURL.lastPathComponent
        return provider
    }

    private static func handoffURL(
        for item: OutputInboxItem,
        downloaderExtensions: Set<String>,
        fileManager: FileManager
    ) -> URL? {
        guard item.status == .available else { return nil }
        guard fileExists(at: item.fileURL, fileManager: fileManager) else { return nil }

        let ext = item.fileURL.pathExtension.lowercased()
        let isHandoffFormat = item.tool == .downloader ? downloaderExtensions.contains(ext) : ext == "wav"
        return isHandoffFormat ? item.fileURL : nil
    }

    private static func fileExists(
        at url: URL,
        fileManager: FileManager
    ) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = fileManager.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        )
        return exists && !isDirectory.boolValue
    }
}
