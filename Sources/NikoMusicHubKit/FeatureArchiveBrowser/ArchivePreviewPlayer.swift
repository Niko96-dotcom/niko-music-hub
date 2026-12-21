import AVFoundation
import NikoMusicCore
import SwiftUI

@MainActor
final class ArchivePreviewPlayer: ObservableObject {
    typealias MetadataRevisionLoader = @Sendable (URL) async -> Date?

    /// The play position lives on its own object: it changes ten times a second while
    /// a preview plays, and a publish here would re-render every view that observes the
    /// player, the whole archive browser included. Read it through `currentTime`;
    /// observe `position` only in the view that shows it.
    let position = ArchivePreviewPosition()
    var currentTime: Double { position.seconds }
    @Published private(set) var duration: Double = 0
    @Published private(set) var hookTime: Double?
    @Published private(set) var activeURL: URL?

    /// Awaited once, from the first `AVPlayer` on: no audio starts before it returns. The session
    /// starts its output-route observer here.
    var prepareOutput: (@MainActor () async -> Void)?
    private var outputPreparation: Task<Void, Never>?
    private var isOutputPrepared = false

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var hookSeekPending = false
    /// A hook discovered after play starts may still be applied, but only for the exact
    /// play request that asked for it. Pausing, stopping, or manually scrubbing revokes it.
    @Published private(set) var playbackIntentActive = false
    @Published private(set) var playbackError: String?
    @Published private(set) var isLoading = false
    private var statusObservation: NSKeyValueObservation?
    private var pendingStart: Double?
    /// Counts `stop()`s: a time-observer tick or seek completion of a released player
    /// carries an older generation.
    private(set) var requestGeneration: UInt64 = 0
    /// The number of the latest transport seek (`seek(to:)`, the hook seek) until its
    /// completion handler runs. Until then a time-observer tick can carry a time from
    /// before the seek, so `receivePlaybackTick` ignores every tick while one is set.
    private var seekInFlight: UInt64?
    private var seekCount: UInt64 = 0
    private var startSeekToken: UInt64 = 0
    private var volume: Float = 1
    /// The metadata warm-up. Readable so a test can await a warm-up to its end.
    private(set) var prepareTask: Task<Void, Never>?
    private let metadataRevisionLoader: MetadataRevisionLoader

    /// Shared hook/duration caches so list + detail don't re-scan the same mixdown.
    /// Both are bounded FIFO maps: auditioning many distinct files evicts the
    /// oldest-inserted entry instead of growing without bound. Lookups stay O(1);
    /// eviction work happens only on insert, never on lookup.
    internal static let metadataCacheLimit = 512
    private static var hookCache: [String: CachedTime] = [:]
    private static var durationCache: [String: CachedTime] = [:]
    private static var hookInsertionOrder: [String] = []
    private static var durationInsertionOrder: [String] = []

    private struct CachedTime {
        let modifiedAt: Date
        let value: Double
    }

    init() {
        metadataRevisionLoader = Self.defaultMetadataRevisionLoader
    }

    init(metadataRevisionLoader: @escaping MetadataRevisionLoader) {
        self.metadataRevisionLoader = metadataRevisionLoader
    }

    static func clearMetadataCaches() {
        hookCache.removeAll()
        durationCache.removeAll()
        hookInsertionOrder.removeAll()
        durationInsertionOrder.removeAll()
    }

    static func invalidateMetadataCaches(for url: URL) {
        let key = url.standardizedFileURL.path
        hookCache.removeValue(forKey: key)
        durationCache.removeValue(forKey: key)
        // Invalidations are rare (never on lookup); keep the order queues exact.
        hookInsertionOrder.removeAll { $0 == key }
        durationInsertionOrder.removeAll { $0 == key }
    }

