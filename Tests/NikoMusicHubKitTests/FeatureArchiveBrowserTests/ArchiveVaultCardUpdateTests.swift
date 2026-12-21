@testable import NikoMusicHubKit
import CoreTestSupport
import Foundation
import HubTestSupport
import NikoMusicCore
import XCTest

/// A card pass builds only the cards that can have changed and keeps the other
/// songs' resolved folders. These tests hold it to the map a build of every card
/// gives, and hold every action to its own look at the disk.
@MainActor
final class ArchiveVaultCardUpdateTests: XCTestCase {
    // MARK: - Every pass equals a full rebuild

    /// Random edits, snapshot changes, pin and settings changes, Vault moves on
    /// disk and scans. The reference owner gets the same calls, but forgets every
    /// folder before a pass and never takes the one-song path.
    func testEveryPassEqualsARebuildOfEveryCard() throws {
        var seen: Set<String> = []
        for seed in UInt64(1)...12 {
            var world = try World(seed: seed)
            defer { world.remove() }
            let fast = ArchiveVaultObservation()
            let full = ArchiveVaultObservation()
            for step in 0..<100 {
                let label = world.step(fast: fast, full: full)
                XCTAssertEqual(
                    fast.presentationsBySongID, full.presentationsBySongID, "seed \(seed), step \(step): \(label)"
                )
                for song in world.songs {
                    XCTAssertEqual(
                        fast.cardBlocksFileActions(for: song), full.blocksGenericFileActions(for: song),
                        "seed \(seed), step \(step): \(label), \(song.id)"
                    )
                }
                guard fast.presentationsBySongID == full.presentationsBySongID else { return }
                seen.formUnion(fast.presentationsBySongID.values.flatMap(Self.traits))
            }
        }
        XCTAssertEqual(
            seen, ["plain", "pinned", "moving", "verified copy", "ready to free space", "blocked", "archived", "restoring", "recovery"],
            "the walk reaches every kind of card"
        )
    }

    private static func traits(of card: ProjectVaultCardPresentation) -> [String] {
        [
            card.state == .active && card.transferState == nil ? "plain" : nil,
            card.isKeepLocal ? "pinned" : nil,
            card.state == .archiving ? "moving" : nil,
            card.isVerifiedCopy ? "verified copy" : nil,
            card.isReadyToFreeSpace ? "ready to free space" : nil,
            card.blocksFileActions ? "blocked" : nil,
            card.state == .archived ? "archived" : nil,
            card.state == .restoring ? "restoring" : nil,
            card.transferState == .recoveryRequired ? "recovery" : nil,
        ].compactMap(\.self)
    }

    // MARK: - Kept folders

    /// A kept folder outlives an edit and a tick, and a scan looks again.
    func testAKeptFolderLastsUntilTheNextScan() throws {
        let world = try World(seed: 1)
        defer { world.remove() }
        let store = ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: InMemorySettingsStore(world.settings)),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        let moved = world.songs[0]
        var edited = world.songs[1]
        store.applyCatalogEdit(.load(world.songs))
        XCTAssertNotNil(store.vault.projectVaultPresentation(for: moved))

        // The folder now leads out of the Active root.
        try world.replaceWithLink(moved, to: world.root)
        edited.workflowStatus = .prod
        store.applyCatalogEdit(.replace([edited]))
        XCTAssertNotNil(store.vault.projectVaultPresentation(for: moved))
        store.vault.refreshProjectVaultPresentationContext()
        XCTAssertNotNil(store.vault.projectVaultPresentation(for: moved))

