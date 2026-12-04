import Foundation

/// Requests about one agent conversation that reply with something other than its
/// snapshot. A server that predates one of them can't decode it and replies
/// `unsupported`, so clients fall back or say the server needs an update.
public enum AgentConversationRequest: Codable, Hashable, Sendable {
    /// The steps of the agent the tool call `toolUseID` started: the newest page of them.
    case subagentSteps(session: SessionId, toolUseID: String)
    /// Puts files a turn changed back as they were before it: `paths` of the turn's
    /// changed files, or all of them when nil. Files changed again since the turn are
    /// left alone and listed in the reply's `conflicts`, unless `force`.
    case revert(session: SessionId, checkpoint: String, paths: [String]?, force: Bool)
    /// The conversation as it is now, with only the items that changed after `revision`;
    /// see `AgentChatDelta`.
    case readSince(session: SessionId, revision: UInt64)
    /// Like `AgentChatRequest.fork`, but the new conversation `session` holds only what
    /// `from` said before its user message `at`, and its provider continues from there.
    /// Idempotent. Only providers that can resume at a message support it.
    case fork(session: SessionId, from: SessionId, project: ProjectId?, at: String)
    /// The whole output of the tool item `item`, when the transcript keeps only part.
    case toolOutput(session: SessionId, item: String)
    /// Items the conversation no longer holds because it grew past its size limit, from
    /// the server's archive of them: up to `limit` that came before archive position
    /// `before`, or the newest when nil.
    case earlier(session: SessionId, before: Int?, limit: Int)
    /// Up to `limit` of the agent's steps that came before step `before`, counted from its
    /// first step, as `AgentSubagentSteps.start` counts them.
    case subagentStepsPage(session: SessionId, toolUseID: String, before: Int, limit: Int)
    /// Edit from Here: the conversation goes back to before its user message `at`, and its
    /// provider continues from there. What it held before is kept whole as the archived
    /// conversation `archive`, as a clear keeps it. With `restoreFiles`, the files the
    /// removed turns changed are first put back as they were before `at`'s turn; files
    /// changed since are listed in the reply's conflicts and nothing changes, unless `force`.
    /// Refused unless the conversation is still at `revision`. Only turns marked
    /// `rewindable` can be rewound to.
    case rewind(session: SessionId, at: String, archive: SessionId, revision: UInt64, restoreFiles: Bool, force: Bool)
    /// Records the file changes of the turn begun by user message `turn` again, from its
    /// original baseline, after recording them failed.
    case retryCheckpoint(session: SessionId, turn: String)
    /// Stops one background task or agent, by `AgentSubagent.id`, leaving the conversation
    /// and its other work running. Replies `snapshot`, with the agent marked
    /// `stopRequested` until the provider says it ended. Providers that can't stop one
    /// task answer `unsupported`.
    case stopTask(session: SessionId, task: String)
    /// The host showed the conversation as of `revision`: a finished or failed turn's
    /// `AgentChatSnapshot.attention` from then or before ends. Requests and questions
    /// still waiting for an answer keep theirs. Replies `snapshot`.
    case markSeen(session: SessionId, revision: UInt64)
    /// Sets the provider's own permission mode, such as Claude Code's Accept edits, beside
    /// the access mode; nil returns to the provider's default. It applies from the next
    /// message. Replies `snapshot`; a backend refuses a mode its provider lacks, or one the
    /// host's permission policy rules out, with `unsupported` and the reason.
    case setNativePermissionMode(session: SessionId, mode: AgentNativePermissionMode?)
}

/// The answer to an `AgentConversationRequest`, one case for each kind of request.
public enum AgentConversationReply: Codable, Hashable, Sendable {
    case subagentSteps(AgentSubagentSteps)
    case revert(AgentRevertReply)
    case delta(AgentChatDelta)
    case forked(AgentChatSnapshot)
    case toolOutput(AgentToolOutput)
    case earlier(AgentEarlierItems)
    case rewound(AgentRewindReply)
    /// The conversation as it is after the request.
    case snapshot(AgentChatSnapshot)
}

