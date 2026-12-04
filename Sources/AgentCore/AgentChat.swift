import Foundation

/// Headless coding agents a conversation can run. Builds that predate a kind can't read
/// conversations or state of it; see `AgentProvidersState.kinds`.
public enum AgentChatProvider: String, Codable, Hashable, Sendable, CaseIterable {
    case claude, codex
    /// Google's Antigravity CLI, `agy`: Google's coding agent for personal and Google AI accounts.
    case antigravity
    /// Google's Gemini CLI, for Gemini Code Assist Standard and Enterprise licenses and
    /// paid API or Vertex keys.
    case gemini
    case openCode = "opencode"
    /// xAI's Grok CLI.
    case grok
    /// Amazon's Kiro CLI.
    case kiro
    /// Any other agent that speaks the Agent Client Protocol, set up by hand.
    case acp

    /// The kinds every backend knows, including those that predate the others.
    public static let original: [AgentChatProvider] = [.claude, .codex]

    /// The name a person sees for the kind of agent, from its `spec`.
    public var name: String { spec.name }
}

/// Where a conversation is: idle, working on a turn, waiting on the person, failed, or closed.
public enum AgentChatStatus: String, Codable, Hashable, Sendable {
    case idle, working, waiting, failed, closed
}

/// Host-side permission handling, retained for compatibility with existing conversations.
public enum AgentAccessMode: String, Codable, Hashable, Sendable, CaseIterable {
    case standard, ask, fullAccess

    /// The label in the access menu.
    public var title: String {
        switch self {
        case .standard: "Auto"
        case .ask: "Ask every time"
        case .fullAccess: "Full access"
        }
    }

    /// How much a conversation may do without asking: Ask, then Auto, then Full access.
    public var rank: Int {
        switch self {
        case .ask: 0
        case .standard: 1
        case .fullAccess: 2
        }
    }

    /// Whether this lets a conversation do more without asking than `other` does.
    public func exceeds(_ other: AgentAccessMode) -> Bool { rank > other.rank }

    /// The help text of the menu item; it says what the mode means for each provider.
    public var tooltip: String {
        switch self {
        case .standard:
            "Automatically allow Read, Glob, Grep and WebSearch permission requests. Other permission requests, including WebFetch, still ask. Codex uses workspace-write on the next turn; active turns keep their existing sandbox and prompting policy."
        case .ask:
            "Ask for every tool permission request received from the provider. Codex uses a read-only sandbox on the next turn; active turns keep their existing policy. Providers may run tools that do not request permission."
        case .fullAccess:
            "Automatically approve tool permission requests, including commands and file changes. Codex disables its sandbox and native prompts on the next turn. Structured questions are not auto-answered."
        }
    }
}

/// Optional reasoning control; nil lets the installed provider use its defaults.
public struct AgentReasoningEffort: RawRepresentable, Codable, Hashable, Sendable {
    /// The provider's own level name; levels a newer provider adds round-trip.
    public var rawValue: String
    /// Accepts any string so a level this build doesn't know survives; `validate()` bounds it.
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The least reasoning, for the quickest answers.
    public static let low = Self(rawValue: "low")
    /// Moderate reasoning.
    public static let medium = Self(rawValue: "medium")
    /// More reasoning, slower.
    public static let high = Self(rawValue: "high")
    /// The step above `high`, where a provider has one.
    public static let xhigh = Self(rawValue: "xhigh")
    /// The highest standard level.
    public static let max = Self(rawValue: "max")
    /// The highest level, for providers that offer one.
    public static let ultra = Self(rawValue: "ultra")

    /// Reads any string, so levels from newer backends round-trip.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        rawValue = try container.decode(String.self)
    }

    /// Writes the raw string.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// Throws `.badRequest` unless the level is 1 to 64 bytes without control characters. It checks wire safety only, not whether the provider has the level.
    public func validate() throws(ErrorCode) {
        guard !rawValue.isEmpty, rawValue.utf8.count <= 64,
              rawValue.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw .badRequest
        }
    }

    /// What a menu calls it: `xhigh` reads "Extra high", the rest are capitalized.
    public var title: String { self == .xhigh ? "Extra high" : rawValue.capitalized }

    /// Installed provider capabilities are authoritative; only wire safety is checked here.
    public func isAccepted(provider: AgentChatProvider, model: String?) -> Bool {
        (try? validate()) != nil
    }

}

