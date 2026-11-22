import NikoMusicHubKit
import Foundation

// The shared shell fakes (settings store, inbox store, job runner, file actions, diagnostics, process runner)
// live in HubTestSupport's `ShellTestDoubles.swift`; only AppCore-only helpers stay here.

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