/// What Edit from Here did. With `files.conflicts`, nothing changed and `snapshot` is nil.
public struct AgentRewindReply: Codable, Hashable, Sendable {
    /// The rewound conversation.
    public var snapshot: AgentChatSnapshot?
    /// The files put back, or those changed since that stopped it.
    public var files: AgentRevertReply

    /// A reply; `snapshot` is nil when conflicts stopped the rewind.
    public init(snapshot: AgentChatSnapshot?, files: AgentRevertReply = AgentRevertReply()) {
        self.snapshot = snapshot
        self.files = files
    }
}

/// Archived items in conversation order: `items` start at archive position `start`, of
/// `total` archived. Items dropped before the archive existed aren't in it.
public struct AgentEarlierItems: Codable, Hashable, Sendable {
    /// The archived items of this page, oldest first.
    public var items: [AgentChatItem]
    /// The archive position of the first item in `items`.
    public var start: Int
    /// How many items the archive holds.
    public var total: Int

    /// One page of archived items.
    public init(items: [AgentChatItem], start: Int, total: Int) {
        self.items = items; self.start = start; self.total = total
    }

    /// The most items one page holds.
    public static let maxItems = 100
    /// A page stops before this many bytes of items, whatever `limit` asked for.
    public static let maxBytes = 4 * 1024 * 1024
    /// A page also stops before its items take this many bytes as JSON, half a frame,
    /// since escaping can multiply text several times over.
    public static let maxEncodedBytes = AgentLimits.maxFrame / 2
}

/// A tool's whole output, up to `maximumBytes`.
public struct AgentToolOutput: Codable, Hashable, Sendable {
    /// The ID of the tool row the output belongs to.
    public var item: String
    /// The output, cut to `maximumBytes` when it was longer.
    public var text: String
    /// The output was longer than the part kept.
    public var truncated: Bool

    /// A tool's output for `item`.
    public init(item: String, text: String, truncated: Bool = false) {
        self.item = item; self.text = text; self.truncated = truncated
    }

    /// The most output bytes kept and sent.
    public static let maximumBytes = 4 * 1024 * 1024
    /// The most `text` takes as JSON, half a frame, since escaping can multiply it.
    public static let maximumEncodedBytes = AgentLimits.maxFrame / 2
}

/// A conversation read relative to a revision the client holds: every header field as
/// now, the order of every item by ID, and the items that changed after `since`. A
/// client applies it to its snapshot at `since`; an ID it holds no item for means it
/// must read the whole conversation instead.
public struct AgentChatDelta: Codable, Hashable, Sendable {
    /// The conversation now; `items` holds only the changed ones.
    public var snapshot: AgentChatSnapshot
    /// The revision of the snapshot the delta applies to.
    public var since: UInt64
    /// Every item now, in order.
    public var itemIDs: [String]

    /// A delta from revision `since`, with `snapshot` holding only the items that changed.
    public init(snapshot: AgentChatSnapshot, since: UInt64, itemIDs: [String]) {
        self.snapshot = snapshot
        self.since = since
        self.itemIDs = itemIDs
    }

    /// The conversation now, from `base` at `since`, or nil when `base` lacks an item the
    /// delta didn't send or doesn't match.
    public func applied(to base: AgentChatSnapshot) -> AgentChatSnapshot? {
        guard base.session == snapshot.session, base.revision == since else { return nil }
        var known: [String: AgentChatItem] = [:]
        known.reserveCapacity(base.items.count)
        for item in base.items { known[item.id] = item }
        for item in snapshot.items { known[item.id] = item }
        var items: [AgentChatItem] = []
        items.reserveCapacity(itemIDs.count)
        for id in itemIDs {
            guard let item = known[id] else { return nil }
            items.append(item)
        }
        var result = snapshot
        result.items = items
        return result
    }
}

