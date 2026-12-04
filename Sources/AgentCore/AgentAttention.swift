import Foundation

/// Why a conversation wants the person's attention, so a host can badge it while it isn't
/// on screen, such as in a collapsed inspector, and decide on notifications itself.
///
/// The runtime derives it as the conversation changes and keeps it on the snapshot
/// (`AgentChatSnapshot.attention`). Requests and questions last until they are answered;
/// a finished or failed turn lasts until the host marks the conversation seen with
/// `AgentConversationRequest.markSeen`. Absent from servers that predate it.
public struct AgentAttention: Codable, Hashable, Sendable {
    /// Unknown reasons from newer backends round-trip; a host treats them as "look at it".
    public struct Reason: RawRepresentable, Codable, Hashable, Sendable {
        /// The reason's wire string; reasons from newer backends round-trip.
        public var rawValue: String
        /// Accepts any string so a newer reason survives.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }

        /// The agent waits for the person to allow or deny something.
        public static let needsApproval = Reason(rawValue: "needsApproval")
        /// The agent asked questions only the person can answer.
        public static let needsInput = Reason(rawValue: "needsInput")
        /// A turn finished, and nobody has looked since.
        public static let finished = Reason(rawValue: "finished")
        /// A turn failed, and nobody has looked since.
        public static let failed = Reason(rawValue: "failed")
    }

    /// Why the person is wanted.
    public var reason: Reason
    /// When it began.
    public var since: Date
    /// The conversation's revision when it began, for hosts that order or deduplicate.
    public var revision: UInt64

    /// An attention signal.
    public init(reason: Reason, since: Date, revision: UInt64) {
        self.reason = reason; self.since = since; self.revision = revision
    }

    /// Whether only the person answering ends it, rather than marking the conversation seen.
    public var waitsForAnswer: Bool { reason == .needsApproval || reason == .needsInput }
}
