import Foundation

/// The one place that vouches for a `FileManager` shared across threads.
///
/// Apple documents `FileManager`'s methods as safe to call from several threads. The SDK still marks the
/// `Sendable` conformance unavailable, because a file manager can carry a `delegate` that it calls back. No
/// code in this package sets a `FileManager` delegate, so sharing one is safe while that stays true. A test
/// that injects a `FileManager` subclass must keep that subclass safe to call from several threads.
///
/// A type that holds a file manager marks that one property with this wrapper instead of marking the whole
/// type `@unchecked Sendable`, so the compiler still checks every other member:
///
/// ```swift
/// @SendableFileManager private var fileManager: FileManager
/// init(fileManager: FileManager = .default) { _fileManager = SendableFileManager(fileManager) }
/// ```
///
/// An actor that keeps a plain `FileManager` wraps it as `SendableFileManager(fileManager)` to hand it to a
/// `@Sendable` closure or a detached task, and reads it back through `value`.
///
/// `UncheckedSendableSourceTests` (RepoRuleTests) lists every `@unchecked Sendable` that stays, with its reason.
@propertyWrapper
public struct SendableFileManager: @unchecked Sendable {
    public let value: FileManager

    public var wrappedValue: FileManager { value }

    public init(_ value: FileManager) {
        self.value = value
    }
}
