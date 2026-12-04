import Foundation

/// A tool call an agent asks permission for, as a host's `AgentPermissionPolicy` sees it.
///
/// It carries what the provider said about the call in one shape for every provider: the
/// tool's name, what kind of action it is, and the command, files and web host it touches
/// when the provider names them. Anything the provider left out is nil or empty, so a policy
/// should treat a missing subject as unknown, not as harmless.
public struct AgentPermissionRequest: Sendable, Hashable {
    /// What a tool call does, as far as AgentKit can tell from the provider's request.
    public struct Kind: RawRepresentable, Sendable, Hashable {
        /// The kind's wire string; a host should treat one it doesn't know like `.other`.
        public var rawValue: String
        /// Accepts any string so a newer kind survives.
        public init(rawValue: String) { self.rawValue = rawValue }

        /// Reads or searches files: Claude's `Read`, `Glob` and `Grep`, an ACP `read` or `search`.
        public static let read = Kind(rawValue: "read")
        /// Creates, changes, moves or deletes files: Claude's `Edit` and `Write`, a Codex file
        /// change, an ACP `edit`, `move` or `delete`.
        public static let edit = Kind(rawValue: "edit")
        /// Runs a shell command: Claude's `Bash`, a Codex command, an ACP `execute`.
        public static let command = Kind(rawValue: "command")
        /// Reaches the network: Claude's `WebFetch` and `WebSearch`, an ACP `fetch`, a Codex
        /// command's network access.
        public static let network = Kind(rawValue: "network")
        /// Anything else, such as an MCP server's tool or a request for more permissions.
        public static let other = Kind(rawValue: "other")
    }

    /// The provider that asks.
    public var provider: AgentChatProvider
    /// The tool by the provider's own name, such as `Bash`, `mcp__github__create_issue`,
    /// Codex's `commandExecution` or an ACP agent's tool title.
    public var tool: String
    /// What the call does.
    public var kind: Kind
    /// The shell command it runs, for a command.
    public var command: String?
    /// The files or folders it names, absolute where the provider gave them so, else as given.
    public var paths: [String]
    /// The web host it reaches, lowercased, for a network call that names one. It is nil when
    /// the address isn't one `AgentWebOrigin` reads unambiguously, such as one with a user
    /// name, a backslash or a scheme other than `http` and `https`: a policy that allows
    /// some domains should ask, or deny, when it is nil.
    public var domain: String?
    /// The conversation's working folder.
    public var workingDirectory: String
    /// The tool call's input as the provider sent it, as JSON, for a policy that needs more.
    public var input: AgentJSONValue?

    /// A request; only the provider, tool, kind and working folder are required, and what the provider didn't name stays empty.
    public init(provider: AgentChatProvider, tool: String, kind: Kind, command: String? = nil, paths: [String] = [],
                domain: String? = nil, workingDirectory: String, input: AgentJSONValue? = nil) {
        self.provider = provider; self.tool = tool; self.kind = kind; self.command = command
        self.paths = paths; self.domain = domain; self.workingDirectory = workingDirectory; self.input = input
    }

    /// Whether the call names at least one path and every path it names lies inside `folder`
    /// (the working folder when nil), relative paths taken from the working folder and `..`
    /// resolved. Symbolic links aren't followed, so a link inside the folder that points out
    /// of it counts as inside: pair it with the provider's own sandbox when that matters.
    public func pathsAreInside(_ folder: String? = nil) -> Bool {
        let root = URL(fileURLWithPath: folder ?? workingDirectory).standardizedFileURL.path
        guard !paths.isEmpty, root.hasPrefix("/") else { return false }
        let base = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        return paths.allSatisfy { path in
            let resolved = (path.hasPrefix("/") ? URL(fileURLWithPath: path) : URL(fileURLWithPath: path, relativeTo: base))
                .standardizedFileURL.path
            return resolved == root || resolved.hasPrefix(root == "/" ? "/" : root + "/")
        }
    }
}

/// What a permission policy decides for one tool call.
public enum AgentPermissionDecision: Sendable, Hashable {
    /// The call runs without asking.
    case allow
    /// The call is refused without asking; `reason` is told to the agent, where its provider
    /// takes one, and shown in the conversation.
    case deny(reason: String)
    /// AgentKit decides as it would without a policy: the conversation's standing approvals
    /// and access mode, then the person.
    case ask
}

