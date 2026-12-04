import AgentCore
import Foundation

/// How much of the agent's work a conversation shows. Approvals, questions, errors, plans
/// and task lists always show, whichever is chosen; so does everything while Find is open.
public enum AgentToolCallVisibility: String, CaseIterable, Sendable {
    /// Every tool call and the work folded under finished turns.
    case all
    /// A call shows while it runs and stays only if it failed.
    case hideSuccessful
    /// No tool calls or thinking; the working line says the agent is busy.
    case hideAll
    /// Also hides the agent's notes along the way: each prompt, then the turn's final reply once it ends.
    case zen

    public var title: String {
        switch self {
        case .all: return "Show All"
        case .hideSuccessful: return "Hide Successful"
        case .hideAll: return "Hide All"
        case .zen: return "Zen"
        }
    }

    /// The choice for every conversation in this app, remembered across launches like
    /// other per-device preferences. Setting it updates open conversations.
    @MainActor public static var current: AgentToolCallVisibility {
        get { defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .all }
        set {
            guard newValue != current else { return }
            defaults.set(newValue.rawValue, forKey: key)
            NotificationCenter.default.post(name: .agentToolCallVisibilityDidChange, object: nil)
        }
    }

    nonisolated(unsafe) static var defaults: UserDefaults = .standard
    static let key = "AgentKit.toolCallVisibility"

    /// The items to show of `items`, whose turns are `turns`.
    @MainActor func filter(_ items: [AgentChatItem], turns: [AgentChatTurn]) -> [AgentChatItem] {
        guard self != .all else { return items }
        var finished: Set<String> = []
        for turn in turns where turn.completedAt != nil { finished.insert(turn.userItemID) }
        // In Zen, a finished turn keeps its last reply; a running one, none yet.
        var finalReplies: Set<String> = []
        if self == .zen {
            var turn: String?
            var last: String?
            func close() { if let turn, finished.contains(turn), let last { finalReplies.insert(last) } }
            for item in items {
                if item.kind == .user { close(); turn = item.id; last = nil }
                else if item.kind == .assistant { last = item.id }
            }
            close()
        }
        var turn: String?
        return items.filter { item in
            if item.kind == .user { turn = item.id; return true }
            // Replies before the first prompt, such as a greeting, aren't notes along the way.
            if self == .zen, item.kind == .assistant, turn != nil { return finalReplies.contains(item.id) }
            guard item.kind == .tool else { return true }
            let type = item.workContext?.itemType ?? ""
            if type == "reasoning" { return self == .hideSuccessful }
            guard AgentWorkPresentation.isToolCall(item) else { return true }
            let status = AgentToolRowPresentation.status(item)
            if AgentToolRowPresentation.indicatesFailure(item.tool, status: status) { return true }
            guard self == .hideSuccessful else { return false }
            return status == .running || status == .queued
        }
    }
}

public extension Notification.Name {
    /// Posted when `AgentToolCallVisibility.current` changes.
    static let agentToolCallVisibilityDidChange = Notification.Name("AgentKit.toolCallVisibilityDidChange")
}
