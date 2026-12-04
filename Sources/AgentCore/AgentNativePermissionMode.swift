import Foundation

/// A permission mode the provider itself enforces, beside AgentKit's `AgentAccessMode`.
///
/// `AgentAccessMode` is how AgentKit answers the approvals a provider asks for. A native mode
/// changes what the provider asks about at all: Claude Code's `acceptEdits` applies file edits
/// in the working folder without asking, and its `auto` lets Claude's own reviewer decide
/// which tool calls need the person. What the provider still asks about goes through the host's
/// `AgentPermissionPolicy`, the conversation's approvals and its access mode, as before.
///
/// A host's permission policy must see every call it might deny, so while one is set Claude
/// Code itself stays in its default mode, asking about everything: Auto is refused, with a
/// notice, as Claude's reviewer would approve calls the policy never sees; Accept edits is
/// applied by AgentKit instead, which, after the policy answered `.ask` and before the access
/// mode, allows edits whose real location is inside the working folder.
///
/// It is kept on the conversation (`AgentChatSnapshot.nativePermissionMode`) apart from the
/// access mode, so readers that predate it keep decoding the access mode they know. Only
/// Claude Code takes one; a CLI that refuses a mode, as an older one refuses `auto`, leaves
/// the conversation without it and says why. Unknown modes from newer backends round-trip
/// in the record but never reach the CLI: the runtime drops them and says so.
public struct AgentNativePermissionMode: RawRepresentable, Codable, Hashable, Sendable {
    /// The mode's wire string; a mode this build doesn't know round-trips but is never sent to the CLI.
    public var rawValue: String
    /// Accepts any string so a newer mode survives.
    public init(rawValue: String) { self.rawValue = rawValue }
    /// Reads the wire string.
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    /// Writes the wire string.
    public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }

    /// Claude Code applies file edits without asking; commands and the rest still ask.
    public static let acceptEdits = AgentNativePermissionMode(rawValue: "acceptEdits")
    /// Claude Code's own reviewer approves routine tool calls and asks about the rest.
    public static let auto = AgentNativePermissionMode(rawValue: "auto")

    /// The modes a provider takes; none for providers without native modes.
    public static func available(for provider: AgentChatProvider) -> [AgentNativePermissionMode] {
        provider == .claude ? [.acceptEdits, .auto] : []
    }

    /// What a menu calls it.
    public var title: String {
        switch self {
        case .acceptEdits: "Accept edits"
        case .auto: "Auto (Claude reviews)"
        default: rawValue
        }
    }

    /// What it lets the provider do, in a sentence, for a menu's help.
    public var help: String {
        switch self {
        case .acceptEdits: "Claude Code edits files in the working folder without asking. Commands and everything else still ask."
        case .auto: "Claude's own reviewer approves routine tool calls and asks you about the rest."
        default: "A permission mode this version of AgentKit doesn't know."
        }
    }
}
