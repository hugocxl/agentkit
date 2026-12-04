import Foundation

/// Everything about an `AgentChat` beyond its folder, instructions and tools, with defaults
/// that suit a new app: where its conversations are kept, how agents are started, and a
/// conversation the app saved itself to continue.
///
/// ```swift
/// var configuration = AgentChatConfiguration()
/// configuration.launch.executables[.codex] = Bundle.main.url(forResource: "codex-wrapper", withExtension: "sh")
/// configuration.launch.providers = [.claude, .codex]          // offered on first run, in this order
/// configuration.storage = AgentStorage(root: oldAgentsFolder, layout: .flat)
/// let agent = AgentChat(folder: projectFolder, configuration: configuration)
/// ```
///
/// Chats for one project share its workspace, so the first to open it decides its storage,
/// launch options and the rest for as long as it stays open; give every chat of a project
/// the same.
public struct AgentChatConfiguration: Sendable {
    /// Where conversations and the app's providers are kept; the app's Application Support
    /// folder by default.
    public var storage: AgentStorage
    /// The agents' executables and environment, and the providers offered on first run.
    public var launch: AgentLaunchOptions
    /// A conversation the app kept itself before AgentKit remembered its conversations, to
    /// continue rather than start a new one. Used only while AgentKit remembers none for the
    /// chat's key; from then on AgentKit remembers it, and the app can forget its own record.
    public var savedSession: AgentChatSavedSession?
    /// The app's rules for the tool calls agents ask permission for; nil, the default,
    /// changes nothing. The workspace takes it as it opens, before it resumes a conversation
    /// a quit cut short, so it covers those from their first call. Change it later through
    /// `AgentChat.workspace`'s `permissionPolicy`. See `AgentPermissionPolicy`.
    public var permissionPolicy: AgentPermissionPolicy?
    /// Where provider traffic is recorded, for reproducing a provider's behaviour offline;
    /// nil, the default, keeps what `AGENTKIT_RECORD_SESSIONS` asks for, usually nothing.
    /// See `AgentSessionRecording`.
    public var sessionRecording: AgentSessionRecording?
    /// How long an Agent Client Protocol agent may stay silent during a prompt before the
    /// conversation says so, and before AgentKit stops it. See `AgentStallLimits`.
    public var stallLimits: AgentStallLimits
    /// Whether the Mac stays awake, though its display may sleep, while an agent works. On by default.
    public var keepsMacAwakeWhileWorking: Bool

    /// A configuration; every part is optional.
    public init(storage: AgentStorage = .applicationSupport, launch: AgentLaunchOptions = .init(),
                savedSession: AgentChatSavedSession? = nil, permissionPolicy: AgentPermissionPolicy? = nil,
                sessionRecording: AgentSessionRecording? = nil, stallLimits: AgentStallLimits = .init(),
                keepsMacAwakeWhileWorking: Bool = true) {
        self.storage = storage
        self.launch = launch
        self.savedSession = savedSession
        self.permissionPolicy = permissionPolicy
        self.sessionRecording = sessionRecording
        self.stallLimits = stallLimits
        self.keepsMacAwakeWhileWorking = keepsMacAwakeWhileWorking
    }
}

/// A conversation an app saved by its session ID, with the provider it ran on, for
/// `AgentChatConfiguration.savedSession`.
///
/// ```swift
/// let saved = UserDefaults.standard.string(forKey: "agent.conversation").flatMap(SessionId.init(string:))
/// configuration.savedSession = saved.map { AgentChatSavedSession(session: $0, provider: .codex) }
/// ```
public struct AgentChatSavedSession: Sendable, Hashable {
    /// The conversation's ID, as `AgentConnection.session` gave it.
    public var session: SessionId
    /// The kind of agent it ran on.
    public var provider: AgentChatProvider
    /// The configured provider it ran on, such as `claude-work`; nil for the kind's own.
    public var providerID: String?

    /// The conversation `session`, which ran on `provider`.
    public init(session: SessionId, provider: AgentChatProvider = .claude, providerID: String? = nil) {
        self.session = session
        self.provider = provider
        self.providerID = providerID
    }
}

/// What happens to an `AgentChat`'s conversations, in order, on the main actor; see
/// `AgentChat.onEvent`.
///
/// ```swift
/// agent.onEvent = { event in
///     switch event {
///     case .willStartConversation, .didShutDown: operations.cancelAgentWork()
///     case .turnDidStart: undoManager.beginUndoGrouping()
///     case .turnDidEnd, .didCloseConversation: if undoManager.groupingLevel > 0 { undoManager.endUndoGrouping() }
///     default: break
///     }
/// }
/// ```
public enum AgentChatEvent: Sendable, Hashable {
    /// A new conversation is about to replace the one shown, from `startNewConversation()`,
    /// the conversation's New Conversation button or `/new`. Instructions set now apply to it.
    case willStartConversation
    /// The chat shows `session`: on opening, after a new conversation started, or after the
    /// person continued another from the history.
    case didShowConversation(SessionId)
    /// The chat no longer shows `session`, which another replaced or `shutdown()` closed.
    /// Its agent may still finish a turn under way, but the chat's tools refuse its calls.
    case didCloseConversation(SessionId)
    /// The agent in the shown conversation `session` started a turn, or one was under way
    /// as it was shown. `.turnDidEnd` follows, or `.didCloseConversation` when the chat stops
    /// showing the conversation first, its turn perhaps still running.
    case turnDidStart(SessionId)
    /// The turn ended: finished, stopped, or `failed`. Never sent for a turn still running.
    case turnDidEnd(SessionId, failed: Bool)
    /// `shutdown()` finished, or the app is terminating: the chat shows nothing until `open()`.
    case didShutDown
}
