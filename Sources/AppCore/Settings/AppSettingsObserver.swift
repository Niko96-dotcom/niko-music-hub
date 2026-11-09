import Combine
import Foundation

/// Observable mirror of the persisted `AppSettings`.
///
/// `SettingsStore` is load/save only; views that showed a setting used to
/// snapshot it in `onAppear`, which runs once for cached tool panes, so a
/// change made in Settings never reached an already-mounted tool. This object
/// is the single observable source: it loads once and follows the store's
/// change stream on the main thread.
///
/// `@unchecked`: `settings` changes only on the main queue (the subscription receives on
/// `DispatchQueue.main`), and `subscription` is set only in `init`.
public final class AppSettingsObserver: ObservableObject, @unchecked Sendable {
    @Published public private(set) var settings: AppSettings

    private var subscription: AnyCancellable?

    public init(store: any SettingsStore) {
        settings = Self.stored(in: store, else: .default)
        subscription = store.settingsChanges
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sent in
                // A store sends outside its lock, so the notice of an older save can come after a
                // newer one's. Read what is stored now: the mirror ends on the last save.
                guard let self else { return }
                let current = Self.stored(in: store, else: sent)
                guard current != self.settings else { return }
                self.settings = current
            }
    }

    /// Display mirror: unreadable settings show `fallback`; every write loads with `try` itself.
    private static func stored(in store: any SettingsStore, else fallback: AppSettings) -> AppSettings {
        (try? store.loadSettings()) ?? fallback
    }
}
