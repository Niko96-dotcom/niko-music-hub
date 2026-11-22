import NikoMusicHubKit
import Foundation

/// Tests plant and read Keep Local keys in the form settings store them, the array older builds wrote,
/// through the settings codec. The raw set is private to `KeepLocalPins` (docs/architecture.md, Keep Local pins); product code asks
/// `contains`, `pin` and `unpin`.
extension KeepLocalPins {
    package init(storedForm keys: Set<String>) {
        self = try! JSONDecoder().decode(KeepLocalPins.self, from: JSONEncoder().encode(keys))
    }

    package var storedForm: Set<String> {
        get { try! JSONDecoder().decode(Set<String>.self, from: JSONEncoder().encode(self)) }
        set { self = KeepLocalPins(storedForm: newValue) }
    }
}
