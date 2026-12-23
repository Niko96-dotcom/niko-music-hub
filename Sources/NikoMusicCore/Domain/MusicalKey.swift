import Foundation

/// One of the 24 major and minor keys.
public struct MusicalKey: Equatable, Hashable, Sendable {
    public enum Mode: Int, Sendable { case major, minor }

    /// 0 is C, 11 is B.
    public let tonic: Int
    public let mode: Mode

    public init(tonic: Int, mode: Mode) {
        self.tonic = ((tonic % 12) + 12) % 12
        self.mode = mode
    }

    /// The key of the other mode with the same seven notes: A minor for C major.
    public var relative: MusicalKey {
        switch mode {
        case .major: MusicalKey(tonic: tonic + 9, mode: .minor)
        case .minor: MusicalKey(tonic: tonic + 3, mode: .major)
        }
    }

    public var name: String {
        switch mode {
        case .major: "\(["C", "Db", "D", "Eb", "E", "F", "F#", "G", "Ab", "A", "Bb", "B"][tonic]) major"
        case .minor: "\(["C", "C#", "D", "Eb", "E", "F", "F#", "G", "G#", "A", "Bb", "B"][tonic]) minor"
        }
    }
}
