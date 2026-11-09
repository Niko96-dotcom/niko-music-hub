import AppCore
import XCTest

final class OutputInboxStoreTests: XCTestCase {
    func testPersistsAddedItems() throws {
        let store = try makeStore()
        let fileURL = try makeExistingFile(named: "sample.wav")
        let item = OutputInboxItem(
            fileURL: fileURL,
            sourceToolID: "dev-tool",
            status: .available,
            metadata: ["kind": "sample"]
        )

        try store.addItem(item)

        let items = try store.listItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].fileURL, fileURL)
        XCTAssertEqual(items[0].metadata["kind"], "sample")
    }

    func testAddItemsPersistsWholeBatchWithOneNotification() throws {
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let urls = try (1...4).map { try makeExistingFile(named: "batch-\($0).wav") }
        let batch = urls.map {
            OutputInboxItem(fileURL: $0, sourceToolID: "dev-tool", status: .available)
        }
        let posted = expectOutputInboxChange(storageURL: storeURL)
        posted.assertForOverFulfill = true

        try store.addItems(batch)

        wait(for: [posted], timeout: 1.0)
        let fresh = JSONOutputInboxStore(storageURL: storeURL)
        XCTAssertEqual(Set(try fresh.listItems().map(\.fileURL)), Set(urls.map(\.standardizedFileURL)))
        XCTAssertEqual(try fresh.listItems().count, 4)
    }

    func testAddItemsUpsertsExistingRowsKeepingIdentity() throws {
        let store = try makeStore()
        let existingURL = try makeExistingFile(named: "already.wav")
        let newURL = try makeExistingFile(named: "new.wav")
        let original = OutputInboxItem(
            fileURL: existingURL,
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 100),
            status: .pending,
            metadata: ["version": "old"]
        )
        try store.addItem(original)

        try store.addItems([
            OutputInboxItem(
                fileURL: existingURL,
                sourceToolID: "dev-tool",
                createdAt: Date(timeIntervalSince1970: 900),
                status: .available,
                metadata: ["version": "new"]
            ),
            OutputInboxItem(fileURL: newURL, sourceToolID: "dev-tool", status: .available)
        ])

        let items = try store.listItems()
        XCTAssertEqual(items.count, 2)
        let merged = try XCTUnwrap(items.first { $0.fileURL == existingURL.standardizedFileURL })
        XCTAssertEqual(merged.id, original.id)
        XCTAssertEqual(merged.createdAt, original.createdAt)
        XCTAssertEqual(merged.status, .available)
        XCTAssertEqual(merged.metadata["version"], "new")
    }

    func testAddItemsFailedSaveLeavesStoredInboxUnchanged() throws {
        let directory = temporaryDirectory()
        let storeURL = directory.appendingPathComponent("inbox.json")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let keptURL = try makeExistingFile(named: "kept.wav")
        try store.addItem(OutputInboxItem(fileURL: keptURL, sourceToolID: "dev-tool", status: .available))
        let before = try Data(contentsOf: storeURL)
        let batch = try (1...3).map {
            OutputInboxItem(
                fileURL: try makeExistingFile(named: "lost-\($0).wav"),
                sourceToolID: "dev-tool",
                status: .available
            )
        }

        // A read-only storage folder makes the atomic write fail after the load.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }
        XCTAssertThrowsError(try store.addItems(batch))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)

        XCTAssertEqual(try Data(contentsOf: storeURL), before, "a failed batch must not touch the stored file")
        let fresh = JSONOutputInboxStore(storageURL: storeURL)
        XCTAssertEqual(try fresh.listItems().map(\.fileURL), [keptURL.standardizedFileURL])

        try fresh.addItems(batch)
        XCTAssertEqual(try fresh.listItems().count, 4, "retry records the full batch exactly once")
        try fresh.addItems(batch)
        XCTAssertEqual(try fresh.listItems().count, 4, "a repeated batch never duplicates rows")
    }

    func testUpdatesExistingItem() throws {
        let store = try makeStore()
        var item = OutputInboxItem(
            fileURL: try makeExistingFile(named: "updated.wav"),
            sourceToolID: "dev-tool",
            status: .pending
        )

        try store.addItem(item)
        item.status = .available
        item.metadata = ["note": "ready"]
        try store.updateItem(item)

        let updated = try XCTUnwrap(store.listItems().first)
        XCTAssertEqual(updated.status, .available)
        XCTAssertEqual(updated.metadata["note"], "ready")
    }

    func testAddItemDedupesByStandardizedFileURLAndSourceTool() throws {
        let store = try makeStore()
        let fileURL = try makeExistingFile(named: "dupe.wav")
        let alternateURL = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("subfolder")
            .appendingPathComponent("..")
            .appendingPathComponent(fileURL.lastPathComponent)
        let first = OutputInboxItem(
            fileURL: fileURL,
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 100),
            status: .pending,
            metadata: ["version": "first"]
        )
        let second = OutputInboxItem(
            fileURL: alternateURL,
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 200),
            status: .available,
            metadata: ["version": "second"]
        )

        try store.addItem(first)
        try store.addItem(second)

        var items = try store.listItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].id, first.id)
        XCTAssertEqual(items[0].createdAt, first.createdAt)
        XCTAssertEqual(items[0].fileURL.standardizedFileURL, fileURL.standardizedFileURL)
        XCTAssertEqual(items[0].status, .available)
        XCTAssertEqual(items[0].metadata["version"], "second")

        let otherTool = OutputInboxItem(
            fileURL: alternateURL,
            sourceToolID: "other-tool",
            status: .available
        )
        try store.addItem(otherTool)

        items = try store.listItems()
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items.map(\.sourceToolID.rawValue)), ["dev-tool", "other-tool"])
    }

    func testNewestItemsAppearFirst() throws {
        let store = try makeStore()
        let older = OutputInboxItem(
            fileURL: try makeExistingFile(named: "older.wav"),
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 100),
            status: .available
        )
        let newer = OutputInboxItem(
            fileURL: try makeExistingFile(named: "newer.wav"),
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 200),
            status: .available
        )

        try store.addItem(older)
        try store.addItem(newer)

        let items = try store.listItems()
        XCTAssertEqual(items.map(\.fileURL.lastPathComponent), ["newer.wav", "older.wav"])
    }

    func testMarksMissingFiles() throws {
        let store = try makeStore()
        let missingURL = temporaryDirectory().appendingPathComponent("missing.wav")
        let item = OutputInboxItem(
            fileURL: missingURL,
            sourceToolID: "dev-tool",
            status: .available
        )

        try store.addItem(item)
        try store.refreshAvailability()

        XCTAssertEqual(try store.listItems().first?.status, .missing)
    }

    func testLoadRefreshedItemsFlipsAvailabilityInOnePass() throws {
        let store = try makeStore()
        let pending = OutputInboxItem(
            fileURL: try makeExistingFile(named: "single-pass.wav"),
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 100),
            status: .pending
        )
        let gone = OutputInboxItem(
            fileURL: temporaryDirectory().appendingPathComponent("single-pass-missing.wav"),
            sourceToolID: "dev-tool",
            createdAt: Date(timeIntervalSince1970: 200),
            status: .available
        )
        try store.addItem(pending)
        try store.addItem(gone)

        let snapshot = try store.loadRefreshedItems()

        XCTAssertEqual(snapshot.map(\.fileURL.lastPathComponent), ["single-pass-missing.wav", "single-pass.wav"])
        XCTAssertEqual(snapshot.first?.status, .missing)
        XCTAssertEqual(snapshot.last?.status, .available)
        XCTAssertEqual(snapshot.last?.id, pending.id, "single pass must preserve record identity")
        XCTAssertEqual(try store.listItems(), snapshot, "single pass must persist exactly what it returns")
    }

    func testCorruptInboxJSONIsQuarantinedWithExactBytes() throws {
        let badBytes = Data("{not-json".utf8)
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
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
            sourceToolID: "dev-tool",
            status: .available
        ))
        XCTAssertEqual(try store.listItems().count, 1)
    }

    func testAddItemRecoversFromCorruptJSONInSameCall() throws {
        let badBytes = Data("[broken".utf8)
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(
            at: storeURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try badBytes.write(to: storeURL)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        try store.addItem(OutputInboxItem(
            fileURL: storeURL.deletingLastPathComponent().appendingPathComponent("fresh.wav"),
            sourceToolID: "dev-tool",
            status: .available
        ))

        let items = try store.listItems()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.fileURL.lastPathComponent, "fresh.wav")
        let quarantineURL = try XCTUnwrap(store.lastQuarantineURL)
        XCTAssertEqual(try Data(contentsOf: quarantineURL), badBytes)
    }

    func testRealIOFailuresStillThrowWithoutQuarantine() throws {
        // A directory at the storage path is an I/O failure, not bad JSON:
        // it must throw and must not be moved aside.
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        XCTAssertThrowsError(try store.listItems(), "real I/O failures must still throw")
        XCTAssertNil(store.lastQuarantineURL, "nothing may be quarantined on I/O failure")
    }

    func testSaveSweepsStaleAtomicWriteTemporariesButKeepsFreshOnes() throws {
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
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
            sourceToolID: "audio-recorder",
            status: .available
        ))

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "stale stage file must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a stage file that may belong to an in-flight write must survive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path), "only this store's own stage files are touched")
        XCTAssertEqual(try store.listItems().count, 1)
    }

    func testOutputInboxInspectorSurfacesLoadErrors() throws {
        let source = try String(
            contentsOfFile: "Sources/NikoMusicHub/AppShell/OutputInboxInspectorView.swift",
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("inboxError"))
        XCTAssertTrue(source.contains("settingsError"))
        XCTAssertFalse(source.contains("(try? context.outputInboxStore.listItems()) ?? []"))
        XCTAssertFalse(source.contains("try? context.outputInboxStore.refreshAvailability()"))
    }

    func testRefreshAvailabilityTreatsDirectoriesAsMissing() throws {
        let store = try makeStore()
        let directoryURL = temporaryDirectory().appendingPathComponent("not-a-file.wav", isDirectory: true)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let item = OutputInboxItem(
            fileURL: directoryURL,
            sourceToolID: "dev-tool",
            status: .available
        )

        try store.addItem(item)
        try store.refreshAvailability()

        XCTAssertEqual(try store.listItems().first?.status, .missing)
    }

    func testConcurrentAddsPreserveEveryItem() async throws {
        let store = try makeStore()
        let baseDirectory = temporaryDirectory()

        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<40 {
                group.addTask {
                    let item = OutputInboxItem(
                        fileURL: baseDirectory.appendingPathComponent("item-\(index).wav"),
                        sourceToolID: "stress",
                        status: .available,
                        metadata: ["index": "\(index)"]
                    )
                    try store.addItem(item)
                }
            }
            try await group.waitForAll()
        }
        // The 40 off-main adds queued 40 main-queue posts; deliver them inside this test.
        await drainQueuedOutputInboxPosts()

        let indexes = try store.listItems().compactMap { $0.metadata["index"] }.sorted()
        XCTAssertEqual(indexes.count, 40)
        XCTAssertEqual(Set(indexes).count, 40)
    }

    @MainActor
    func testRefreshAvailabilityDoesNotNotifyWhenItemsAreUnchanged() async throws {
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let item = OutputInboxItem(
            fileURL: try makeExistingFile(named: "stable.wav"),
            sourceToolID: "dev-tool",
            status: .available
        )
        try store.addItem(item)

        let posts = try await outputInboxChanges(storageURL: storeURL) {
            try store.refreshAvailability()
        }

        XCTAssertEqual(posts, 0, "an unchanged refresh must not notify")
    }

    func testOutputInboxInspectorSourceContainsRevealAndDragHandoff() throws {
        let source = try String(
            contentsOfFile: "Sources/NikoMusicHub/AppShell/OutputInboxInspectorView.swift",
            encoding: .utf8
        )

        [
            "OutputHandoff.isRevealable",
            "OutputHandoff.isOpenable",
            "OutputHandoff.dragFileURL",
            "OutputHandoff.dragItemProvider(for:",
            "Reveal in Finder",
            "contextMenu",
            ".onDrag",
            "contentShape",
            "Double-click or use Reveal to show this file in Finder.",
            "HubIconButton(",
            "accessibilityLabel: \"Reveal in Finder\"",
            "accessibilityLabel: \"Open\"",
            "accessibilityAction(named: \"Reveal in Finder\")",
            ".font(.system(size: 14, weight: .semibold))",
        ].forEach {
            XCTAssertTrue(source.contains($0), "Missing inspector handoff source: \($0)")
        }

        for removedNoise in ["sampleRate", "bitDepth", "channels", "Drag WAV", "item.status.rawValue.capitalized"] {
            XCTAssertFalse(
                source.contains(removedNoise),
                "Inspector should not show noisy chrome: \(removedNoise)"
            )
        }
    }

    func testPatchBPMMetadataAppliesKeysAndPreservesUnrelatedFields() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("bpm.wav")
        try Data("audio".utf8).write(to: file)
        let storeURL = directory.appendingPathComponent("inbox.json")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let item = OutputInboxItem(
            fileURL: file,
            sourceToolID: "dev-tool",
            status: .available,
            metadata: ["kind": "sample"]
        )
        try store.addItem(item)

        let posted = expectOutputInboxChange(storageURL: storeURL)
        let applied = try store.patchBPMMetadata(
            id: item.id,
            expectedFileURL: file,
            bpmMetadata: ["bpm": "120.0", "bpmConfidence": "high"]
        )

        XCTAssertTrue(applied, "matching available row must be patched")
        wait(for: [posted], timeout: 1.0)
        let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        XCTAssertEqual(row.metadata["bpm"], "120.0")
        XCTAssertEqual(row.metadata["bpmConfidence"], "high")
        XCTAssertEqual(row.metadata["kind"], "sample", "unrelated fields must survive the patch")
        XCTAssertEqual(row.status, .available)
        XCTAssertEqual(row.fileURL.standardizedFileURL, file.standardizedFileURL)
    }

    @MainActor
    func testPatchBPMMetadataSkipsRemovedRowWithoutResurrection() async throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("trimmed.wav")
        try Data("audio".utf8).write(to: file)
        let storeURL = directory.appendingPathComponent("inbox.json")
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let item = OutputInboxItem(fileURL: file, sourceToolID: "dev-tool", status: .available)
        try store.addItem(item)

        // Simulate a trim/refresh that dropped the row while estimating.
        try JSONEncoder().encode([OutputInboxItem]()).write(to: storeURL, options: .atomic)

        var applied = true
        let posts = try await outputInboxChanges(storageURL: storeURL) {
            applied = try store.patchBPMMetadata(
                id: item.id,
                expectedFileURL: file,
                bpmMetadata: ["bpm": "120.0"]
            )
        }

        XCTAssertFalse(applied, "stale input after trim/removal must skip")
        XCTAssertEqual(posts, 0, "a skipped patch must not notify")
        XCTAssertNil(
            try store.listItems().first(where: { $0.id == item.id }),
            "a removed row must never come back"
        )
    }

    func testPatchBPMMetadataSkipsWhenUnavailable() throws {
        for status in [OutputInboxItemStatus.pending, .missing, .failed] {
            let directory = temporaryDirectory()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            // The file exists so only the status gate is under test.
            let file = directory.appendingPathComponent("row.wav")
            try Data("audio".utf8).write(to: file)
            let store = JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
            let item = OutputInboxItem(fileURL: file, sourceToolID: "dev-tool", status: status)
            try store.addItem(item)

            let applied = try store.patchBPMMetadata(
                id: item.id,
                expectedFileURL: file,
                bpmMetadata: ["bpm": "120.0"]
            )

            XCTAssertFalse(applied, "status \(status) must skip the BPM write")
            let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
            XCTAssertNil(row.metadata["bpm"], "skipped write must not touch metadata")
        }
    }

    func testPatchBPMMetadataSkipsWhenURLChanged() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldFile = directory.appendingPathComponent("old.wav")
        let newFile = directory.appendingPathComponent("new.wav")
        try Data("audio".utf8).write(to: oldFile)
        try Data("audio".utf8).write(to: newFile)
        let store = JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
        let item = OutputInboxItem(fileURL: oldFile, sourceToolID: "dev-tool", status: .available)
        try store.addItem(item)

        // The row was rebound to a different file while estimating.
        var rebound = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        rebound.fileURL = newFile
        try store.updateItem(rebound)

        let applied = try store.patchBPMMetadata(
            id: item.id,
            expectedFileURL: oldFile,
            bpmMetadata: ["bpm": "120.0"]
        )

        XCTAssertFalse(applied, "stale expected URL must skip")
        let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        XCTAssertEqual(row.fileURL.standardizedFileURL, newFile.standardizedFileURL)
        XCTAssertNil(row.metadata["bpm"])
    }

    func testPatchBPMMetadataSkipsWhenFileGone() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("vanished.wav")
        try Data("audio".utf8).write(to: file)
        let store = JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
        let item = OutputInboxItem(fileURL: file, sourceToolID: "dev-tool", status: .available)
        try store.addItem(item)
        try FileManager.default.removeItem(at: file)

        let applied = try store.patchBPMMetadata(
            id: item.id,
            expectedFileURL: file,
            bpmMetadata: ["bpm": "120.0"]
        )

        XCTAssertFalse(applied, "a file that disappeared mid-estimate must skip")
        let row = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        XCTAssertNil(row.metadata["bpm"])
    }

    func testPatchBPMMetadataPreservesConcurrentMetadataWrites() throws {
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("live.wav")
        try Data("audio".utf8).write(to: file)
        let store = JSONOutputInboxStore(storageURL: directory.appendingPathComponent("inbox.json"))
        let item = OutputInboxItem(
            fileURL: file,
            sourceToolID: "dev-tool",
            status: .available,
            metadata: ["kind": "sample"]
        )
        try store.addItem(item)

        // A concurrent writer refreshes the row while the estimate is in flight.
        var newer = try XCTUnwrap(try store.listItems().first(where: { $0.id == item.id }))
        newer.metadata["session"] = "live"
        newer.metadata["note"] = "newer"
        try store.updateItem(newer)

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

    func testPatchBPMMetadataPropagatesStoreFailures() throws {
        // A directory at the storage path is an I/O failure, not bad JSON.
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(at: storeURL, withIntermediateDirectories: true)
        let store = JSONOutputInboxStore(storageURL: storeURL)

        XCTAssertThrowsError(
            try store.patchBPMMetadata(
                id: UUID(),
                expectedFileURL: storeURL,
                bpmMetadata: ["bpm": "120.0"]
            ),
            "real I/O failures must throw, never silently skip"
        )
    }

    func testPatchBPMMetadataNotifiesWhenCorruptPayloadQuarantined() throws {
        let badBytes = Data("{corrupt-patch".utf8)
        let directory = temporaryDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let storeURL = directory.appendingPathComponent("inbox.json")
        try badBytes.write(to: storeURL)
        let store = JSONOutputInboxStore(storageURL: storeURL)
        let missingID = UUID()
        let expectedFile = directory.appendingPathComponent("ghost.wav")

        let posted = expectOutputInboxChange(storageURL: storeURL)
        let applied = try store.patchBPMMetadata(
            id: missingID,
            expectedFileURL: expectedFile,
            bpmMetadata: ["bpm": "120.0"]
        )

        XCTAssertFalse(applied, "a corrupt payload has no row to patch")
        wait(for: [posted], timeout: 1.0)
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
            func updateItem(_ item: OutputInboxItem) throws {}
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

    private func makeStore() throws -> JSONOutputInboxStore {
        let storeURL = temporaryDirectory().appendingPathComponent("inbox.json")
        return JSONOutputInboxStore(storageURL: storeURL)
    }

    private func makeExistingFile(named name: String) throws -> URL {
        let url = temporaryDirectory().appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("audio".utf8).write(to: url)
        return url
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("OutsideCubaseHubTests")
            .appendingPathComponent(UUID().uuidString)
    }
}
