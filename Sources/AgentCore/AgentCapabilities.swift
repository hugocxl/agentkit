/// Optional backend features. A text-and-tool transport can use an empty set;
/// the native UI then omits controls that the backend cannot honor.
///
/// A transport declares what it handles by setting `AgentConnection.capabilities` before
/// the connection is shown. The default is `all`, as it was before capabilities existed,
/// so a transport that sets nothing claims every feature here; declare the exact set:
///
/// ```swift
/// var connection = AgentConnection(session: session, project: project, provider: .claude,
///                                  request: transport.handle, observe: transport.changes)
/// connection.capabilities = [.promptQueue, .attachments]   // no model menu, plan mode or steering
/// ```
///
/// A feature's requests that the transport can't handle should throw `ErrorCode.unsupported`.
/// The conversation then stops offering plan mode or Send Now for the rest of its life
/// after the first refusal, instead of failing on each use.
public struct AgentCapabilities: OptionSet, Sendable {
    /// The bit set of features.
    public let rawValue: UInt16
    /// Accepts any bits, so a newer backend's extra features are ignored.
    public init(rawValue: UInt16) { self.rawValue = rawValue }
    /// Whether the composer offers a model and reasoning menu.
    public static let modelSelection = Self(rawValue: 1 << 0)
    /// Whether the composer offers plan mode.
    public static let planMode = Self(rawValue: 1 << 1)
    /// Whether the composer accepts attachments.
    public static let attachments = Self(rawValue: 1 << 2)
    /// Whether prompts sent while the agent works are queued for it.
    public static let promptQueue = Self(rawValue: 1 << 3)
    /// Whether the backend offers its provider's own slash commands.
    public static let providerCommands = Self(rawValue: 1 << 4)
    /// The backend can hand a queued prompt to the running turn (`deliverQueued` while working),
    /// so the composer offers Send Now beside the default of queueing.
    public static let steering = Self(rawValue: 1 << 5)
    /// The backend takes `AgentConversationRequest.setNativePermissionMode`, so the composer
    /// offers the provider's own permission modes. Not in `all`: a backend that predates the
    /// request can't decode it, so a host opts in for a backend it knows has it.
    public static let nativePermissionModes = Self(rawValue: 1 << 6)
    /// Every feature but `nativePermissionModes`; the default of a connection, kept for
    /// transports written before capabilities. A new transport should list its own.
    public static let all: Self = [.modelSelection, .planMode, .attachments, .promptQueue, .providerCommands, .steering]
}