/// What a revert did. With `conflicts`, nothing changed: those files no longer match
/// what the turn left, and reverting them needs `force`.
public struct AgentRevertReply: Codable, Hashable, Sendable {
    /// The files put back as they were.
    public var reverted: [String]
    /// The files that changed again since the turn and so were left alone.
    public var conflicts: [String]
    /// Files already as they were before the turn, as after another client's revert; they
    /// needed no change. Nil from runtimes that predate it.
    public var unchanged: [String]?

    /// A revert's result.
    public init(reverted: [String] = [], conflicts: [String] = [], unchanged: [String]? = nil) {
        self.reverted = reverted
        self.conflicts = conflicts
        self.unchanged = unchanged
    }
}

/// An agent's own tool calls and text, newest kept, or one page of them. The server
/// saves them with the conversation, bounded, so a finished agent's steps outlast its
/// provider process and a server restart; earlier servers held them only in memory.
public struct AgentSubagentSteps: Codable, Hashable, Sendable {
    /// The ID of the tool call that started the agent.
    public var toolUseID: String
    /// The steps in order, oldest first.
    public var items: [AgentChatItem]
    /// The steps' revision, as `AgentSubagent.stepsRevision` reports it.
    public var revision: UInt64?
    /// The position of the first item among every step the agent took, from zero.
    public var start: Int?
    /// How many steps the agent took, kept or not.
    public var total: Int?
    /// How many of its first steps the server no longer keeps: positions below this are gone.
    public var omitted: Int?
    /// The server keeps no steps of this agent: they were never saved, as by a server
    /// that predates saving them, or gave way to newer agents'.
    public var unavailable: Bool?

    /// A page of an agent's steps; the position fields are optional because earlier servers sent none.
    public init(toolUseID: String, items: [AgentChatItem], revision: UInt64? = nil, start: Int? = nil,
                total: Int? = nil, omitted: Int? = nil, unavailable: Bool? = nil) {
        self.toolUseID = toolUseID
        self.items = items
        self.revision = revision
        self.start = start
        self.total = total
        self.omitted = omitted
        self.unavailable = unavailable
    }

    /// One reply's bounds.
    public static let maxItems = 200
    /// The most bytes of items one reply holds.
    public static let maxBytes = 256 * 1024
    /// What the server keeps of one agent, newest first.
    public static let savedItems = 2000
    /// The most bytes of steps the server keeps for one agent.
    public static let savedBytes = 4 * 1024 * 1024
    /// Agents a conversation keeps steps for, most recently changed first.
    public static let savedAgents = 64
}

extension AgentConversationRequest {
    /// The conversation the request is about, whichever kind it is.
    public var session: SessionId {
        switch self {
        case .subagentSteps(let session, _), .revert(let session, _, _, _), .readSince(let session, _),
             .fork(let session, _, _, _), .toolOutput(let session, _), .earlier(let session, _, _),
             .subagentStepsPage(let session, _, _, _),
             .rewind(let session, _, _, _, _, _), .retryCheckpoint(let session, _),
             .stopTask(let session, _), .markSeen(let session, _), .setNativePermissionMode(let session, _): session
        }
    }