        store.applyCatalogEdit(.rescan(store.scannedSongs.map { song in
            var song = song
            song.appNote = "scanned"
            return song
        }))
        XCTAssertNil(store.vault.projectVaultPresentation(for: moved))
        XCTAssertNotNil(store.vault.projectVaultPresentation(for: edited))
    }

    /// The hard line: what a card shows never answers a Vault lookup, a file
    /// action or a status change.
    func testAStaleCardNeverDecidesAFileActionOrAVaultLookup() throws {
        let world = try World(seed: 1)
        defer { world.remove() }
        let store = ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: InMemorySettingsStore(world.settings)),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        let song = world.songs[0]
        let (copy, generation) = try world.verifiedCopy(of: world.songs[1])
        store.applyCatalogEdit(.load(world.songs))
        store.vault.observation.stageSnapshots([copy])
        store.vault.rebuildProjectVaultPresentationCache()
        XCTAssertNil(store.vault.projectVaultSnapshot(for: song))
        XCTAssertFalse(store.vault.cardBlocksFileActions(for: song))
        XCTAssertNotNil(store.fileAccess.preferredRevealURL(for: song))

        // The song's folder now leads into the Vault copy of another project.
        try world.replaceWithLink(song, to: generation)

        XCTAssertFalse(store.vault.cardBlocksFileActions(for: song), "the card is stale until the next scan")
        XCTAssertEqual(store.vault.projectVaultSnapshot(for: song)?.record.id, copy.record.id)
        XCTAssertTrue(store.vault.blocksGenericProjectVaultFileActions(for: song))
        XCTAssertNil(store.fileAccess.preferredRevealURL(for: song))
        XCTAssertFalse(store.vault.canMutateWorkflowStatus(for: song))
    }

    /// A copy in progress blocks no file action, so only the state of the live
    /// snapshot refuses the status change.
    func testAStaleCardNeverAllowsAStatusChangeDuringACopy() throws {
        let world = try World(seed: 1)
        defer { world.remove() }
        let store = ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: InMemorySettingsStore(world.settings)),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        let (song, copied) = (world.songs[0], world.songs[1])
        let (made, _) = try world.verifiedCopy(of: copied)
        var transfer = try XCTUnwrap(made.transfer)
        transfer.plantJournalState(.copyingToArchiveStaging)
        store.applyCatalogEdit(.load(world.songs))
        store.vault.observation.stageSnapshots([ProjectVaultRuntimeSnapshot(record: made.record, transfer: transfer)])
        store.vault.rebuildProjectVaultPresentationCache()
        XCTAssertTrue(store.vault.canMutateWorkflowStatus(for: song))
        XCTAssertFalse(store.vault.canMutateWorkflowStatus(for: copied))

        // The song's folder now leads to the folder that is being copied.
        try world.replaceWithLink(song, to: copied.folderPath)
        store.vault.refreshProjectVaultPresentationContext()

        XCTAssertFalse(store.vault.blocksGenericProjectVaultFileActions(for: song))
        XCTAssertFalse(store.vault.canMutateWorkflowStatus(for: song))
        store.metadata.updateWorkflowStatus(for: song, status: .prod)
        XCTAssertEqual(store.songs.first { $0.id == song.id }?.workflowStatus, .song)
    }

    /// A list row asks for its own line; the board asks for all of them.
    func testOneSongsActivityLineIsItsLineOfTheQueue() throws {
        let world = try World(seed: 1)
        defer { world.remove() }
        let store = ArchiveLibraryStore(
            context: TestToolContext.make(settingsStore: InMemorySettingsStore(world.settings)),
            archiveRootWatcher: NoopArchiveRootWatcher()
        )
        store.applyCatalogEdit(.load(world.songs))
        let queue = store.vault.operations
        defer { queue.cancelForTeardown() }
        for song in world.songs.prefix(3) {
            queue.enqueue(
                songID: song.id, projectKey: song.id, songName: song.displayTitle, label: "Archive",
                startMessage: "Starting \(song.displayTitle)", rootIDs: [], trigger: nil, perform: { true }
            )
        }

        let expected = [
            world.songs[0].id: "Starting Song 0",
            world.songs[1].id: "Queued · 1 ahead",
            world.songs[2].id: "Queued · 2 ahead",
        ]
        XCTAssertEqual(store.vault.projectVaultActivityMessages, expected)
        for song in world.songs {
            XCTAssertEqual(store.vault.projectVaultActivityMessage(for: song.id), expected[song.id])
        }
    }

    // MARK: - Envelope answers

    /// The kept envelope answer belongs to one stored manifest of one transfer.
    func testAnotherManifestGetsItsOwnEnvelopeCheck() throws {
        let world = try World(seed: 1)
        defer { world.remove() }
        let song = world.songs[0]
        let observation = ArchiveVaultObservation()
        observation.refreshContext(settings: world.settings, songs: world.songs)
        let (valid, _) = try world.verifiedCopy(of: song)
        let transfer = try XCTUnwrap(valid.transfer)
        let damaged = VaultManifest(entries: [World.entry("take.wav"), World.entry("take.wav")])

        for (manifest, isValid) in [(try XCTUnwrap(transfer.manifest), true), (damaged, false), (transfer.manifest!, true)] {
            var next = transfer
            next.manifest = manifest
            next.manifestID = manifest.id
            let snapshot = ProjectVaultRuntimeSnapshot(record: valid.record, transfer: next)
            observation.stageSnapshots([snapshot])
            for _ in 0..<2 {
                observation.rebuildCards(for: world.songs)
                XCTAssertEqual(observation.presentation(for: song)?.isVerifiedCopy, isValid)
                XCTAssertEqual(observation.presentation(for: song)?.isReadyToFreeSpace, isValid)
                XCTAssertEqual(snapshot.verifiedTerminalTransfer != nil, isValid)
            }
        }
    }
}

