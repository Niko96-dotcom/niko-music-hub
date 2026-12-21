import AVFoundation
import Combine
import CoreAudio
import Foundation

/// NMH-137: pauses archive preview when the output route disappears (headphone unplug).
///
/// Product decisions (FIX-SPECS NMH-137):
/// - Hide (Cmd-H) intentionally continues playback (production audition). There is no
///   scenePhase hook anywhere in FeatureArchiveBrowser, and none is added here.
/// - Unplug pauses the player but never clears the persistent session (no `stopAll`,
///   `preview` stays non-nil so the transport flips Pause -> Play).
/// - Capture pause stays in `ArchivePreviewSession` (NMH-116); tool switches keep playing.
///
/// macOS notes:
/// - `AVAudioSession` is unavailable on macOS, so `routeChangeNotification` cannot be used.
///   The engine-configuration signal below uses `AVAudioEngineConfigurationChangeNotification`
///   (available since macOS 10.10; no availability guard needed for the 14.2 target).
/// - `ArchivePreviewPlayer` plays via `AVPlayer`, which is not an `AVAudioEngine` client,
///   so the configuration notification alone is not a reliable unplug signal. The CoreAudio
///   default-output-device listeners are the authoritative macOS unplug signal: unplugging
///   headphones reroutes the default output, which fires the properties below.
/// - These OS signals do not distinguish plug from unplug, so any default-output change
///   conservatively pauses (avoiding a surprise speaker blast after an unplug). Plugging
///   headphones in also pausing is the documented trade-off.
@MainActor
final class ArchivePreviewRouteObserver {
    /// Reason for a route change. Only unplug-like disappearances pause.
    enum RouteChangeReason: Equatable, Sendable {
        /// Output device disappeared (headphone unplug). Pauses playback.
        case oldDeviceUnavailable
        /// Any other route event. Ignored; playback continues.
        case other
    }

    private weak var player: ArchivePreviewPlayer?
    private let notificationCenter: NotificationCenter
    private var configurationObservation: AnyCancellable?
    private var installation: Task<Void, Never>?
    /// True once a change of the output device pauses the player.
    private(set) var isObserving = false
    private let listenerQueue = DispatchQueue(label: "com.nikomusichub.archive-preview.route-observer", qos: .userInitiated)

    init(player: ArchivePreviewPlayer, notificationCenter: NotificationCenter = .default) {
        self.player = player
        self.notificationCenter = notificationCenter
    }

    /// Installs the engine-configuration and default-output-device observers and returns when they
    /// are active. Idempotent; they stay for the observer's lifetime.
    ///
    /// The first CoreAudio call of a process connects to the audio server (0.15 to 0.3 s), so the
    /// listeners are added on `listenerQueue`. `AVPlayer` opens the same connection to get ready, so
    /// the first preview starts no later than it would without the wait.
    func start() async {
        if installation == nil {
            configurationObservation = notificationCenter.publisher(for: Notification.Name.AVAudioEngineConfigurationChange)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.handleRouteChange(.oldDeviceUnavailable) }
            let outputChanged: @Sendable () -> Void = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleRouteChange(.oldDeviceUnavailable)
                }
            }
            installation = Task { [weak self, listenerQueue] in
                await withCheckedContinuation { installed in
                    listenerQueue.async {
                        Self.addCoreAudioListener(selector: kAudioHardwarePropertyDefaultOutputDevice, on: listenerQueue, outputChanged)
                        Self.addCoreAudioListener(selector: kAudioHardwarePropertyDefaultSystemOutputDevice, on: listenerQueue, outputChanged)
                        installed.resume()
                    }
                }
                self?.isObserving = true
            }
        }
        await installation?.value
    }

    /// Test hook and signal entry point. Pauses on unplug; never clears the session.
    func handleRouteChange(_ reason: RouteChangeReason) {
        guard reason == .oldDeviceUnavailable else { return }
        player?.pause()
    }

    private nonisolated static func addCoreAudioListener(
        selector: AudioObjectPropertySelector,
        on queue: DispatchQueue,
        _ outputChanged: @escaping @Sendable () -> Void
    ) {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue) { _, _ in
            outputChanged()
        }
    }
}