/// A stable transcript row; streaming updates retain its identity.
public struct AgentChatItem: Codable, Hashable, Sendable, Identifiable {
    /// What a row is: the person's message, the agent's reply, a tool call, an approval card or a notice.
    public enum Kind: String, Codable, Hashable, Sendable {
        case user, assistant, tool, approval, notice
    }

    /// Stable across streaming updates, so a client updates the row in place.
    public var id: String
    /// What the row is.
    public var kind: Kind
    /// The row's text; for a reply, the Markdown the agent has written so far.
    public var text: String
    /// More for a disclosure, such as a tool's output or a failure's diagnostic.
    public var detail: String?
    /// False while the row still streams or, for an approval, waits for an answer.
    public var isComplete: Bool
    /// The questions the agent asks the person, when the row is one.
    public var questionnaire: AgentQuestionnaire?
    /// What a tool row did, in the structured form its card draws.
    public var tool: AgentToolActivity?
    /// Files and images sent with a user message, as descriptors rather than bytes.
    public var attachments: [AgentChatAttachmentDescriptor]?
    /// First/last server observation. Absent on older persisted transcripts.
    public var createdAt: Date?
    /// When the row last changed, as the server saw it.
    public var updatedAt: Date?
    /// Where the row sits in the agent's work; its `itemType` also marks rows the runtime wrote.
    public var workContext: AgentChatWorkContext?
    /// An approval's provider request: its offered decisions, origin and outcome. Absent on
    /// approvals from backends that predate it, which answer with plain Allow and Deny.
    public var interaction: AgentApprovalRequest?
    /// On an error notice: what failed, typed, with its person-facing message (also the
    /// item's `text`), diagnostic and recovery. Absent from notices that predate it.
    public var failure: AgentTurnFailure?
    /// On a pending Claude approval: exactly what Always Allow grants, such as one command
    /// or one file, for the button and its help to name. Nil where only Allow once is
    /// possible, and on approvals from backends that predate scoped grants.
    public var grant: AgentApprovalGrant?

    /// A row; only `kind` and `text` are required.
    public init(id: String = UUID().uuidString, kind: Kind, text: String,
                detail: String? = nil, isComplete: Bool = true, tool: AgentToolActivity? = nil,
                attachments: [AgentChatAttachmentDescriptor]? = nil, createdAt: Date? = nil,
                updatedAt: Date? = nil, workContext: AgentChatWorkContext? = nil, questionnaire: AgentQuestionnaire? = nil,
                interaction: AgentApprovalRequest? = nil, failure: AgentTurnFailure? = nil, grant: AgentApprovalGrant? = nil) {
        self.questionnaire = questionnaire
        self.interaction = interaction
        self.failure = failure
        self.grant = grant
        self.id = id
        self.kind = kind
        self.text = text
        self.detail = detail
        self.isComplete = isComplete
        self.tool = tool
        self.attachments = attachments
        self.createdAt = createdAt; self.updatedAt = updatedAt; self.workContext = workContext
    }
}

extension AgentChatItem {
    /// `workContext.itemType` of the user-kind row that opens a turn the provider began
    /// itself, such as Claude answering a background agent that finished. Its text says
    /// why; nobody typed it. Builds that predate it show it as a user message.
    public static let providerTurnType = "provider_turn"

    /// Whether the row opens a turn the provider began on its own.
    public var isProviderTurn: Bool { kind == .user && workContext?.itemType == Self.providerTurnType }

    /// `workContext.itemType` of the user-kind row that opens the turn carrying on work the
    /// runtime stopping cut short, such as the app quitting mid-turn. The runtime wrote it;
    /// nobody typed it. Builds that predate it show it as a user message.
    public static let restartResumeType = "restart_resume"

    /// Whether the row opens work carried on after the runtime restarted.
    public var isRestartResume: Bool { kind == .user && workContext?.itemType == Self.restartResumeType }

    /// A user-kind row that opens a turn nobody typed: one the provider began, or work
    /// carried on after the runtime restarted. It is shown as a note, not as the user's.
    public var isAutomaticTurn: Bool { isProviderTurn || isRestartResume }
}

