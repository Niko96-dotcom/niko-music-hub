import NikoMusicHubKit
import CoreTestSupport
import XCTest

final class OutputInboxStoreTests: XCTestCase {
    func testAddItemsUpsertsExistingRowsKeepingIdentity() throws {
        let store = InboxScratch.store()
        let existingURL = try InboxScratch.existingFile(named: "already.wav")
        let newURL = try InboxScratch.existingFile(named: "new.wav")
        let original = OutputInboxItem(
            fileURL: existingURL,
            sourceToolID: .wavConverter,
            createdAt: Date(timeIntervalSince1970: 100),
            status: .pending,
            metadata: ["version": "old"]
        )
        try store.addItem(original)

        try store.addItems([
            OutputInboxItem(
                fileURL: existingURL,
                sourceToolID: .wavConverter,
                createdAt: Date(timeIntervalSince1970: 900),
                status: .available,
                metadata: ["version": "new"]
            ),
            OutputInboxItem(fileURL: newURL, sourceToolID: .wavConverter, status: .available)
        ])

        let items = try store.listItems()
        XCTAssertEqual(items.count, 2)
        let merged = try XCTUnwrap(items.first { $0.fileURL == existingURL.standardizedFileURL })
        XCTAssertEqual(merged.id, original.id)
        XCTAssertEqual(merged.createdAt, original.createdAt)
        XCTAssertEqual(merged.status, .available)
        XCTAssertEqual(merged.metadata["version"], "new")
    }

    func testAnotherSpellingOfAStoredPathIsTheSameRow() throws {
        func item(_ path: String, _ tool: HubTool = .wavConverter) -> OutputInboxItem {
            OutputInboxItem(fileURL: URL(fileURLWithPath: path), sourceToolID: tool, status: .available)
        }
        for (stored, added) in [
            ("/out/take.wav", "/out/./x/../take.wav"),
            ("/out/./x/../take.wav", "/out/take.wav"),
            ("/out/take/x/..", "/out/take/"),
            ("/out/take/.", "/out/take/")
        ] {
            // Written as an older version could have stored it, not through the merge.
            let storeURL = InboxScratch.directory().appendingPathComponent("inbox.json")
            try FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let first = item(stored)
            try JSONEncoder().encode([first]).write(to: storeURL)
            let store = JSONOutputInboxStore(storageURL: storeURL)

            try store.addItem(item(added))
            XCTAssertEqual(try store.listItems().map(\.id), [first.id], "\(stored) and \(added)")

            try store.addItem(item("/elsewhere/take.wav"))
            try store.addItem(item(added, .downloader))
            XCTAssertEqual(try store.listItems().count, 3, "another folder or tool is another row")
        }
    }

