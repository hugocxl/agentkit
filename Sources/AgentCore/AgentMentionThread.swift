/// A conversation the host makes available as composer context.
public struct AgentMentionThread: Sendable {
    /// Identifies the conversation.
    public var id: String
    /// The name shown in the completion list.
    public var title: String
    /// The text the prompt carries when it mentions the conversation.
    public var context: String
    /// A mentionable conversation.
    public init(id: String, title: String, context: String) {
        self.id = id; self.title = title; self.context = context
    }
}