/// Something holding up the provider that the transcript doesn't show, such as a retry
/// after an error or a rate limit. Clients that don't know a kind ignore it.
public struct AgentChatActivity: Codable, Hashable, Sendable {
    /// What holds the provider up. A kind this build doesn't know round-trips, and clients ignore it.
    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        /// The wire string.
        public var rawValue: String
        /// Accepts any string so unknown kinds survive.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
        /// The provider hit an error and tries again by itself.
        public static let retrying = Kind(rawValue: "retrying")
        /// The account's usage limit stops the provider until `resumesAt`.
        public static let rateLimited = Kind(rawValue: "rateLimited")
        /// Close to the usage limit; work continues.
        public static let rateLimitWarning = Kind(rawValue: "rateLimitWarning")
        /// The provider's process is starting, with its MCP servers, and hasn't answered
        /// yet; a cold start can take seconds. It ends with the provider's first event.
        public static let starting = Kind(rawValue: "starting")
    }

    /// What holds the provider up.
    public var kind: Kind
    /// Which retry this is, when the provider says.
    public var attempt: Int?
    /// For a rate limit, when the provider can work again.
    public var resumesAt: Date?
    /// What the provider said, one line.
    public var message: String?
    /// The most attempts the provider makes before it gives up, when it says.
    public var maxAttempts: Int?

    /// An activity; only `kind` is required.
    public init(kind: Kind, attempt: Int? = nil, resumesAt: Date? = nil, message: String? = nil, maxAttempts: Int? = nil) {
        self.kind = kind; self.attempt = attempt; self.resumesAt = resumesAt; self.message = message
        self.maxAttempts = maxAttempts
    }
}

/// Server-owned conversation state, including its transcript.
public struct AgentChatSnapshot: Codable, Hashable, Sendable {
    /// The conversation's ID, chosen by the client that creates it.
    public var session: SessionId
    /// The project the conversation belongs to.
    public var project: ProjectId
    /// The kind of agent that runs it.
    public var provider: AgentChatProvider
    /// The backend's `AgentProviderConfig` the conversation runs, when not `provider`'s built-in one.
    public var providerID: String?
    /// The provider's own ID for the conversation, which resuming needs. Nil before the first turn, and after a session the provider lost was replaced.
    public var providerSession: String?
    /// Catalog/instruction signature used by the provider thread.
    public var applicationToolSignature: String?
    /// The model the person chose; nil for the provider's default.
    public var model: String?
    /// The names of the commands the provider reported for this conversation; see
    /// `commandDescriptors` for the same with descriptions and argument hints.
    public var commands: [String]?
    /// The provider's commands with descriptions and argument hints, for the composer's menu.
    public var commandDescriptors: [AgentCommandDescriptor]?
    /// Last successful in-place reset, also used to fence client caches.
    public var resetID: SessionId?
    /// The model the provider actually runs, whatever `model` asked for.
    public var resolvedModel: String?
    /// How much of the model's context window the conversation uses.
    public var contextUsage: AgentContextUsage?
    /// Agents the provider's agent started that are still running, oldest first.
    public var subagents: [AgentSubagent]?
    /// The effort the person chose for the next message; nil for the provider's default.
    public var reasoningEffort: AgentReasoningEffort?
    /// Prompts waiting for the running turn to end, in order.
    public var queuedPrompts: [AgentQueuedPrompt]?
    /// True while the queue waits for the person, as after a failure that would repeat.
    public var queuePaused: Bool?
    /// Whether the agent plans without making changes until the person approves.
    public var planMode: Bool?
    /// How approvals are answered; see `AgentAccessMode`. A record without one reads as Auto.
    public var accessMode: AgentAccessMode?
    /// One entry per prompt, with its timing, outcome and any typed failure.
    public var turns: [AgentChatTurn]?
    /// Where the conversation is now.
    public var status: AgentChatStatus
    /// Increases with every change, so a client can tell which snapshot is newer.
    public var revision: UInt64
    /// The transcript, oldest first, without the `omittedItems` removed from its start.
    public var items: [AgentChatItem]
    /// Items the server removed from the start of the transcript to keep it within its
    /// bounds, over the conversation's life. Absent from servers that predate it.
    public var omittedItems: Int?
    /// What holds the provider up now, if anything the transcript doesn't show.
    public var activity: AgentChatActivity?
    /// Why the conversation wants the person's attention, if it does; see `AgentAttention`.
    /// Absent from servers that predate it.
    public var attention: AgentAttention?
    /// The title the provider gave its conversation, such as an ACP agent's
    /// `session_info_update`; nil until it gives one, and from servers that predate it.
    public var providerTitle: String?
    /// The provider's own permission mode, such as Claude Code's `acceptEdits`, beside
    /// `accessMode`; nil for the provider's default, and from servers that predate it.
    public var nativePermissionMode: AgentNativePermissionMode?