/// A small archive on disk with an Active root behind a symbolic link, and the
/// random steps over it.
@MainActor
private struct World {
    let root: URL
    let linkedActive: URL
    let otherActive: URL
    let archive: URL
    var songs: [Song]
    var settings: AppSettings
    private var shelf: [Song]
    private var snapshots: [ProjectVaultRuntimeSnapshot] = []
    private var random: SeededGenerator

    init(seed: UInt64) throws {
        random = SeededGenerator(seed: seed)
        root = FileManager.default.temporaryDirectory.appendingPathComponent("vault-cards-\(UUID().uuidString)", isDirectory: true)
        let active = root.appendingPathComponent("Real Active", isDirectory: true)
        otherActive = root.appendingPathComponent("Other Active", isDirectory: true)
        archive = root.appendingPathComponent("Archive", isDirectory: true)
        linkedActive = root.appendingPathComponent("Active", isDirectory: true)
        for folder in [active, otherActive, archive] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: linkedActive, withDestinationURL: active)

        // Two in three songs are spelled through the link, one in seven is outside the first Active root.
        songs = (0..<14).map { [linkedActive, otherActive] index in
            let parent = index % 7 == 6 ? otherActive : (index % 3 == 0 ? active : linkedActive)
            let name = "Song \(index)"
            return Song(
                folderPath: parent.appendingPathComponent(name, isDirectory: true),
                originalFolderName: name, displayTitle: name, workflowStatus: .song
            )
        }
        shelf = []
        for song in songs { try FileManager.default.createDirectory(at: song.folderPath, withIntermediateDirectories: true) }

        let activeID = UUID(), archiveID = UUID()
        settings = .default
        settings.musicRoots = [
            StoredMusicRoot(id: activeID, role: .active, url: linkedActive),
            StoredMusicRoot(id: archiveID, role: .archive, url: archive),
            StoredMusicRoot(id: UUID(), role: .active, url: otherActive),
        ]
        settings.vault = VaultSettings(
            isEnabled: true, activeRootID: activeID, archiveRootID: archiveID,
            rolloutStage: .privateBeta, independentBackupConfirmed: true
        )
        settings.vault.spaceIntent = .freeSpace
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    static func entry(_ path: String) -> VaultManifest.Entry {
        VaultManifest.Entry(
            relativePath: path, type: .regularFile, byteCount: 1,
            modifiedAt: Date(timeIntervalSince1970: 1), sha256: String(repeating: "a", count: 64)
        )
    }

    func replaceWithLink(_ song: Song, to target: URL) throws {
        try FileManager.default.removeItem(at: song.folderPath)
        try FileManager.default.createSymbolicLink(at: song.folderPath, withDestinationURL: target)
    }

