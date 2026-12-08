import Foundation

/// MCP tool annotations describing side effects and read-only safety hints for a tool.
public struct AgentToolAnnotations: Sendable, Hashable, Codable {
    /// Whether the tool does not modify application or external state.
    public var readOnlyHint: Bool?
    /// Whether a non-read-only tool may perform destructive or irreversible updates.
    public var destructiveHint: Bool?
    /// Whether repeating the tool with identical arguments has no additional effect.
    public var idempotentHint: Bool?
    /// Whether the tool interacts with external entities beyond the local application.
    public var openWorldHint: Bool?

    /// Tool safety and behavior hints; every hint is optional.
    public init(readOnlyHint: Bool? = nil, destructiveHint: Bool? = nil,
                idempotentHint: Bool? = nil, openWorldHint: Bool? = nil) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }

    /// JSON dictionary representation matching MCP `ToolAnnotations`, or nil when all hints are unset.
    public var mcpDictionary: [String: Bool]? {
        var result: [String: Bool] = [:]
        if let readOnlyHint { result["readOnlyHint"] = readOnlyHint }
        if let destructiveHint { result["destructiveHint"] = destructiveHint }
        if let idempotentHint { result["idempotentHint"] = idempotentHint }
        if let openWorldHint { result["openWorldHint"] = openWorldHint }
        return result.isEmpty ? nil : result
    }
}

/// A named application operation exposed to the model as a JSON Schema function.
public struct AgentToolDefinition: Sendable, Hashable, Codable {
    /// The name the model calls the tool by; keep it unique among the tools offered together.
    public var name: String
    /// What the tool does and when to use it, written for the model.
    public var description: String
    /// A JSON Schema object describing the arguments.
    public var inputSchema: AgentJSONValue
    /// Optional MCP behavior hints (read-only, destructive, idempotent, open-world).
    public var annotations: AgentToolAnnotations?
    /// Optional hint for providers that support deferred tool loading (such as Codex `dynamicTools`).
    public var deferLoading: Bool?
    /// A tool definition.
    public init(name: String, description: String, inputSchema: AgentJSONValue,
                annotations: AgentToolAnnotations? = nil, deferLoading: Bool? = nil) {
        self.name = name; self.description = description; self.inputSchema = inputSchema
        self.annotations = annotations; self.deferLoading = deferLoading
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