    /// A snapshot; the rest start empty.
    public init(session: SessionId, project: ProjectId, provider: AgentChatProvider,
                providerSession: String? = nil, model: String? = nil,
                reasoningEffort: AgentReasoningEffort? = nil,
                accessMode: AgentAccessMode? = .standard,
                contextUsage: AgentContextUsage? = nil,
                resolvedModel: String? = nil,
                turns: [AgentChatTurn]? = nil,
                status: AgentChatStatus = .idle, revision: UInt64 = 0, items: [AgentChatItem] = []) {
        self.session = session
        self.project = project
        self.provider = provider
        self.providerSession = providerSession
        self.model = model
        self.resolvedModel = resolvedModel
        self.contextUsage = contextUsage
        self.reasoningEffort = reasoningEffort
        self.accessMode = accessMode ?? .standard
        self.turns = turns
        self.status = status
        self.revision = revision
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case applicationToolSignature, commandDescriptors, resetID, session, project, provider, providerID, providerSession, model, commands, resolvedModel, contextUsage, subagents, reasoningEffort, accessMode, planMode, queuedPrompts, queuePaused, turns, status, revision, items, omittedItems, activity, attention, providerTitle, nativePermissionMode
    }

    /// Optional fields that are missing, and newer optional ones that fail to decode, stay nil, so snapshots from older and newer builds load.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        queuedPrompts = try c.decodeIfPresent([AgentQueuedPrompt].self, forKey: .queuedPrompts)
        queuePaused = try c.decodeIfPresent(Bool.self, forKey: .queuePaused)
        planMode = try c.decodeIfPresent(Bool.self, forKey: .planMode)
        session = try c.decode(SessionId.self, forKey: .session)
        project = try c.decode(ProjectId.self, forKey: .project)
        provider = try c.decode(AgentChatProvider.self, forKey: .provider)
        providerID = try c.decodeIfPresent(String.self, forKey: .providerID)
        providerSession = try c.decodeIfPresent(String.self, forKey: .providerSession)
        applicationToolSignature = try c.decodeIfPresent(String.self, forKey: .applicationToolSignature)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        commands = try c.decodeIfPresent([String].self, forKey: .commands)
        commandDescriptors = try c.decodeIfPresent([AgentCommandDescriptor].self, forKey: .commandDescriptors)
        resetID = try c.decodeIfPresent(SessionId.self, forKey: .resetID)
        resolvedModel = try c.decodeIfPresent(String.self, forKey: .resolvedModel)
        contextUsage = try c.decodeIfPresent(AgentContextUsage.self, forKey: .contextUsage)
        subagents = try c.decodeIfPresent([AgentSubagent].self, forKey: .subagents)
        reasoningEffort = try c.decodeIfPresent(AgentReasoningEffort.self, forKey: .reasoningEffort)
        accessMode = try c.decodeIfPresent(AgentAccessMode.self, forKey: .accessMode) ?? .standard
        turns = try c.decodeIfPresent([AgentChatTurn].self, forKey: .turns)
        status = try c.decode(AgentChatStatus.self, forKey: .status)
        revision = try c.decode(UInt64.self, forKey: .revision)
        items = try c.decode([AgentChatItem].self, forKey: .items)
        omittedItems = try c.decodeIfPresent(Int.self, forKey: .omittedItems)
        activity = try? c.decodeIfPresent(AgentChatActivity.self, forKey: .activity)
        attention = try? c.decodeIfPresent(AgentAttention.self, forKey: .attention)
        providerTitle = try? c.decodeIfPresent(String.self, forKey: .providerTitle)
        nativePermissionMode = try? c.decodeIfPresent(AgentNativePermissionMode.self, forKey: .nativePermissionMode)
    }
}