/// A host's rules for the tool calls agents ask permission for, consulted before anyone is asked.
///
/// AgentKit asks the policy first for every tool approval a Claude, Codex or ACP provider
/// requests. `.deny` refuses the call whatever the access mode or the approvals the person
/// granted, and tells the agent why; `.allow` runs it, even in Ask every time; `.ask` leaves
/// it to the conversation's approvals and access mode, then the person, exactly as without a
/// policy. Questions an agent asks the person, plan approvals and MCP servers' prompts never
/// reach it.
///
/// The policy only sees calls the provider asks about: a provider allowed to run a tool
/// without asking, such as Claude reading files inside the project, runs it unasked. While a
/// policy is set AgentKit therefore has Codex in Full access ask about its commands, which
/// it allows unless the policy denies them, doesn't move ACP agents into their own
/// unprompted modes, and keeps Claude Code out of its native Auto and Accept edits modes
/// (see `AgentNativePermissionMode`), so a deny can hold. Standing approvals the person
/// grants while a policy is set live in AgentKit, never in the provider, so they are weighed
/// after the policy: Codex's “for the session” and exec-policy rules and an ACP agent's
/// “always allow” are answered once, and AgentKit keeps a grant of the exact command, or a
/// prefix its strict matcher offers. Those that AgentKit can't keep, as for file changes, aren't
/// offered. Without a policy, Codex's and ACP agents' own standing choices reach them as the
/// card describes, and one made then outlasts a policy set later. An `.allow` answers the call
/// once: an ACP agent that offers only “always allow” can only be declined while a policy is
/// set. An `.allow` for an edit of a protected path asks instead; see `protectedPaths`.
///
/// The policy is read at each request, so one set or changed while conversations run
/// applies to their next request, and to a provider's own prompting mode from its next turn.
///
/// `decide` runs on an internal queue for each request, so it must be quick and must not
/// block or call back into the conversation. A policy that throws away input it doesn't
/// understand should answer `.ask`.
///
/// ```swift
/// // Reads inside the project run; the network is off limits; everything else is asked.
/// let policy = AgentPermissionPolicy { request in
///     switch request.kind {
///     case .network: return .deny(reason: "This app keeps agents offline.")
///     case .read where request.pathsAreInside(): return .allow
///     default: return .ask
///     }
/// }
/// // Given as the workspace opens, it covers the conversations it resumes as it opens.
/// let workspace = try AgentWorkspace(folder: projectFolder, permissionPolicy: policy)
/// ```
public struct AgentPermissionPolicy: Sendable {
    private let identity = UUID()
    private let rule: @Sendable (AgentPermissionRequest) -> AgentPermissionDecision
    /// Files and folders whose edits are always the person's to allow: an `.allow` for an
    /// edit of one, like a standing grant, Accept edits or Full access, asks instead. The
    /// standard list by default; see `AgentProtectedPaths`.
    public var protectedPaths = AgentProtectedPaths.standard

    /// A policy that answers each request with `decide`.
    public init(_ decide: @escaping @Sendable (AgentPermissionRequest) -> AgentPermissionDecision) {
        rule = decide
    }

    /// The policy's decision for `request`. A deny without a reason gets one, so the agent
    /// always learns why.
    public func decide(_ request: AgentPermissionRequest) -> AgentPermissionDecision {
        switch rule(request) {
        case .deny(let reason):
            let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return .deny(reason: reason.isEmpty ? "The app's permission policy doesn't allow this." : String(reason.prefix(1000)))
        case let decision: return decision
        }
    }

    /// Asks `first`, then `second` when `first` answers `.ask`: `first`'s allow and deny win.
    /// It protects the paths either protects.
    public static func first(_ first: AgentPermissionPolicy, then second: AgentPermissionPolicy) -> AgentPermissionPolicy {
        var combined = AgentPermissionPolicy { request in
            let decision = first.decide(request)
            return decision == .ask ? second.decide(request) : decision
        }
        combined.protectedPaths = AgentProtectedPaths(folders: first.protectedPaths.folders.union(second.protectedPaths.folders),
                                                      files: first.protectedPaths.files.union(second.protectedPaths.files))
        return combined
    }
}

extension AgentPermissionPolicy: Equatable {
    /// Two policies are equal when they are the same one, protecting the same paths.
    public static func == (lhs: AgentPermissionPolicy, rhs: AgentPermissionPolicy) -> Bool {
        lhs.identity == rhs.identity && lhs.protectedPaths == rhs.protectedPaths
    }
}
