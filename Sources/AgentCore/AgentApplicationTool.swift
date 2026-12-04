import Foundation

/// A named application operation exposed to the model as a JSON Schema function.
public struct AgentToolDefinition: Sendable, Hashable, Codable {
    /// The name the model calls the tool by; keep it unique among the tools offered together.
    public var name: String
    /// What the tool does and when to use it, written for the model.
    public var description: String
    /// A JSON Schema object describing the arguments.
    public var inputSchema: AgentJSONValue
    /// A tool definition.
    public init(name: String, description: String, inputSchema: AgentJSONValue) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
    }
}

/// One invocation of a registered application tool.
public struct AgentToolCall: Sendable, Hashable {
    /// The provider's ID for this call; a retry of the same call carries the same ID and is not run twice.
    public var id: String
    /// The name of the tool being called.
    public var name: String
    /// The arguments the model sent, as JSON; validate them, since the model may send anything.
    public var arguments: AgentJSONValue
    /// The conversation whose agent made the call; nil from a backend that doesn't say.
    /// Tools that act for the conversation on screen can refuse a late call from one the
    /// host has closed since:
    ///
    /// ```swift
    /// guard call.session == shownSession else { return .failure("The conversation was closed.") }
    /// ```
    public var session: SessionId?
    /// A tool call; `session` is nil when the backend doesn't say which conversation made it.
    public init(id: String, name: String, arguments: AgentJSONValue, session: SessionId? = nil) {
        self.id = id; self.name = name; self.arguments = arguments; self.session = session
    }
}

/// Text and optional images returned to both the model and the conversation UI.
public struct AgentToolResult: Sendable, Hashable {
    /// What the model reads, and the conversation shows.
    public var text: String
    /// Images returned to both the model and the conversation, such as a frame the tool rendered.
    public var images: [AgentChatAttachment]
    /// Whether the call failed, so the model sees an error rather than a result.
    public var isError: Bool
    /// A result; `images` and `isError` are optional.
    public init(text: String, images: [AgentChatAttachment] = [], isError: Bool = false) {
        self.text = text; self.images = images; self.isError = isError
    }
    /// A result that tells the model the call failed, with `message` as the reason.
    public static func failure(_ message: String) -> Self { Self(text: message, isError: true) }
}