/// What a client asks of a conversation: creating, reading, sending, answering approvals
/// and the rest. Each names its session, and a backend answers with the snapshot after it.
public enum AgentChatRequest: Codable, Hashable, Sendable {
    /// Idempotent: a pane chooses and persists its session ID before connecting.
    /// Provider seeds new conversations only; reconnect returns the server's selected provider.
    case create(session: SessionId, project: ProjectId, provider: AgentChatProvider)
    case read(session: SessionId)
    /// Archives the previous conversation and resets this pane in place, while idle.
    case clear(session: SessionId, archive: SessionId, expectedRevision: UInt64)
    case submit(session: SessionId, prompt: AgentPrompt)
    case editQueued(session: SessionId, id: String, text: String, expectedRevision: UInt64, settings: AgentQueuedSettings? = nil)
    /// Replaces a queued prompt's text, settings and attachments together, or changes nothing,
    /// when its revision still matches. A server that predates it answers `unsupported`.
    case updateQueued(session: SessionId, id: String, edit: AgentQueuedEdit, expectedRevision: UInt64)
    case removeQueued(session: SessionId, id: String, expectedRevision: UInt64)
    case deliverQueued(session: SessionId, id: String, expectedRevision: UInt64)
    case moveQueued(session: SessionId, id: String, beforeID: String, expectedRevision: UInt64)
    case resumeQueue(session: SessionId)
    case answer(session: SessionId, request: String, answers: [String: [String]], cancelled: Bool)
    /// Answers a request carrying `AgentApprovalRequest` with one of its offered decisions,
    /// by the provider's own token, and a form's answers when the decision submits one.
    /// Idempotent for the decision already sent; a backend that predates it replies unsupported.
    case decide(session: SessionId, request: String, decision: String, answers: [String: [String]]? = nil)
    /// Sends the prompt of a turn a usage limit stopped again, under the identity recorded
    /// on the turn, so a manual and a scheduled retry deliver it at most once.
    case retryTurn(session: SessionId, turn: String)
    /// Persists, or with `enabled` false cancels, the owning backend's retry of a turn a
    /// usage limit stopped, at the limit's known reset time.
    case scheduleRetry(session: SessionId, turn: String, enabled: Bool)

    /// Nil model/effort explicitly restore provider defaults; nil provider keeps the current provider.
    /// `providerID` names one of the backend's `AgentProviderConfig`s of `provider`'s kind;
    /// nil keeps the conversation's, or the kind's built-in one. Older backends ignore it.
    case send(session: SessionId, text: String, model: String?, reasoningEffort: AgentReasoningEffort? = nil,
              provider: AgentChatProvider? = nil, attachments: [AgentChatAttachment]? = nil, providerID: String? = nil)
    /// `always` also lets the same tool run without asking for the rest of the
    /// conversation; `reason` tells the agent why it was denied. A server that predates
    /// them ignores both and answers this request once.
    case approve(session: SessionId, request: String, allow: Bool, always: Bool? = nil, reason: String? = nil)
    /// Updates host approvals immediately; native provider sandbox policy changes on the next turn.
    case setAccess(session: SessionId, mode: AgentAccessMode)
    /// Selects collaboration mode for the next turn; active turns cannot change mode.
    case setPlan(session: SessionId, enabled: Bool)
    case interrupt(session: SessionId)
    case close(session: SessionId)
    /// Idempotent: a new conversation `session` that starts with everything `from`
    /// said so far, with its provider, model, effort and access, and continues on its
    /// own from the next message. It works in `project`, such as a worktree of
    /// `from`'s, or else in `from`'s project; a server that predates `project`
    /// ignores it.
    case fork(session: SessionId, from: SessionId, project: ProjectId? = nil)
}

/// Which Claude tool approvals the user may grant for the rest of a conversation.
public enum AgentApprovalScope {
    /// Questions and plan approvals stay the user's to answer each time.
    public static func canAlwaysAllow(_ tool: String) -> Bool {
        !tool.isEmpty && tool.utf8.count <= 256 && !["AskUserQuestion", "ExitPlanMode", "Tool approval"].contains(tool)
    }
}
