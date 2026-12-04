import Foundation

/// A revision notification. Consumers fetch a snapshot or delta after receiving it.
public struct AgentConversationChange: Sendable, Equatable {
    /// The conversation that changed.
    public var session: SessionId
    /// Its new revision; a consumer reads the snapshot or delta at or after it.
    public var revision: UInt64
    /// A notification that `session` reached `revision`.
    public init(session: SessionId, revision: UInt64) {
        self.session = session; self.revision = revision
    }
}

/// What a conversation tells someone whose backend predates a service. A host that
/// updates its own servers names them, as in "Update the app on it, then restart it."
public struct AgentBackendAdvice: Sendable, Equatable {
    /// Follows "This server can't …" for a service the backend lacks.
    public var restart: String
    /// Follows "This server can't …" for a composer action, before trying it again.
    public var update: String
    /// Follows an action the connected backend does not support; the draft is kept.
    public var reconnect: String
    /// Why a conversation could not be cleared in place; it is unchanged.
    public var clear: String

    /// Advice for each message; each default tells the person to update the backend, so a host that updates its own servers names them.
    public init(restart: String = "Update or restart the conversation backend.",
                update: String = "Update the conversation backend first.",
                reconnect: String = "Update the conversation backend, then reconnect.",
                clear: String = "Update the conversation backend to clear a conversation in place.") {
        self.restart = restart; self.update = update; self.reconnect = reconnect; self.clear = clear
    }

    /// "This server can't `service`.", followed by how to get it.
    public func cannot(_ service: String) -> String { "This server can't \(service). \(restart)" }
}

/// The boundary between a conversation surface and its owner, local or remote.
/// Each observer receives its own stream; changes may coalesce because revisions
/// identify authoritative state rather than individual text deltas.
public struct AgentConnection: Sendable {
    /// The conversation's ID. A connection to another session makes a different conversation.
    public let session: SessionId
    /// The project the conversation belongs to.
    public let project: ProjectId
    /// The kind of agent that runs it.
    public let provider: AgentChatProvider
    /// Which configured provider of `provider`'s kind to run, when not its built-in one.
    public var providerID: String?
    /// The optional features the backend supports; the default claims all of them, so a transport that lacks some should narrow it.
    public var capabilities: AgentCapabilities = .all
    /// The local working folder, when the backend runs on this computer.
    public var workingDirectory: URL?
    /// Optional per-conversation draft storage owned by the embedding application. The
    /// conversation's stash of set-aside drafts is kept beside it, in a folder with the
    /// same name and the `stash` extension.
    public var draftURL: URL?
    /// What to say when the backend predates a service.
    public var backendAdvice = AgentBackendAdvice()
    /// Sends a request about the conversation and returns its snapshot afterward.
    public var request: @Sendable (AgentChatRequest) async throws -> AgentChatSnapshot
    /// Makes a stream of revision notifications; each call must return an independent stream.
    public var observe: @Sendable () -> AsyncStream<AgentConversationChange>
    /// Requests that answer with something other than a snapshot, such as rewinds and reverts; a backend that predates one answers unsupported.
    public var conversation: (@Sendable (AgentConversationRequest) async throws -> AgentConversationReply)?
    /// Reads the payloads of attachments, which the transcript keeps only as descriptors.
    public var attachment: (@Sendable (AgentAttachmentRequest) async throws -> AgentAttachmentReply)?
    /// Reads and reverts the file changes recorded for a turn.
    public var checkpoint: (@Sendable (AgentCheckpointRequest) async throws -> AgentCheckpointReply)?
    /// Reading files and suggesting paths in the working folder, for a remote backend. A local connection supplies its own.
    public var files: (@Sendable (FilesRequest) async throws -> FilesReply)?
    /// Lists a kind's models; the flag asks the backend to refresh its list instead of answering from a saved one.
    public var models: (@Sendable (AgentChatProvider, Bool) async throws -> [AgentModelDescriptor])?
    /// Lists models for a specific configured provider ID; falls back to `models` when nil.
    public var modelsForProvider: (@Sendable (AgentChatProvider, String?, Bool) async throws -> [AgentModelDescriptor])?
    /// A configured provider's models with where they came from: a `saved` reply is
    /// returned at once while the backend refreshes, and a forced request waits for it.
    /// Preferred over `modelsForProvider` when both are set.
    public var modelCatalog: (@Sendable (AgentModelCatalogRequest) async throws -> AgentModelCatalogReply)?
    /// Adds, configures, checks, installs and updates the backend's providers, for agent
    /// settings. With it, the conversation offers its own agent settings window unless the
    /// host supplies `openAgentSettings`.
    public var providerManagement: AgentProviderManagement?
    /// The backend's configured providers and their last health checks.
    public var providers: (@Sendable () async throws -> AgentProvidersState)?
    /// Subscription usage limits for signed-in providers.
    public var usageLimits: (@Sendable (AgentUsageLimitsRequest) async throws -> AgentUsageLimitsReply)?
    /// The conversations a provider's CLI saved for the folder, to continue one in a new conversation.
    public var history: (@Sendable () async throws -> AgentHistoryReply)?
    /// Imports a saved provider conversation as the conversation with the given ID.
    public var importHistory: (@Sendable (AgentHistoryEntry, SessionId) async throws -> AgentChatSnapshot)?
    /// The provider's composer context, such as its commands and skills, for completion.
    public var composerContext: (@Sendable (AgentChatProvider) async throws -> AgentComposerContextReply)?
    /// Kept conversations: archive, reopen and confirmed permanent deletion.
    public var library: (@Sendable (AgentConversationLibraryRequest) async throws -> AgentConversationLibraryReply)?
    /// Why the backend would refuse a native permission mode now, such as Auto while the
    /// host's permission policy is on, for the composer to show it disabled with the reason;
    /// nil when it would take it. Read each time the composer's menu opens.
    public var nativePermissionModeUnavailable: (@Sendable (AgentNativePermissionMode) -> String?)?

    /// Creates a connection. Supply optional services only when the backend supports them.
    public init(session: SessionId = SessionId(), project: ProjectId, provider: AgentChatProvider,
                request: @escaping @Sendable (AgentChatRequest) async throws -> AgentChatSnapshot,
                observe: @escaping @Sendable () -> AsyncStream<AgentConversationChange>) {
        self.session = session; self.project = project; self.provider = provider
        self.request = request; self.observe = observe
    }
}
