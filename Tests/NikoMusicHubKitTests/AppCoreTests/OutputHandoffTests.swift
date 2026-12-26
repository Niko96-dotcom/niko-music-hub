import NikoMusicHubKit
import os
import XCTest

final class OutputHandoffTests: XCTestCase {
    /// Which items the inbox can reveal, open and drag: an existing file of a kind its tool hands off, never a
    /// missing file, a failed item or a folder. `openable` is nil where the case does not check it.
    func testRevealOpenAndDragFollowTheFileAndItsTool() throws {
        enum Kind { case file, missing, directory }
        let cases: [(name: String, kind: Kind, tool: HubTool, status: OutputInboxItemStatus, revealable: Bool, dragReady: Bool)] = [
            ("loop.wav", .file, .wavConverter, .available, true, true),
            ("missing.wav", .missing, .wavConverter, .available, false, false),
            ("failed.wav", .file, .wavConverter, .failed, false, false),
            ("track.mp3", .file, .downloader, .available, true, true),
            ("downloaded.wav", .file, .downloader, .available, true, true),
            ("directory.wav", .directory, .downloader, .available, false, false),
            ("clip.webm", .file, .downloader, .available, true, false),
            ("source.m4a", .file, .wavConverter, .available, false, false),
        ]
        for testCase in cases {
            let fileURL: URL
            switch testCase.kind {
            case .file:
                fileURL = try InboxScratch.existingFile(named: testCase.name)
            case .missing:
                fileURL = InboxScratch.directory().appendingPathComponent(testCase.name)
            case .directory:
                fileURL = InboxScratch.directory().appendingPathComponent(testCase.name, isDirectory: true)
                try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: true)
            }
            let item = OutputInboxItem(fileURL: fileURL, sourceToolID: testCase.tool, status: testCase.status)

            XCTAssertEqual(OutputHandoff.isRevealable(item), testCase.revealable, testCase.name)
            XCTAssertEqual(OutputHandoff.dragFileURL(for: item), testCase.dragReady ? fileURL : nil, testCase.name)
        }
    }

    func testDragItemProviderPreservesFilename() throws {
        let fileURL = try InboxScratch.existingFile(named: "Some Take - 44100Hz 24bit.wav")
        let provider = OutputHandoff.dragItemProvider(for: fileURL)

        XCTAssertEqual(provider.suggestedName, "Some Take - 44100Hz 24bit.wav")
        XCTAssertTrue(
            provider.registeredTypeIdentifiers.contains("public.file-url"),
            "expected public.file-url in \(provider.registeredTypeIdentifiers)"
        )

        let expectation = self.expectation(description: "load dragged file URL")
        let loaded = OSAllocatedUnfairLock<String?>(initialState: nil)
        provider.loadObject(ofClass: NSURL.self) { nsURL, _ in
            let name = ((nsURL as? NSURL) as URL?)?.lastPathComponent
            loaded.withLock { $0 = name }
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5.0)
        let loadedLastPathComponent = loaded.withLock { $0 }
        XCTAssertEqual(loadedLastPathComponent, "Some Take - 44100Hz 24bit.wav")
    }
}