    /// Throws `.badRequest` when an ID, path list or limit is outside what a server accepts, so a transport can refuse a request before acting on it.
    public func validate() throws(ErrorCode) {
        switch self {
        case .subagentSteps(_, let toolUseID):
            guard !toolUseID.isEmpty, toolUseID.utf8.count <= 1024 else { throw .badRequest }
        case .subagentStepsPage(_, let toolUseID, let before, let limit):
            guard !toolUseID.isEmpty, toolUseID.utf8.count <= 1024, before >= 0,
                  (1...AgentSubagentSteps.maxItems).contains(limit) else { throw .badRequest }
        case .revert(_, let checkpoint, let paths, _):
            guard UUID(uuidString: checkpoint) != nil, (paths?.count ?? 0) <= 4096,
                  (paths ?? []).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 16 * 1024 && !$0.contains("\0") }) else { throw .badRequest }
        case .readSince: break
        case .toolOutput(_, let item):
            guard !item.isEmpty, item.utf8.count <= 1024 else { throw .badRequest }
        case .fork(let session, let from, _, let at):
            guard session != from, !at.isEmpty, at.utf8.count <= 1024 else { throw .badRequest }
        case .earlier(_, let before, let limit):
            guard (1...AgentEarlierItems.maxItems).contains(limit), (before ?? 0) >= 0 else { throw .badRequest }
        case .rewind(let session, let at, let archive, _, _, _):
            guard session != archive, !at.isEmpty, at.utf8.count <= 1024 else { throw .badRequest }
        case .retryCheckpoint(_, let turn):
            guard !turn.isEmpty, turn.utf8.count <= 1024 else { throw .badRequest }
        case .stopTask(_, let task):
            guard !task.isEmpty, task.utf8.count <= 1024 else { throw .badRequest }
        case .markSeen: break
        case .setNativePermissionMode(_, let mode):
            guard (mode?.rawValue.utf8.count ?? 0) <= 64 else { throw .badRequest }
        }
    }
}

extension AgentConversationReply {
    /// Throws `.badRequest` when a reply is outside what a client accepts, such as lists too long or encoded larger than a wire frame allows.
    public func validate() throws(ErrorCode) {
        switch self {
        case .subagentSteps(let steps):
            guard steps.toolUseID.utf8.count <= 1024, steps.items.count <= AgentSubagentSteps.maxItems,
                  (steps.start ?? 0) >= 0, (steps.omitted ?? 0) >= 0, (steps.total ?? 0) >= (steps.start ?? 0) + steps.items.count || steps.total == nil,
                  steps.items.reduce(0, { $0 + $1.transcriptByteCount }) <= AgentSubagentSteps.maxBytes + 64 * 1024,
                  steps.items.allSatisfy({ $0.id.utf8.count <= 1024 }) else { throw .badRequest }
        case .revert(let reply):
            guard reply.reverted.count + reply.conflicts.count + (reply.unchanged?.count ?? 0) <= 8192,
                  (try? WireJSON.encode(reply).count).map({ $0 < AgentLimits.maxFrame - 1024 }) ?? false else { throw .badRequest }
        case .rewound(let reply):
            try reply.snapshot?.validate()
            guard reply.files.reverted.count + reply.files.conflicts.count + (reply.files.unchanged?.count ?? 0) <= 8192,
                  (try? WireJSON.encode(reply).count).map({ $0 < AgentLimits.maxFrame - 1024 }) ?? false else { throw .badRequest }
        case .snapshot(let snapshot):
            try snapshot.validate()
        case .forked(let snapshot):
            try snapshot.validate()
        case .toolOutput(let output):
            guard output.item.utf8.count <= 1024, output.text.utf8.count <= AgentToolOutput.maximumBytes else { throw .badRequest }
        case .earlier(let page):
            guard page.items.count <= AgentEarlierItems.maxItems, page.start >= 0, page.start + page.items.count <= page.total,
                  page.items.allSatisfy({ $0.id.utf8.count <= 1024 }),
                  page.items.reduce(0, { $0 + $1.transcriptByteCount }) <= AgentEarlierItems.maxBytes + 64 * 1024 else { throw .badRequest }
        case .delta(let delta):
            let ids = Set(delta.itemIDs)
            guard delta.itemIDs.count <= 512, ids.count == delta.itemIDs.count, delta.itemIDs.allSatisfy({ $0.utf8.count <= 1024 }),
                  delta.snapshot.items.count <= 512, delta.snapshot.items.allSatisfy({ ids.contains($0.id) }),
                  delta.snapshot.items.reduce(0, { $0 + $1.transcriptByteCount }) <= 512 * 1024,
                  (delta.snapshot.turns?.count ?? 0) <= 512, (delta.snapshot.subagents?.count ?? 0) <= AgentSubagent.maxCount,
                  (try? WireJSON.encode(delta).count).map({ $0 < AgentLimits.maxFrame - 1024 }) ?? false else { throw .badRequest }
        }
    }
}
