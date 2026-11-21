import Foundation

public enum ProjectWorkflowStatus: String, CaseIterable, Codable, Hashable, Sendable {
    case songstarterBeat = "songstarter_beat"
    case song = "song"
    case sessionProd = "session_prod"
    case prod = "prod"
    case waitingFeedback = "waiting_feedback"
    case feedbackTodo = "feedback_todo"
    case done = "done"

    public var displayTitle: String {
        switch self {
        case .songstarterBeat: "Songstarter/Beat"
        case .song: "Song"
        case .sessionProd: "Session Prod"
        case .prod: "Prod"
        case .waitingFeedback: "Waiting Feedback"
        case .feedbackTodo: "Feedback Todo"
        case .done: "Done"
        }
    }

    public var shortTitle: String {
        switch self {
        case .songstarterBeat: "Idea"
        case .song: "Song"
        case .sessionProd: "Session"
        case .prod: "Prod"
        case .waitingFeedback: "Waiting"
        case .feedbackTodo: "Todo"
        case .done: "Done"
        }
    }

    /// 1-based position in the production pipeline (Songstarter → … → Done).
    public var stagePosition: Int {
        (Self.allCases.firstIndex(of: self) ?? 0) + 1
    }

    public static var stageCount: Int {
        allCases.count
    }

    public var searchableText: String {
        switch self {
        case .songstarterBeat: "songstarter beat idea starter"
        case .song: "song"
        case .sessionProd: "session prod session production"
        case .prod: "prod production demo"
        case .waitingFeedback: "waiting feedback waiting on others waiting on people"
        case .feedbackTodo: "feedback todo incorporate feedback to do"
        case .done: "done finished complete"
        }
    }
}

/// One recorded workflow status transition for a song (app-owned; feeds
/// the song detail's status history).
public struct WorkflowStatusChange: Equatable, Sendable, Codable {
    public let songID: String
    public let fromStatus: ProjectWorkflowStatus?
    public let toStatus: ProjectWorkflowStatus?
    public let changedAt: Date

    public init(
        songID: String,
        fromStatus: ProjectWorkflowStatus?,
        toStatus: ProjectWorkflowStatus?,
        changedAt: Date
    ) {
        self.songID = songID
        self.fromStatus = fromStatus
        self.toStatus = toStatus
        self.changedAt = changedAt
    }
}
