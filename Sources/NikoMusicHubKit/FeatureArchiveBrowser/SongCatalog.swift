import Foundation
import NikoMusicCore

/// The songs the archive browser holds: the scan baseline and the visible list,
/// with an id index of the visible list. A value with no I/O and no Vault
/// knowledge; `ArchiveLibraryStore.applyCatalogEdit(_:)` is its only writer.
///
/// Every edit reports what it changed (`SongCatalogChange`), so the view model
/// runs the follow-up work of a change in one place. Equal lists stay as held:
/// an unchanged 10,000-song rescan keeps one copy of the catalog and reports
/// an empty change.
struct SongCatalog: Sendable {
    /// What the scan or the cached index found, without archived Vault paths.
    /// The index persist writes this list.
    private(set) var scanned: [Song] = []
    /// The baseline plus archive-only Vault projections when they are shown.
    private(set) var visible: [Song] = []
    /// O(1) lookup into `visible`: the last index of each id. An edit of a song keeps it,
    /// so it does not copy a 10,000-song table.
    private var visibleIndexByID: [String: Int] = [:]

    func song(id: String) -> Song? {
        visibleIndexByID[id].map { visible[$0] }
    }

    var visibleIDsAreUnique: Bool { visible.count == visibleIndexByID.count }

    /// The incoming songs that are new or differ from the visible song with the same id.
    func changedSongs(in incoming: [Song]) -> [Song] {
        incoming.songsDiffering { song(id: $0) }
    }

    /// Unique by id, with every unchanged song sharing the held baseline value,
    /// so a rescan that finds nothing new does not keep a second copy.
    func sharingHeldValues(_ incoming: [Song]) -> [Song] {
        SongCatalogDeduplicator.sharingUnchangedValues(SongCatalogDeduplicator.uniqueByID(incoming), from: scanned)
    }

    /// The baseline with `song` added: in place of a song with the same id, or
    /// appended, with the baseline then sorted by display title (New Song).
    func scannedAdding(_ song: Song) -> [Song] {
        var baseline = scanned
        if let index = baseline.firstIndex(where: { $0.id == song.id }) {
            baseline[index] = song
        } else {
            baseline.append(song)
            baseline.sort {
                $0.effectiveDisplayTitle.localizedCaseInsensitiveCompare($1.effectiveDisplayTitle) == .orderedAscending
            }
        }
        return baseline
    }

    /// Replaces both lists. A list equal to the held one stays as held.
    mutating func replaceAll(scanned newScanned: [Song], visible newVisible: [Song]) -> SongCatalogChange {
        var change = SongCatalogChange()
        if !newScanned.equalsConcurrently(scanned) {
            change.scannedChanged = true
            scanned = newScanned
        }
        if !newVisible.equalsConcurrently(visible) {
            change.visibleChanged = true
            // Only songs held before can have changed; new songs are not listed, so
            // a first load of 10,000 songs builds no list at all.
            if !visible.isEmpty {
                change.changed = changedSongs(in: newVisible).compactMap { next in
                    song(id: next.id).map { SongCatalogChange.ChangedSong(before: $0, after: next) }
                }
            }
            let nextIndexByID = Dictionary(
                newVisible.indices.map { (newVisible[$0].id, $0) }, uniquingKeysWith: { _, latest in latest }
            )
            change.removed = visible.filter { nextIndexByID[$0.id] == nil }
            visible = newVisible
            visibleIndexByID = nextIndexByID
        }
        return change
    }

    /// Replaces songs by id in both lists. A song the visible list does not hold
    /// stays out of it. A song the baseline lacks is appended to it, unless
    /// `isArchiveOnly` says it is a Vault projection, which never joins the baseline.
    mutating func replace(_ songs: [Song], isArchiveOnly: (Song) -> Bool) -> SongCatalogChange {
        var change = SongCatalogChange()
        // With no archived project shown both lists are one array: one edit serves both and
        // keeps them one, instead of leaving two copies of 10,000 songs.
        if scanned.sharesStorage(with: visible), visibleIDsAreUnique,
           songs.allSatisfy({ visibleIndexByID[$0.id] != nil }) {
            scanned = []
            for song in songs {
                guard let index = visibleIndexByID[song.id], visible[index] != song else { continue }
                change.changed.append(SongCatalogChange.ChangedSong(before: visible[index], after: song))
                visible[index] = song
            }
            scanned = visible
            change.scannedChanged = !change.changed.isEmpty
            change.visibleChanged = change.scannedChanged
            return change
        }
        for song in songs {
            if let held = self.song(id: song.id), held != song,
               let index = visible.index(ofSongWithID: song.id) {
                change.visibleChanged = true
                change.changed.append(SongCatalogChange.ChangedSong(before: held, after: song))
                visible[index] = song
                visibleIndexByID[song.id] = index
            }
            if let index = scanned.index(ofSongWithID: song.id) {
                if scanned[index] != song {
                    change.scannedChanged = true
                    scanned[index] = song
                }
            } else if !isArchiveOnly(song) {
                change.scannedChanged = true
                scanned.append(song)
            }
        }
        return change
    }

    mutating func removeAll() -> SongCatalogChange {
        var change = SongCatalogChange()
        change.scannedChanged = !scanned.isEmpty
        change.visibleChanged = !visible.isEmpty
        change.removed = visible
        scanned = []
        visible = []
        visibleIndexByID = [:]
        return change
    }
}

/// What one catalog edit changed.
struct SongCatalogChange: Equatable, Sendable {
    struct ChangedSong: Equatable, Sendable {
        /// The visible song before the edit.
        let before: Song
        let after: Song
    }

    var scannedChanged = false
    var visibleChanged = false
    /// Visible songs the catalog held before the edit and that now differ, in
    /// visible-list order. Songs new to the catalog are not listed.
    var changed: [ChangedSong] = []
    /// Songs the visible list held before the edit and no longer holds, with
    /// their old values (per-song caches are keyed by id and by project path).
    var removed: [Song] = []

    var isEmpty: Bool { !scannedChanged && !visibleChanged }
}
