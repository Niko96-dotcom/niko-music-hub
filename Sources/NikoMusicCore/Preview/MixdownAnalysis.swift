import Darwin
import Foundation

/// The tempo and key of a song, from its mixdown and its project. What the app is not sure of is `nil`.
///
/// The mixdown is always the witness. The project file helps when it fits what is heard; a song folder can
/// hold projects of other songs, so its word alone counts for nothing.
public struct MixdownAnalysis: Equatable, Sendable {
    public struct Finding<Value: Equatable & Sendable>: Equatable, Sendable {
        public let value: Value
        /// The project file fits: the same tempo, or a scale of the same seven notes. Otherwise the value is an estimate.
        public let isConfirmedByProject: Bool

        public init(_ value: Value, isConfirmedByProject: Bool) {
            self.value = value
            self.isConfirmedByProject = isConfirmedByProject
        }
    }

    /// In beats per minute.
    public let tempo: Finding<Double>?
    public let key: Finding<MusicalKey>?

    public init(tempo: Finding<Double>?, key: Finding<MusicalKey>?) {
        self.tempo = tempo
        self.key = key
    }

    /// Reads the whole mixdown, which takes about half a second. `nil` when it cannot be read or the task was cancelled.
    public init?(mixdown: URL, project: URL? = nil) {
        guard let audio = MixdownAudio(url: mixdown) else { return nil }
        let project = project.flatMap { Self.isOnThisMac($0) ? $0 : nil }
        let tempo = MixdownOnsets(audio).flatMap(MixdownTempo.init)
        let key = MixdownPitches(audio).flatMap(MixdownKey.init)
        self.init(tempo: tempo.flatMap { Self.finding($0, projectTempo: project.flatMap(ProjectTempoReader.tempo)) },
                  key: key.flatMap { Self.finding($0, projectKey: project.flatMap(ProjectKeyReader.key)) })
        guard !Task.isCancelled else { return nil }
    }

    /// The project's tempo when the strongest pulse of the song is that tempo, its double or its half. The pulse
    /// is exact to 0.05 %, so a mixdown made before the project got a slightly other tempo does not fit.
    static func finding(_ heard: MixdownTempo, projectTempo: Double?) -> Finding<Double>? {
        let best = heard.best
        if let projectTempo, [1, 2, 0.5].contains(where: { abs(best.bpm / (projectTempo * $0) - 1) <= 0.002 }) {
            return Finding(projectTempo, isConfirmedByProject: true)
        }
        return best.probability >= MixdownTempo.sureProbability ? Finding(best.bpm, isConfirmedByProject: false) : nil
    }

    static func finding(_ heard: MixdownKey, projectKey: MusicalKey?) -> Finding<MusicalKey>? {
        let best = (projectKey.map(heard.considering) ?? heard).best
        guard best.probability >= MixdownKey.sureProbability else { return nil }
        return Finding(best.key, isConfirmedByProject: best.key == projectKey || best.key == projectKey?.relative)
    }

    /// Reading a project that lies only in the cloud would download it.
    private static func isOnThisMac(_ url: URL) -> Bool {
        var info = stat()
        return stat(url.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) == 0
    }
}
