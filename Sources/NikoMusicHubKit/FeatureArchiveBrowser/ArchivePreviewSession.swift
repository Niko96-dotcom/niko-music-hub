import Combine
import NikoMusicCore
import Foundation

/// App-lifetime playback. Active audio survives browsing; the paused transport follows selection.
@MainActor
final class ArchivePreviewSession: ObservableObject {
    let player: ArchivePreviewPlayer
    @Published private(set) var songID: String? {
        didSet {
            // NMH-042: playback song change changes layout context.
            if oldValue != songID {
                HubAccessibilityAnnouncer.layoutChanged()
            }
        }
    }
    @Published private(set) var songTitle = ""
    @Published private(set) var preview: PreviewCandidate?
    @Published var volume = 0.8 {
        didSet { player.setVolume(volume) }
    }
    @Published private(set) var captureActive = false
    private var observations: Set<AnyCancellable> = []
    /// NMH-137: pauses preview on headphone unplug; never clears the session.
    /// Hide (Cmd-H) keeps playing; capture pause below (NMH-116) is unchanged.
    /// It starts with `openOutputConnection()` or the first loaded preview; the player holds playback
    /// until it observes.
    let routeObserver: ArchivePreviewRouteObserver?
    private var openSongAction: (() -> Void)?
    private var selectedSong: Song?
    private var selectedSongAction: (() -> Void)?

    /// `capture` is the app's recording signal; the session only observes it.
    init(player: ArchivePreviewPlayer = ArchivePreviewPlayer(), capture: AudioCaptureActivity) {
        self.player = player
        let routeObserver = ArchivePreviewRouteObserver(player: player)
        self.routeObserver = routeObserver
        player.prepareOutput = { await routeObserver.start() }
        player.setVolume(volume)
        player.$playbackIntentActive.removeDuplicates().sink { [weak self] playing in
            self?.isPlaying = playing
            if !playing {
                // @Published emits before the player finishes pausing/stopping. Reconcile
                // after that operation, never halfway through an explicit load or compare.
                Task { @MainActor [weak self] in self?.followSelectionIfIdle() }
            }
        }.store(in: &observations)
        capture.$isActive.sink { [weak self] active in
            self?.captureActive = active
            if active { self?.player.pause() }
            else { self?.followSelectionIfIdle() }
        }.store(in: &observations)
    }

    /// Starts the route observer ahead of the first preview, which then finds the audio connection open.
    /// Returns at once: the connection opens off the main thread and allocates no player.
    func openOutputConnection() {
        Task { [routeObserver] in await routeObserver?.start() }
    }

    @Published private(set) var isPlaying = false

    /// The transport as song rows show it, sent once on subscription and then on each change.
    /// `@Published` sends before it stores, so a subscriber uses the sent value, not the session's properties.
    var transportChanges: AnyPublisher<ArchivePreviewTransport, Never> {
        Publishers.CombineLatest3($songID, $isPlaying, $captureActive)
            .map { ArchivePreviewTransport(songID: $0, isPlaying: $1, captureActive: $2) }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    func followSelection(_ song: Song?, openSong: @escaping () -> Void) {
        selectedSong = song
        selectedSongAction = song == nil ? nil : openSong
        followSelectionIfIdle()
    }

    private func followSelectionIfIdle() {
        guard !captureActive, !player.playbackIntentActive, let selectedSong else { return }
        if songID == selectedSong.id, let preview,
           selectedSong.previewCandidates.contains(where: { $0.id == preview.id && $0.modifiedAt == preview.modifiedAt }) {
            // Keep a valid explicit alternate and its paused position. Metadata/rescans
            // can still refresh the title or remove/replace the loaded file.
            songTitle = selectedSong.effectiveDisplayTitle
            openSongAction = selectedSongAction
            return
        }
        guard let candidate = selectedSong.previewCandidates.first(where: { $0.id == selectedSong.mainPreviewCandidateID }) else {
            clearLoadedPreview()
            return
        }
        songID = selectedSong.id
        songTitle = selectedSong.effectiveDisplayTitle
        preview = candidate
        openSongAction = selectedSongAction
        // Selection only binds a URL; it never starts audio or allocates AVPlayer.
        player.forceStop()
        player.bind(url: candidate.filePath)
    }

    func audition(song: Song, candidate: PreviewCandidate? = nil, openSong: @escaping () -> Void) {
        guard !captureActive, let candidate = candidate ?? song.previewCandidates.first(where: { $0.id == song.mainPreviewCandidateID }) else { return }
        if songID == song.id, preview?.id == candidate.id, preview?.modifiedAt == candidate.modifiedAt, player.playbackError == nil {
            toggleLoaded()
            return
        }
        songID = song.id
        songTitle = song.effectiveDisplayTitle
        preview = candidate
        openSongAction = openSong
        player.load(url: candidate.filePath)
    }

    /// Explicit elapsed-time comparison. Alignment is a user decision: edits and
    /// tempo changes can put different musical moments at the same timestamp.
    func compare(song: Song, candidate: PreviewCandidate) {
        guard !captureActive, songID == song.id, preview?.id != candidate.id else { return }
        let position = player.currentTime
        let playing = isPlaying
        preview = candidate
        player.load(url: candidate.filePath, position: position, autoplay: playing)
    }

    func toggle() {
        followSelectionIfIdle()
        toggleLoaded()
    }

    private func toggleLoaded() {
        guard !captureActive, let preview else { return }
        if player.playbackError != nil { player.load(url: preview.filePath) }
        else { player.toggle(at: preview.filePath) }
    }

    func openSong() { openSongAction?() }

    func clear() {
        selectedSong = nil
        selectedSongAction = nil
        clearLoadedPreview()
    }

    private func clearLoadedPreview() {
        player.bind(url: nil)
        songID = nil
        songTitle = ""
        preview = nil
        openSongAction = nil
    }
}

/// The part of the session a song row shows: the song the transport holds, whether it plays, and whether
/// a recording blocks playback. The board's lanes read it as a value, so a session change updates only the
/// rows whose state it changes (a paused transport follows every selection).
struct ArchivePreviewTransport: Equatable {
    var songID: String?
    var isPlaying = false
    var captureActive = false

    /// What the row of the song with `songID` shows.
    func row(for songID: String) -> ArchivePreviewRowState {
        let isLoaded = self.songID == songID
        return ArchivePreviewRowState(isLoaded: isLoaded, isPlaying: isLoaded && isPlaying, captureActive: captureActive)
    }
}

/// One song row's view of the transport.
struct ArchivePreviewRowState: Equatable {
    var isLoaded = false
    var isPlaying = false
    var captureActive = false
}

extension ArchiveLibraryStore {
    func synchronizePreviewSelection() {
        let songID = page.selectedSong?.id
        previewSession.followSelection(page.selectedSong) { [weak self] in
            guard let self, let song = self.songs.first(where: { $0.id == songID }) else { return }
            self.openSongDetail(song)
        }
    }
}