    /// Test seams for the bounded-cache contract. Internal (not public product API):
    /// they exercise cap, FIFO eviction, and revision validation without audio I/O.
    internal static var cachedHookEntryCountForTests: Int { hookCache.count }
    internal static var cachedDurationEntryCountForTests: Int { durationCache.count }
    internal static func storeCachedHookForTests(_ value: Double, url: URL, modifiedAt: Date) {
        store(value, for: url, modifiedAt: modifiedAt, in: &hookCache, order: &hookInsertionOrder)
    }
    internal static func storeCachedDurationForTests(_ value: Double, url: URL, modifiedAt: Date) {
        store(value, for: url, modifiedAt: modifiedAt, in: &durationCache, order: &durationInsertionOrder)
    }
    internal static func cachedHookForTests(url: URL, modifiedAt: Date) -> Double? {
        cachedValue(in: hookCache, url: url, modifiedAt: modifiedAt)
    }
    internal static func cachedDurationForTests(url: URL, modifiedAt: Date) -> Double? {
        cachedValue(in: durationCache, url: url, modifiedAt: modifiedAt)
    }

    private static func cachedValue(
        in cache: [String: CachedTime],
        url: URL,
        modifiedAt: Date
    ) -> Double? {
        let key = url.standardizedFileURL.path
        guard let entry = cache[key], entry.modifiedAt == modifiedAt else { return nil }
        return entry.value
    }