    /// A verified copy whose generation folder exists in the Archive root.
    func verifiedCopy(of song: Song, source: URL? = nil) throws -> (ProjectVaultRuntimeSnapshot, generation: URL) {
        let project = ProjectID(), id = UUID()
        let generation = VaultFolders.generation(
            in: archive.resolvingSymlinksInPath(), projectID: project, transferID: id
        )
        try FileManager.default.createDirectory(at: generation, withIntermediateDirectories: true)
        var transfer = VaultTransferRecord(
            id: id, projectID: project, sourceURL: source ?? song.folderPath,
            stagingURL: generation.appendingPathExtension("staging"), destinationURL: generation, state: .archiveVerified
        )
        let manifest = VaultManifest(entries: [Self.entry("take.wav")])
        transfer.manifest = manifest
        transfer.manifestID = manifest.id
        let record = ProjectRecord(
            id: project, canonicalTitle: song.effectiveDisplayTitle,
            locations: [ProjectLocation(rootID: settings.vault.activeRootID!, relativePath: song.originalFolderName, kind: .active)]
        )
        return (
            ProjectVaultRuntimeSnapshot(record: record, transfer: transfer),
            generation
        )
    }

    // MARK: Random steps

    /// Makes one change and gives both owners the calls the store makes for it.
    mutating func step(fast: ArchiveVaultObservation, full: ArchiveVaultObservation) -> String {
        if fast.context == nil, settings.vault.isEnabled { return refreshSettings("first settings", fast: fast, full: full) }
        switch Int.random(in: 0..<14, using: &random) {
        case 0...2:
            return replaceSongs(fast: fast, full: full)
        case 3:
            // A projection: songs join, leave or move without a scan, and a Vault copy can be a song.
            let projected = snapshots.randomElement(using: &random)?.transfer.map {
                Song(folderPath: $0.destinationURL, originalFolderName: "Copy", displayTitle: "Copy")
            }
            songs.removeAll { $0.displayTitle == "Copy" }
            if songs.count > 8, Bool.random(using: &random) {
                shelf.append(songs.remove(at: Int.random(in: songs.indices, using: &random)))
            } else {
                songs.append(contentsOf: shelf)
                shelf = []
                songs.shuffle(using: &random)
            }
            if let projected { songs.append(projected) }
            pass(fast: fast, full: full)
            return "other list"
        case 4...5:
            snapshots = randomSnapshots()
            fast.stageSnapshots(snapshots)
            full.stageSnapshots(snapshots)
            pass(fast: fast, full: full)
            return "snapshot refresh"
        case 6...7:
            guard let index = snapshots.indices.randomElement(using: &random) else { return "no snapshot" }
            snapshots[index] = nextPhase(of: snapshots[index])
            full.forgetCardFolders()
            let changed = fast.applyPolledSnapshots(snapshots, songs: songs)
            XCTAssertEqual(changed, full.applyPolledSnapshots(snapshots, songs: songs))
            return "poll"
        case 8:
            guard let single = snapshots.randomElement(using: &random).map({ nextPhase(of: $0) }) else { return "no snapshot" }
            fast.cache(single)
            full.cache(single)
            pass(fast: fast, full: full)
            return "one live snapshot"
        case 9:
            return changeSettings(fast: fast, full: full)
        case 10...11:
            // A Vault operation removes an Active folder or brings it back.
            guard let source = snapshots.randomElement(using: &random)?.transfer?.sourceURL else { return "no snapshot" }
            toggleFolder(source)
            pass(fast: fast, full: full)
            return "Vault move of \(source.lastPathComponent)"
        case 12:
            // Any folder changes on disk; the scan that finds it clears the folders.
            toggleFolder(songs.randomElement(using: &random)!.folderPath)
            fast.forgetCardFolders()
            pass(fast: fast, full: full)
            return "scan"
        default:
            return refreshSettings("tick", fast: fast, full: full)
        }
    }

    private func pass(fast: ArchiveVaultObservation, full: ArchiveVaultObservation) {
        full.forgetCardFolders()
        let changed = fast.rebuildCards(for: songs)
        XCTAssertEqual(changed, full.rebuildCards(for: songs))
    }