    func testCorruptInboxJSONIsQuarantinedWithExactBytes() throws {
        let badBytes = Data("{not-json".utf8)
        let storeURL = InboxScratch.directory().appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try badBytes.write(to: storeURL)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        // A read recovers to empty instead of throwing, preserving the bytes.
        XCTAssertEqual(try store.listItems(), [])

        let quarantineURL = try XCTUnwrap(
            store.lastQuarantineURL,
            "quarantine location must be recorded"
        )
        XCTAssertEqual(
            quarantineURL.deletingLastPathComponent(),
            storeURL.deletingLastPathComponent(),
            "quarantine must sit next to the store"
        )
        XCTAssertEqual(try Data(contentsOf: quarantineURL), badBytes)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: storeURL.path),
            "the corrupt original is moved away, never left to fail every call"
        )

        // Subsequent reads and adds work on the recovered inbox.
        XCTAssertEqual(try store.listItems(), [])
        try store.addItem(OutputInboxItem(
            fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("take.wav"),
            sourceToolID: .wavConverter,
            status: .available
        ))
        XCTAssertEqual(try store.listItems().count, 1)
    }

    func testAddItemRecoversFromCorruptJSONInSameCall() throws {
        let badBytes = Data("[broken".utf8)
        let storeURL = InboxScratch.directory().appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try badBytes.write(to: storeURL)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        try store.addItem(OutputInboxItem(
            fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("fresh.wav"),
            sourceToolID: .wavConverter,
            status: .available
        ))

        let items = try store.listItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.fileURL.lastPathComponent, "fresh.wav")
        let quarantineURL = try XCTUnwrap(store.lastQuarantineURL)
        XCTAssertEqual(try Data(contentsOf: quarantineURL), badBytes)
    }

    func testSaveSweepsStaleAtomicWriteTemporariesButKeepsFreshOnes() throws {
        let storeURL = InboxScratch.directory().appendingPathComponent("inbox.json")
        let directory = storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let stale = directory.appendingPathComponent("inbox.json.sb-deadbeef-stale")
        let fresh = directory.appendingPathComponent("inbox.json.sb-deadbeef-fresh")
        let unrelated = directory.appendingPathComponent("other.json.sb-deadbeef-stale")
        for url in [stale, fresh, unrelated] {
            try Data("partial".utf8).write(to: url)
        }
        let longAgo = Date().addingTimeInterval(-JSONOutputInboxStore.staleTemporaryAge * 2)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: stale.path)
        try FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: unrelated.path)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        try store.addItem(OutputInboxItem(
            fileURL: directory.appendingPathComponent("take.wav"),
            sourceToolID: .audioRecorder,
            status: .available
        ))

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "stale stage file must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a stage file that may belong to an in-flight write must survive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "only this store's own stage files are touched")
        XCTAssertEqual(try store.listItems().count, 1)
    }

    func testConcurrentAddsPreserveEveryItem() async throws {
        let store = InboxScratch.store()
        let baseDirectory = InboxScratch.directory()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    let item = OutputInboxItem(
                        fileURL: baseDirectory.appendingPathComponent("item-\(index).wav"),
                        sourceToolID: .wavConverter,
                        status: .available,
                        metadata: ["index": "\(index)"]
                    )
                    try store.addItem(item)
                }
            }
            try await group.waitForAll()
        }
        let indexes = try store.listItems().compactMap { $0.metadata["index"] }.sorted()
        XCTAssertEqual(indexes.count, 40)
        XCTAssertEqual(Set(indexes).count, 40)
    }

    func testRefreshAvailabilityDoesNotNotifyWhenItemsAreUnchanged() throws {
        let storeURL = InboxScratch.directory().appendingPathComponent("inbox.json")
        let changes = TestEvent()
        let store = JSONOutputInboxStore(storageURL: storeURL, onDidChange: changes.signal)
        let item = OutputInboxItem(
            fileURL: try InboxScratch.existingFile(named: "stable.wav"),
            sourceToolID: .wavConverter,
            status: .available
        )
        try store.addItem(item)

        let before = changes.count
        try store.refreshAvailability()

        // The store calls back on the writing thread before it returns, so this count is final.
        XCTAssertEqual(changes.count - before, 0, "an unchanged refresh must not notify")
    }

    func testPatchBPMMetadataAppliesKeysAndPreservesUnrelatedFields() throws {
        let directory = InboxScratch.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("bpm.wav")
        try Data("audio".utf8).write(to: file)
        let storeURL = directory.appendingPathComponent("inbox.json")
        let changes = TestEvent()
        let store = JSONOutputInboxStore(storageURL: storeURL, onDidChange: changes.signal)
        let item = OutputInboxItem(
            fileURL: file,
            sourceToolID: .wavConverter,
            status: .available,
            metadata: ["kind": "sample"]
        )
        try store.addItem(item)

        let before = changes.count
        let applied = try store.patchBPMMetadata(
            id: item.id,
            expectedFileURL: file,
            bpmMetadata: ["bpm": "120.0", "bpmConfidence": "high"]
        )

        XCTAssertTrue(applied, "matching available row must be patched")
        XCTAssertEqual(changes.count - before, 1, "an applied patch reports one change")
        let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        XCTAssertEqual(row.metadata["bpm"], "120.0")
        XCTAssertEqual(row.metadata["bpmConfidence"], "high")
        XCTAssertEqual(row.metadata["kind"], "sample", "unrelated fields must survive the patch")
        XCTAssertEqual(row.status, .available)
        XCTAssertEqual(row.fileURL.standardizedFileURL, file.standardizedFileURL)
    }

    func testPatchBPMMetadataPreservesConcurrentMetadataWrites() throws {
        let directory = InboxScratch.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("live.wav")
        try Data("audio".utf8).write(to: file)
        let store = JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
        let item = OutputInboxItem(
            fileURL: file,
            sourceToolID: .wavConverter,
            status: .available,
            metadata: ["kind": "sample"]
        )
        try store.addItem(item)

        // A concurrent writer refreshes the row while the estimate is in flight.
        var newer = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        newer.metadata["session"] = "live"
        newer.metadata["note"] = "newer"
        try store.addItem(newer)

        let applied = try store.patchBPMMetadata(
            id: item.id,
            expectedFileURL: file,
            bpmMetadata: ["bpm": "128.5", "bpmConfidence": "medium"]
        )

        XCTAssertTrue(applied)
        let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        XCTAssertEqual(row.metadata["bpm"], "128.5")
        XCTAssertEqual(row.metadata["bpmConfidence"], "medium")
        XCTAssertEqual(row.metadata["session"], "live", "newer unrelated fields must survive")
        XCTAssertEqual(row.metadata["note"], "newer")
        XCTAssertEqual(row.metadata["kind"], "sample")
    }

    func testPatchBPMMetadataNotifiesWhenCorruptPayloadQuarantined() throws {
        let badBytes = Data("{corrupt-patch".utf8)
        let directory = InboxScratch.directory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("inbox.json")
        try badBytes.write(to: storeURL)
        let changes = TestEvent()
        let store = JSONOutputInboxStore(storageURL: storeURL, onDidChange: changes.signal)
        let missingID = UUID()
        let expectedFile = directory.appendingPathComponent("ghost.wav")

        let applied = try store.patchBPMMetadata(
            id: missingID,
            expectedFileURL: expectedFile,
            bpmMetadata: ["bpm": "120.0"]
        )

        XCTAssertFalse(applied, "a corrupt payload has no row to patch")
        XCTAssertEqual(changes.count, 1, "the quarantine changed the file, so the store reports it")
        let quarantineURL = try XCTUnwrap(store.lastQuarantineURL, "quarantine must be recorded")
        XCTAssertEqual(try Data(contentsOf: quarantineURL), badBytes, "quarantine bytes must be preserved")
        XCTAssertNil(
            try store.listItems().first(where: { $0.id == missingID }),
            "a quarantined inbox must not resurrect a row"
        )
        XCTAssertEqual(try store.listItems(), [], "recovered inbox stays empty")
        XCTAssertNotNil(store.takeCorruptionWarning(), "pending warning must be available for the refresh model")
        XCTAssertNil(store.takeCorruptionWarning(), "warning is one-shot")
    }

    func testPatchBPMMetadataDefaultSkipsWithoutWriting() throws {
        struct NoopStore: OutputInboxStore {
            func listItems() throws -> [OutputInboxItem] { [] }
            func addItem(_ item: OutputInboxItem) throws {}
            func refreshAvailability() throws {}
        }
        let store = NoopStore()
        let applied = try store.patchBPMMetadata(
            id: UUID(),
            expectedFileURL: URL(fileURLWithPath: "/tmp/noop.wav"),
            bpmMetadata: ["bpm": "120.0"]
        )
        XCTAssertFalse(applied, "the safe default must skip, never list+upsert")
    }
}