    private static func store(
        _ value: Double,
        for url: URL,
        modifiedAt: Date,
        in cache: inout [String: CachedTime],
        order: inout [String]
    ) {
        let key = url.standardizedFileURL.path
        if cache[key] == nil {
            order.append(key)
        }
        cache[key] = CachedTime(modifiedAt: modifiedAt, value: value)
        while cache.count > metadataCacheLimit, !order.isEmpty {
            let oldest = order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }

    /// A missing revision is intentionally not represented by a sentinel date. Treating an
    /// unavailable stat as a cache revision would allow stale archive metadata to become valid.
    private static let defaultMetadataRevisionLoader: MetadataRevisionLoader = { url in
        let standard = url.standardizedFileURL
        return await Task.detached(priority: .utility) {
            guard let values = try? standard.resourceValues(forKeys: [.contentModificationDateKey]),
                  let modifiedAt = values.contentModificationDate else {
                return nil
            }
            return modifiedAt
        }.value
    }

    func isPlaying(_ url: URL?) -> Bool {
        guard let url, let player, activeURL == url else { return false }
        return player.timeControlStatus == .playing
    }

    /// Lightweight bind for list rows — no AVPlayer, no hook scan, and no filesystem
    /// metadata read until a background warmup explicitly asks for one. Cached metadata
    /// is intentionally withheld here: a same-path render can have been overwritten since
    /// its cache entry was stored, and an immediate play must never seek using stale data.
    func bind(url: URL?) {
        guard let url else {
            stop()
            return
        }
        if activeURL == url { return }
        stop()
        activeURL = url
        duration = 0
        hookTime = nil
        position.seconds = 0
        hookSeekPending = true
        playbackIntentActive = false
    }

    /// Detail-view metadata warmup. This deliberately avoids constructing an AVPlayer or
    /// running hook analysis: both can trigger expensive audio-file work and must stay off
    /// the first rendered frame of a song detail view.
    func prefetch(url: URL?) {
        guard let url else {
            stop()
            return
        }
        bind(url: url)
        scheduleMetadataWarmup(for: url, includesHook: false)
    }

    /// Allocates playback resources only for an explicit transport action. Duration is warmed
    /// in the background; hook analysis waits until playback is requested.
    func prepare(url: URL?) {
        guard let url else {
            stop()
            return
        }
        if activeURL != url {
            bind(url: url)
        }
        if player != nil { return }
        ensurePlayer(for: url)
        position.seconds = 0
        hookSeekPending = true
        playbackIntentActive = false
        scheduleMetadataWarmup(for: url, includesHook: false)
    }

    private func scheduleMetadataWarmup(
        for url: URL,
        seekToHookIfIdle: Bool = false,
        includesHook: Bool
    ) {
        prepareTask?.cancel()
        prepareTask = Task { [weak self] in
            await self?.warmMetadata(
                for: url,
                seekToHookIfIdle: seekToHookIfIdle,
                includesHook: includesHook
            )
        }
    }

    func toggle(at url: URL?) {
        guard let url else { return }
        if activeURL != url || player == nil {
            prepare(url: url)
        }
        guard let player else { return }

        // AVPlayer can still be buffering when the user taps pause. Intent, rather than only
        // timeControlStatus, makes that second tap cancel both playback and a pending hook seek.
        if playbackIntentActive || isPlaying(url) {
            playbackIntentActive = false
            player.pause()
            return
        }

        if duration > 0, currentTime >= duration - 0.02 {
            seek(to: 0, url: url)
        }
        playbackIntentActive = true

        // Play immediately — do not synchronously stat the file or seek from an
        // unvalidated cache entry. The warmup validates its revision off-main and
        // applies the hook only while this fresh play is still at its start.
        scheduleMetadataWarmup(for: url, seekToHookIfIdle: true, includesHook: true)
        startPlaybackIfReady()
    }

    func seek(to seconds: Double, url: URL?) {
        guard seconds.isFinite, let url else { return }
        if activeURL != url || player == nil {
            prepare(url: url)
        }
        guard activeURL == url, let player else { return }
        hookSeekPending = false
        let upper = duration > 0 ? duration : seconds + 1
        let clamped = min(max(0, seconds), upper)
        if isLoading {
            // The start seek owns the player until loading ends. Retarget it so readiness
            // and the autoplay intent survive a skip made while the preview still loads.
            pendingStart = clamped
            position.seconds = clamped
            resolvePendingStart()
            return
        }
        pendingStart = nil
        seekPlayer(player, to: clamped, exact: false)
        position.seconds = clamped
    }

    /// Starts a transport seek and holds the time-observer ticks until it completes, so
    /// a tick sampled before the seek cannot set the position back (or, near the end,
    /// trip the auto-pause). A newer seek or `stop()` supersedes the hold of an older one.
    ///
    /// The hold drops the seek's own time-jump tick too (AVPlayer sends it before the
    /// completion), and after a seek to the end no tick follows. So the completion of the
    /// latest seek clears the hold and evaluates the player's real time once, as a tick:
    /// the position shows where the seek landed, and a seek to the end auto-pauses.
    private func seekPlayer(_ player: AVPlayer, to seconds: Double, exact: Bool) {
        seekCount &+= 1
        let seek = seekCount
        seekInFlight = seek
        let generation = requestGeneration
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        // AVPlayer calls the handler once, `finished == false` when a newer seek or the
        // player's release interrupts it; the thread is not specified.
        let completion: @Sendable (Bool) -> Void = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.seekInFlight == seek, self.requestGeneration == generation else { return }
                self.seekInFlight = nil
                guard let landed = self.player?.currentTime() else { return }
                self.receivePlaybackTick(at: CMTimeGetSeconds(landed), requestGeneration: generation)
            }
        }
        if exact {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: completion)
        } else {
            player.seek(to: time, completionHandler: completion)
        }
    }

    /// Explicit auditioning starts from zero; Compare carries a timestamp. Readiness,
    /// cancellation and clamping belong to the engine, not to a particular view.
    func load(url: URL, position: Double = 0, autoplay: Bool = true) {
        stop()
        bind(url: url)
        prepare(url: url)
        playbackError = nil
        pendingStart = max(0, position.isFinite ? position : 0)
        hookSeekPending = false
        playbackIntentActive = autoplay
        isLoading = true
        resolvePendingStart()
    }

    func pause() {
        playbackIntentActive = false
        player?.pause()
    }

    func setVolume(_ value: Double) {
        volume = Float(min(max(value, 0), 1))
        player?.volume = volume
    }

    private func resolvePendingStart() {
        guard let item = playerItem, let player else { return }
        if item.status == .failed {
            playbackError = item.error?.localizedDescription ?? "This preview could not be opened."
            isLoading = false
            pause()
            return
        }
        guard item.status == .readyToPlay, let start = pendingStart else { return }
        pendingStart = nil
        let seconds = item.duration.seconds
        if seconds.isFinite, seconds > 0 { duration = seconds }
        let target = duration > 0 ? min(start, duration) : start
        position.seconds = target
        let generation = requestGeneration
        startSeekToken &+= 1
        let token = startSeekToken
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                // A retargeted start seek supersedes this one; only the latest ends loading.
                guard let self, self.requestGeneration == generation, self.startSeekToken == token else { return }
                self.isLoading = false
                if finished { self.startPlaybackIfReady() }
            }
        }
    }

    /// The only call of `AVPlayer.play()`. A play request that comes before the start seek or
    /// `prepareOutput` has finished keeps its intent; the end of each calls here again.
    private func startPlaybackIfReady() {
        guard playbackIntentActive, !isLoading, isOutputPrepared else { return }
        player?.play()
    }

    private func prepareOutputOnce() {
        guard outputPreparation == nil else { return }
        guard let prepareOutput else {
            isOutputPrepared = true
            return
        }
        outputPreparation = Task { [weak self] in
            await prepareOutput()
            self?.isOutputPrepared = true
            self?.startPlaybackIfReady()
        }
    }

    var hasPlayer: Bool { player != nil }

    /// True once AVPlayer was told to play, also while it still buffers.
    var hasStartedOutput: Bool { (player?.rate ?? 0) != 0 }

    func seekRelative(_ delta: Double, url: URL?) {
        seek(to: currentTime + delta, url: url)
    }

    var playbackProgress: Double {
        guard duration > 0 else { return 0 }
        return min(max(currentTime / duration, 0), 1)
    }

    func pauseIfPlaying(url: URL?) {
        guard let url, activeURL == url else { return }
        playbackIntentActive = false
        guard isPlaying(url) else { return }
        player?.pause()
    }

    func stopIfPlaying(url: URL?) {
        guard activeURL == url, hasPlaybackResources else { return }
        stop()
    }

    /// Releases a prepared or playing player before the session binds another URL.
    ///
    /// A bound URL without AVFoundation state is intentionally retained: resetting it would
    /// publish to every view that observes the player while nothing is audible.
    func forceStop() {
        guard hasPlaybackResources else { return }
        stop()
    }

    private var hasPlaybackResources: Bool {
        player != nil || playerItem != nil || timeObserver != nil || prepareTask != nil
    }

    private func ensurePlayer(for url: URL) {
        if player != nil, activeURL == url { return }
        prepareOutputOnce()
        let item = AVPlayerItem(url: url)
        playerItem = item
        player = AVPlayer(playerItem: item)
        player?.volume = volume
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.resolvePendingStart() }
        }
        installTimeObserver()
    }

    private func warmMetadata(
        for url: URL,
        seekToHookIfIdle: Bool = false,
        includesHook: Bool
    ) async {
        guard !Task.isCancelled else { return }
        // File revision reads can block on cloud-backed archive roots. Do them in the
        // background, never as part of mounting a detail or alternate-preview row.
        guard let modifiedAt = await metadataRevisionLoader(url) else { return }
        guard !Task.isCancelled, activeURL == url else { return }

        let cachedHook = Self.cachedValue(in: Self.hookCache, url: url, modifiedAt: modifiedAt)
        let cachedDuration = Self.cachedValue(in: Self.durationCache, url: url, modifiedAt: modifiedAt)
        let needsHook = includesHook && cachedHook == nil
        let needsDuration = cachedDuration == nil

        guard needsHook || needsDuration else {
            applyMetadata(
                duration: cachedDuration,
                hook: cachedHook,
                seekToHookIfIdle: seekToHookIfIdle,
                includesHook: includesHook
            )
            return
        }

        async let hookResult: TimeInterval? = needsHook
            ? PreviewHookLocator.hookStartSeconds(for: url)
            : nil
        async let durationResult: Double? = needsDuration
            ? loadDuration(for: url)
            : nil

        let (hook, loadedDuration) = await (hookResult, durationResult)
        guard !Task.isCancelled, activeURL == url else { return }

        // The file can be replaced while AVFoundation is reading it. Never publish or cache
        // results from the old revision; the next explicit warmup will analyze the replacement.
        guard let completedModifiedAt = await metadataRevisionLoader(url),
              completedModifiedAt == modifiedAt else { return }
        guard !Task.isCancelled, activeURL == url else { return }

        if cachedDuration == nil, let loadedDuration {
            Self.store(loadedDuration, for: url, modifiedAt: modifiedAt, in: &Self.durationCache, order: &Self.durationInsertionOrder)
        }
        if cachedHook == nil, let hook {
            Self.store(hook, for: url, modifiedAt: modifiedAt, in: &Self.hookCache, order: &Self.hookInsertionOrder)
        }
        applyMetadata(
            duration: cachedDuration ?? loadedDuration,
            hook: cachedHook ?? hook,
            seekToHookIfIdle: seekToHookIfIdle,
            includesHook: includesHook
        )
    }

    private func applyMetadata(
        duration: Double?,
        hook: TimeInterval?,
        seekToHookIfIdle: Bool,
        includesHook: Bool
    ) {
        self.duration = duration ?? 0
        hookTime = hook
        if includesHook, let hook {
            // A cached hook is usable only after revision validation. It may arrive after
            // playback has advanced; explicit intent, rather than elapsed time, decides
            // whether it still belongs to the user's current transport request.
            applyHook(hook, seekToHookIfIdle: seekToHookIfIdle)
        } else if includesHook, hook == nil {
            hookSeekPending = false
        }
    }

    private func applyHook(_ hook: TimeInterval, seekToHookIfIdle: Bool) {
        hookTime = hook
        if seekToHookIfIdle, playbackIntentActive, hookSeekPending {
            seekToHook(hook)
        }
    }

    private func loadDuration(for url: URL) async -> Double? {
        let standard = url.standardizedFileURL
        return await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: standard)
            if let loaded = try? await asset.load(.duration).seconds,
               loaded.isFinite,
               loaded > 0 {
                return loaded
            }
            return nil
        }.value
    }

    private func seekToHook(_ hook: TimeInterval) {
        guard let player else { return }
        seekPlayer(player, to: hook, exact: true)
        position.seconds = hook
        hookSeekPending = false
    }

    private func stop() {
        requestGeneration &+= 1
        pendingStart = nil
        seekInFlight = nil
        statusObservation = nil
        playbackError = nil
        isLoading = false
        prepareTask?.cancel()
        prepareTask = nil
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player?.pause()
        player = nil
        playerItem = nil
        if activeURL != nil {
            activeURL = nil
        }
        if currentTime != 0 {
            position.seconds = 0
        }
        if duration != 0 {
            duration = 0
        }
        if hookTime != nil {
            hookTime = nil
        }
        hookSeekPending = false
        playbackIntentActive = false
    }

    private func installTimeObserver() {
        guard let player else { return }
        let generation = requestGeneration
        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        // The queue is main, so the tick is handled in its own main-queue turn, in order
        // with the seeks; a hop through a `Task` would let a tick land after a later seek.
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = CMTimeGetSeconds(time)
            MainActor.assumeIsolated {
                self?.receivePlaybackTick(at: seconds, requestGeneration: generation)
            }
        }
    }

    /// One time-observer tick of the player of `generation`. Ignored for a released
    /// player, while the start seek loads, and while a transport seek is in flight
    /// (`seekInFlight`): such a tick can carry the time from before the seek.
    func receivePlaybackTick(at seconds: Double, requestGeneration generation: UInt64) {
        guard seconds.isFinite, requestGeneration == generation, !isLoading, seekInFlight == nil else { return }
        position.seconds = seconds
        if duration > 0, seconds >= duration - 0.02, playbackIntentActive {
            pause()
        }
    }
}

/// The preview's play position, apart from the player so that only the views showing
/// the position follow its ten-a-second changes (`ArchivePreviewPlayer.position`).
@MainActor
final class ArchivePreviewPosition: ObservableObject {
    @Published fileprivate(set) var seconds: Double = 0
}