    private mutating func replaceSongs(fast: ArchiveVaultObservation, full: ArchiveVaultObservation) -> String {
        let previous = songs
        var replaced: [Song] = []
        for index in songs.indices.shuffled(using: &random).prefix(Int.random(in: 1...3, using: &random)) {
            songs[index].appNote = "note \(random.next())"
            songs[index].virtualTitle = Bool.random(using: &random) ? "Title \(index)" : nil
            songs[index].workflowStatus = [.song, .prod, .done].randomElement(using: &random)!
            replaced.append(songs[index])
        }
        full.forgetCardFolders()
        fast.rebuildCards(replacing: replaced, in: previous, with: songs)
        full.rebuildCards(for: songs)
        return "edit of \(replaced.map(\.originalFolderName))"
    }

    private mutating func changeSettings(fast: ArchiveVaultObservation, full: ArchiveVaultObservation) -> String {
        let song = songs.randomElement(using: &random)!
        switch Int.random(in: 0..<6, using: &random) {
        case 0:
            settings.vault.isEnabled.toggle()
        case 1:
            settings.vault.activeRootID = settings.musicRoots[settings.vault.activeRootID == settings.musicRoots[0].id ? 2 : 0].id
        case 2...3:
            settings.vault.keepLocalPins.pin(KeepLocalPins.Project(songIDs: [song.id], folders: Bool.random(using: &random) ? [song.folderPath] : []))
        default:
            settings.vault.keepLocalPins.unpin(KeepLocalPins.Project(songIDs: [song.id], folders: [song.folderPath]))
        }
        return refreshSettings("settings", fast: fast, full: full)
    }

    private func refreshSettings(_ label: String, fast: ArchiveVaultObservation, full: ArchiveVaultObservation) -> String {
        full.forgetCardFolders()
        let changed = fast.refreshContext(settings: settings, songs: songs)
        XCTAssertEqual(changed, full.refreshContext(settings: settings, songs: songs))
        return label
    }

    private func toggleFolder(_ folder: URL) {
        if (try? FileManager.default.removeItem(at: folder)) == nil {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
    }

    private mutating func randomSnapshots() -> [ProjectVaultRuntimeSnapshot] {
        var kept = snapshots.filter { _ in Bool.random(using: &random) }
        for song in songs.shuffled(using: &random).prefix(Int.random(in: 0...3, using: &random)) {
            // The runtime may spell the source without the link.
            let source = Bool.random(using: &random) ? song.folderPath.resolvingSymlinksInPath() : song.folderPath
            guard var made = try? verifiedCopy(of: song, source: source).0 else { continue }
            if Bool.random(using: &random) { made = nextPhase(of: made) }
            kept.append(made)
        }
        return kept
    }

    /// The same project in another state, sometimes pinned by the runtime.
    private mutating func nextPhase(of snapshot: ProjectVaultRuntimeSnapshot) -> ProjectVaultRuntimeSnapshot {
        var record = snapshot.record
        record.pinned = Int.random(in: 0..<5, using: &random) == 0
        var transfer = snapshot.transfer!
        transfer.plantJournalState([
            .copyingToArchiveStaging, .verifyingArchiveStaging, .archiveVerified, .archiveVerified,
            .archivedLocal, .recoveryRequired, .superseded, .failedRecoverable,
        ].randomElement(using: &random)!)
        // Without its Active folder the project is an archived one.
        if transfer.state == .archivedLocal { record.locations = [] }
        var restore: VaultRestoreRecord?
        if Int.random(in: 0..<4, using: &random) == 0 {
            restore = VaultRestoreRecord(
                projectID: transfer.projectID, archiveGenerationURL: transfer.destinationURL,
                stagingURL: transfer.sourceURL.appendingPathExtension("restoring"), destinationURL: transfer.sourceURL,
                manifest: transfer.manifest!, archiveTransferID: transfer.id,
                phase: [.copyingToActiveStaging, .persistingActiveLocation, .superseded].randomElement(using: &random)!
            )
        }
        return ProjectVaultRuntimeSnapshot(record: record, transfer: transfer, restore: restore)
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
