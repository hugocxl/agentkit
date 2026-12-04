import Foundation

/// Lists conversations Claude Code and Codex saved for a project's folder
/// outside AgentKit, so a conversation can continue one.
public struct AgentHistoryRequest: Hashable, Codable, Sendable {
    /// The project whose folder the provider conversations were saved for.
    public var project: ProjectId

    /// A request for `project`'s history.
    public init(project: ProjectId) {
        self.project = project
    }
}

/// One conversation a provider CLI saved on the server.
public struct AgentHistoryEntry: Hashable, Codable, Sendable, Identifiable {
    /// The kind of agent that saved it.
    public var provider: AgentChatProvider
    /// The provider's own session ID, which resumes it.
    public var providerSession: String
    /// The conversation's title as the provider recorded it.
    public var title: String
    /// When it last changed.
    public var updatedAt: Date
    /// The provider, such as `claude-work`, whose folder saved it, which continues it.
    /// Nil from servers that read only each kind's default folder.
    public var providerID: String?

    /// A key unique across providers, from the provider's ID and session.
    public var id: String { (providerID ?? provider.rawValue) + ":" + providerSession }

    /// An entry; `providerID` is nil for a kind's own folder.
    public init(provider: AgentChatProvider, providerSession: String, title: String, updatedAt: Date, providerID: String? = nil) {
        self.provider = provider
        self.providerSession = providerSession
        self.title = title
        self.updatedAt = updatedAt
        self.providerID = providerID
    }

    /// Provider session IDs name files on the server, so only plain identifiers pass.
    public static func validate(providerSession: String) throws(ErrorCode) {
        guard !providerSession.isEmpty, providerSession.utf8.count <= 128,
              providerSession.unicodeScalars.allSatisfy({ $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") })
        else { throw .badRequest }
    }
}

/// The provider conversations kept for a project's folder that no open conversation continues.
public struct AgentHistoryReply: Hashable, Codable, Sendable {
    /// The most entries one reply lists.
    public static let maxEntries = 200
    /// The longest a title may be, in bytes.
    public static let maxTitleBytes = 512
    /// The entries the server lists.
    public var entries: [AgentHistoryEntry]
    /// Older conversations were left out.
    public var truncated: Bool

    /// A reply of `entries`; `truncated` says older ones were left out.
    public init(entries: [AgentHistoryEntry], truncated: Bool = false) {
        self.entries = entries
        self.truncated = truncated
    }

    /// Throws `.badRequest` when there are too many entries, a session ID isn't a plain identifier, or a title or provider ID is too long.
    public func validate() throws(ErrorCode) {
        guard entries.count <= Self.maxEntries else { throw .badRequest }
        for entry in entries {
            try AgentHistoryEntry.validate(providerSession: entry.providerSession)
            guard entry.title.utf8.count <= Self.maxTitleBytes, (entry.providerID?.utf8.count ?? 0) <= 64 else { throw .badRequest }
        }
    }
}

/// Idempotent: makes `session` an AgentKit conversation that continues the provider's
/// `providerSession`, with its transcript so far. `session` may be an unused
/// conversation, which takes it over. When another open conversation already
/// continues it, the reply is that conversation.
public struct AgentHistoryImport: Hashable, Codable, Sendable {
    /// The conversation that takes the provider's conversation over; an unused one is reused.
    public var session: SessionId
    /// The project it belongs to.
    public var project: ProjectId
    /// The kind of agent that saved the conversation.
    public var provider: AgentChatProvider
    /// The provider's own session ID, as `AgentHistoryEntry.providerSession` gave it.
    public var providerSession: String
    /// The entry's `providerID`: the provider whose folder saved it, and that continues it.
    public var providerID: String?

    /// An import; `providerID` is nil for a kind's own folder.
    public init(session: SessionId, project: ProjectId, provider: AgentChatProvider, providerSession: String,
                providerID: String? = nil) {
        self.session = session
        self.project = project
        self.provider = provider
        self.providerSession = providerSession
        self.providerID = providerID
    }

    /// Throws `.badRequest` when the provider session isn't a plain identifier or the provider ID is invalid.
    public func validate() throws(ErrorCode) {
        try AgentHistoryEntry.validate(providerSession: providerSession)
        // It names a provider that exists, which may predate the ASCII rule for new IDs.
        if let providerID, !AgentProviderConfig.isSavedID(providerID) { throw .badRequest }
    }
}
