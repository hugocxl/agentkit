import AgentCore
import Observation

/// What a host shows about a conversation outside it: its title, its provider, whether
/// the agent is working, and whether it wants the person's attention.
///
/// Every `AgentConversationViewController` keeps one as `state`. It is `@Observable` and
/// assigns a property only when its value changes, so a SwiftUI view that reads it redraws
/// when the title, activity or attention changes rather than on every streamed word.
///
/// ```swift
/// struct AgentToolbarItem: View {
///     let conversation: AgentConversationViewController
///     var body: some View {
///         Label(conversation.state.title, systemImage: "sparkles")
///             .symbolEffect(.pulse, isActive: conversation.state.isWorking)
///     }
/// }
/// ```
///
/// Badge a collapsed inspector while the conversation wants a look. Attention for a
/// finished or failed turn ends by itself once the conversation is on screen with its
/// end in view; a pending approval or question lasts until it is answered.
///
/// ```swift
/// Button("Agent", systemImage: "sidebar.right") { showsInspector.toggle() }
///     .badge(conversation.state.needsAttention && !showsInspector ? "•" : nil)
///     .help(conversation.state.attention?.reason == .failed ? "The agent's last turn failed" : "Agent")
/// ```
@MainActor
@Observable
public final class AgentConversationState {
    /// The conversation's first prompt, or "Agent" before there is one.
    public private(set) var title = "Agent"
    /// Whether the agent is idle, working, waiting on an approval, failed, or closed.
    public private(set) var status: AgentChatStatus = .idle
    /// The kind of agent the next message goes to.
    public private(set) var provider: AgentChatProvider = .claude
    /// The configured provider the next message goes to, such as `claude-work`.
    public private(set) var providerID = ""
    /// Why the conversation wants the person's attention, from its snapshot: an approval
    /// or question waiting, or a turn that finished or failed since it was last on screen.
    /// Nil when nothing does, and from backends that predate attention.
    public private(set) var attention: AgentAttention?
    /// The provider's own permission mode the next message runs in, such as Claude Code's
    /// Accept edits; nil for its default. See `AgentNativePermissionMode`.
    public private(set) var nativePermissionMode: AgentNativePermissionMode?

    /// The ID of the oldest approval waiting for the person, which Allow Request and Deny
    /// Request act on; nil when none waits. A question the agent asked is not an approval.
    public private(set) var pendingApprovalID: String?
    /// Whether Allow Request can answer `pendingApprovalID`: false when the agent offered no
    /// single allow-once choice, which the person then picks on the card.
    private(set) var pendingApprovalAllows = false
    /// Whether Deny Request can answer `pendingApprovalID`.
    private(set) var pendingApprovalDenies = false
    /// Whether the conversation is open on a backend that takes plan mode.
    private(set) var canTogglePlan = false

    /// Whether the agent's turn is running, including while it waits on an approval.
    public var isWorking: Bool { status == .working || status == .waiting }
    /// Whether the conversation wants the person: it waits on them to allow or deny a
    /// request or answer a question, or a turn finished or failed while it was out of sight.
    /// Use `pendingApprovalID` to know whether an approval is what waits.
    public var needsAttention: Bool { status == .waiting || attention != nil }

    /// An empty state, before the conversation's first snapshot.
    public init() {}

    /// The values above, compared as one.
    struct Summary: Equatable {
        var title: String
        var status: AgentChatStatus
        var provider: AgentChatProvider
        var providerID: String
        var attention: AgentAttention? = nil
        var nativePermissionMode: AgentNativePermissionMode? = nil
        var pendingApprovalID: String? = nil
        var pendingApprovalAllows = false
        var pendingApprovalDenies = false
        var canTogglePlan = false
    }

    func update(_ summary: Summary) {
        if title != summary.title { title = summary.title }
        if status != summary.status { status = summary.status }
        if provider != summary.provider { provider = summary.provider }
        if providerID != summary.providerID { providerID = summary.providerID }
        if attention != summary.attention { attention = summary.attention }
        if nativePermissionMode != summary.nativePermissionMode { nativePermissionMode = summary.nativePermissionMode }
        if pendingApprovalID != summary.pendingApprovalID { pendingApprovalID = summary.pendingApprovalID }
        if pendingApprovalAllows != summary.pendingApprovalAllows { pendingApprovalAllows = summary.pendingApprovalAllows }
        if pendingApprovalDenies != summary.pendingApprovalDenies { pendingApprovalDenies = summary.pendingApprovalDenies }
        if canTogglePlan != summary.canTogglePlan { canTogglePlan = summary.canTogglePlan }
    }
}
