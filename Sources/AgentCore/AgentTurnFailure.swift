import Foundation

/// Why a turn, or the agent running it, failed, in a form a client can act on: a kind, one
/// short sentence for the person, a diagnostic for a disclosure or a log, and the recovery
/// that helps.
///
/// The runtime keeps it on the failed turn (`AgentChatTurn.failure`) and on the error notice
/// it adds (`AgentChatItem.failure`), beside the notice's text. Both fields are optional, so
/// transcripts saved before failures were typed load unchanged, and kinds or recoveries a
/// newer backend adds decode and round-trip.
public struct AgentTurnFailure: Codable, Hashable, Sendable {
    /// What went wrong. Unknown kinds from newer backends round-trip; treat them as `unknown`.
    public struct Kind: RawRepresentable, Codable, Hashable, Sendable {
        /// The kind's wire string; kinds from newer backends round-trip.
        public var rawValue: String
        /// Accepts any string so a newer kind survives.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }

        /// The provider isn't signed in, or its sign-in expired or was refused.
        public static let authenticationRequired = Kind(rawValue: "authenticationRequired")
        /// The account's usage or rate limit stopped the turn.
        public static let usageLimit = Kind(rawValue: "usageLimit")
        /// The provider's service was overloaded or briefly unavailable.
        public static let overloaded = Kind(rawValue: "overloaded")
        /// The conversation no longer fits the model's context window.
        public static let contextTooLong = Kind(rawValue: "contextTooLong")
        /// The provider couldn't reach its service.
        public static let network = Kind(rawValue: "network")
        /// The provider's command line tool isn't installed or can't be run.
        public static let missingCLI = Kind(rawValue: "missingCLI")
        /// The provider no longer has the session the conversation resumes.
        public static let sessionNotFound = Kind(rawValue: "sessionNotFound")
        /// The turn was cancelled rather than failing.
        public static let cancelled = Kind(rawValue: "cancelled")
        /// The provider's process exited or stopped answering.
        public static let processCrashed = Kind(rawValue: "processCrashed")
        /// Anything else.
        public static let unknown = Kind(rawValue: "unknown")
    }

    /// What the person can do about it. Unknown recoveries from newer backends round-trip;
    /// a client that doesn't know one offers nothing for it.
    public struct Recovery: RawRepresentable, Codable, Hashable, Sendable {
        /// The recovery's wire string; recoveries from newer backends round-trip.
        public var rawValue: String
        /// Accepts any string so a newer recovery survives.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }

        /// Sign the provider in, such as from the host's provider settings.
        public static let signIn = Recovery(rawValue: "signIn")
        /// Send the message again.
        public static let retry = Recovery(rawValue: "retry")
        /// Compact the conversation (`/compact`), then send again.
        public static let compact = Recovery(rawValue: "compact")
        /// Choose another model, or another provider.
        public static let chooseModel = Recovery(rawValue: "chooseModel")
        /// Install the provider's command line tool, or point the provider at it.
        public static let installCLI = Recovery(rawValue: "installCLI")
        /// Wait until the usage limit resets, or retry then.
        public static let waitForReset = Recovery(rawValue: "waitForReset")
    }

    /// What went wrong, as a category a client can act on.
    public var kind: Kind
    /// One short sentence for the person, at most `maxMessageBytes`.
    public var message: String
    /// What the provider said, for a disclosure or a log: redacted and at most
    /// `maxDetailBytes`. Never shown as the headline.
    public var detail: String?
    /// The step most likely to help, when there is one.
    public var recovery: Recovery?
    /// The provider's own code for it, such as `overloaded_error`, `529` or `-32002`.
    public var code: String?

    /// A failure; `message`, `detail` and `code` are cut to their limits, and an empty `detail` becomes nil.
    public init(kind: Kind, message: String, detail: String? = nil, recovery: Recovery? = nil, code: String? = nil) {
        self.kind = kind
        self.message = Self.bounded(message, bytes: Self.maxMessageBytes)
        let trimmed = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = trimmed.flatMap { $0.isEmpty ? nil : Self.bounded($0, bytes: Self.maxDetailBytes) }
        self.recovery = recovery
        self.code = code.map { Self.bounded($0, bytes: 64) }
    }

    /// The longest a message may be, in bytes.
    public static let maxMessageBytes = 512
    /// The longest a detail may be, in bytes.
    public static let maxDetailBytes = 2048

    /// The service may well answer if asked again shortly.
    public var isTransient: Bool { kind == .overloaded || kind == .network }

    /// Whether a queued prompt would fail the same way until the person acts, so a queue
    /// waits after this failure instead of delivering its next prompt.
    public var holdsQueue: Bool {
        switch kind {
        case .authenticationRequired, .usageLimit, .contextTooLong, .missingCLI, .overloaded, .network, .processCrashed: true
        default: false
        }
    }

    /// `text` within `bytes`, cut between characters.
    static func bounded(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= bytes - 3 else { break }
            result.append(character)
        }
        return result + "…"
    }

    /// A bound on its encoded size for transcript budgets.
    public var transcriptByteCount: Int {
        64 + message.utf8.count + (detail?.utf8.count ?? 0) + (code?.utf8.count ?? 0) + kind.rawValue.utf8.count
            + (recovery?.rawValue.utf8.count ?? 0)
    }
}
