import Foundation

/// Server-observed timing and outcome for one accepted user message.
public struct AgentChatTurn: Codable, Hashable, Sendable {
    /// A terminal observation, independent of the conversation's reusable idle state.
    /// Unknown future outcomes round-trip without invalidating retained history.
    public struct Outcome: RawRepresentable, Codable, Hashable, Sendable {
        /// The outcome's wire string; outcomes from newer backends round-trip.
        public var rawValue: String
        /// Accepts any string so a newer outcome survives.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// The agent finished the turn.
        public static let completed = Self(rawValue: "completed")
        /// The person or the app stopped the turn.
        public static let interrupted = Self(rawValue: "interrupted")
        /// The turn ended in an error; `AgentChatTurn.failure` says which, when the runtime knows.
        public static let failed = Self(rawValue: "failed")
        /// The conversation closed while the turn was running.
        public static let cancelled = Self(rawValue: "cancelled")
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }
    }

    /// The ID of the user row, in the conversation's `items`, that opened the turn.
    public var userItemID: String
    /// When the message was accepted.
    public var startedAt: Date
    /// When the turn ended; nil while it runs.
    public var completedAt: Date?
    /// Where the conversation was when last observed for this turn.
    public var status: AgentChatStatus
    /// What the turn changed in the folder, once it is recorded; see `checkpointStatus`.
    public var checkpoint: AgentTurnCheckpoint?
    /// How the turn ended; nil while it runs.
    public var outcome: Outcome?
    /// When the agent began waiting for the user to answer an approval or question.
    public var waitingSince: Date?
    /// Seconds the turn spent waiting for the user before `waitingSince`.
    public var waited: TimeInterval?
    /// What the turn used and why it stopped, when the provider reports it.
    public var usage: AgentTurnUsage?
    /// Set when the provider's usage limit stopped the turn; absent from older backends.
    public var rateLimit: AgentTurnRateLimit?
    /// Where recording the turn's file changes stands; nil from runtimes that predate it,
    /// where `checkpoint` alone says the changes are ready.
    public var checkpointStatus: AgentTurnCheckpointStatus?
    /// The runtime can rewind the conversation to before this turn's message and continue
    /// the provider from there. Nil or false: Edit from Here is unavailable.
    public var rewindable: Bool?
    /// Why the turn failed, typed, when its outcome is `failed` and the runtime knows;
    /// absent from older backends and transcripts.
    public var failure: AgentTurnFailure?

    /// A turn that started at `startedAt`; the rest is filled in as it runs.
    public init(userItemID: String, startedAt: Date, completedAt: Date? = nil, status: AgentChatStatus = .working, checkpoint: AgentTurnCheckpoint? = nil, outcome: Outcome? = nil,
                waitingSince: Date? = nil, waited: TimeInterval? = nil) {
        self.userItemID = userItemID
        self.startedAt = startedAt
        self.completedAt = completedAt
        self.status = status
        self.checkpoint = checkpoint
        self.outcome = outcome
        self.waitingSince = waitingSince
        self.waited = waited
    }

    /// Seconds the agent has worked on the turn by `now`, leaving out time spent
    /// waiting for the user. It stops while the turn waits and once it completes.
    public func workingTime(at now: Date) -> TimeInterval {
        let end = completedAt ?? waitingSince ?? now
        return max(0, end.timeIntervalSince(startedAt) - (waited ?? 0))
    }

    /// Records a status change: waiting starts the pause, anything else ends it.
    public mutating func observe(_ status: AgentChatStatus, at now: Date) {
        self.status = status
        if status == .waiting {
            if waitingSince == nil { waitingSince = now }
        } else if let since = waitingSince {
            waited = (waited ?? 0) + max(0, now.timeIntervalSince(since))
            waitingSince = nil
        }
    }
}

/// A turn's tokens, cost, model and stop reason, as the provider reported them.
public struct AgentTurnUsage: Codable, Hashable, Sendable {
    /// Tokens the provider read for the turn.
    public var inputTokens: Int?
    /// Tokens the provider wrote for the turn.
    public var outputTokens: Int?
    /// What the turn cost in US dollars, when the provider reports a price.
    public var costUSD: Double?
    /// The model that answered.
    public var model: String?
    /// The provider's own reason, such as `end_turn` or `max_tokens`.
    public var stopReason: String?

    /// Usage as a provider reported it; every part is optional.
    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, costUSD: Double? = nil, model: String? = nil, stopReason: String? = nil) {
        self.inputTokens = inputTokens; self.outputTokens = outputTokens; self.costUSD = costUSD
        self.model = model; self.stopReason = stopReason
    }

    /// The turn ended because it hit a limit rather than because it was done.
    public var stoppedAtLimit: Bool {
        guard let stopReason else { return false }
        return ["max_tokens", "model_context_window_exceeded", "max_turns", "error_max_turns", "error_max_budget_usd"].contains(stopReason)
    }
}

/// Immutable per-turn worktree comparison. Missing counts mean binary, not zero.
public struct AgentTurnCheckpoint: Codable, Hashable, Sendable {
    /// A file a turn changed.
    public struct File: Codable, Hashable, Sendable {
        /// The file's path.
        public var path: String
        /// Lines added; nil for a binary file, not zero.
        public var additions: UInt64?
        /// Lines removed; nil for a binary file, not zero.
        public var deletions: UInt64?
        /// A changed file.
        public init(path: String, additions: UInt64?, deletions: UInt64?) {
            self.path = path; self.additions = additions; self.deletions = deletions
        }
    }
    /// The checkpoint's ID, a UUID that names its saved state.
    public var id: String
    /// The changed files, at most 64; `totalFiles` says how many there were.
    public var files: [File]
    /// How many files changed, which exceeds `files.count` when the list was cut.
    public var totalFiles: Int
    /// Lines added across all files.
    public var additions: UInt64
    /// Lines removed across all files.
    public var deletions: UInt64
    /// Whether `files` leaves some out.
    public var truncated: Bool

    /// A checkpoint of `totalFiles` changed files.
    public init(id: String, files: [File], totalFiles: Int, additions: UInt64, deletions: UInt64, truncated: Bool = false) {
        self.id = id; self.files = files; self.totalFiles = totalFiles
        self.additions = additions; self.deletions = deletions; self.truncated = truncated
    }
}

extension AgentTurnCheckpoint {
    /// Throws `.badRequest` unless the ID is a UUID and the file list is within its limits, so a transport can refuse a malformed one.
    public func validate() throws(ErrorCode) {
        guard UUID(uuidString: id) != nil, files.count <= 64, totalFiles >= files.count,
              files.allSatisfy({ !$0.path.isEmpty && $0.path.utf8.count <= 1024 && !$0.path.contains("\0") }) else {
            throw .badRequest
        }
    }
}

/// Where recording one turn's file changes stands. A ready turn's `checkpoint` says whether
/// it changed files; an unavailable one says why, and whether its original baseline is still
/// there to try again from.
public struct AgentTurnCheckpointStatus: Codable, Hashable, Sendable {
    /// Unknown future states round-trip and read as unavailable.
    public struct State: RawRepresentable, Codable, Hashable, Sendable {
        /// The state's wire string; unknown states read as unavailable.
        public var rawValue: String
        /// Accepts any string so a newer state survives.
        public init(rawValue: String) { self.rawValue = rawValue }
        /// The baseline or the turn's result is being recorded.
        public static let capturing = Self(rawValue: "capturing")
        /// The changes are recorded and `checkpoint` describes them.
        public static let ready = Self(rawValue: "ready")
        /// The changes could not be recorded; `reason` says why and `retryable` whether trying again can help.
        public static let unavailable = Self(rawValue: "unavailable")
        /// The conversation's folder isn't one changes can be recorded in, such as a folder
        /// outside Git; every turn there is so.
        public static let untracked = Self(rawValue: "untracked")
        /// Reads the wire string.
        public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
        /// Writes the wire string.
        public func encode(to encoder: Encoder) throws { var value = encoder.singleValueContainer(); try value.encode(rawValue) }
    }

    /// Where recording stands.
    public var state: State
    /// Why the changes are unavailable, at most `maxReasonBytes`.
    public var reason: String?
    /// Recording can be tried again from the turn's original baseline.
    public var retryable: Bool?

    /// A status; `reason` is cut to `maxReasonBytes`.
    public init(state: State, reason: String? = nil, retryable: Bool? = nil) {
        self.state = state
        self.reason = reason.map { Self.bounded($0) }
        self.retryable = retryable
    }

    /// The longest a reason may be, in bytes.
    public static let maxReasonBytes = 512

    /// `text` within `maxReasonBytes`, cut between characters.
    public static func bounded(_ text: String) -> String {
        guard text.utf8.count > maxReasonBytes else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= maxReasonBytes - 3 else { break }
            result.append(character)
        }
        return result + "…"
    }
}

extension AgentChatTurn {
    /// What a client shows for the turn's file changes, from the runtime's status or, from
    /// an older runtime, from whether a checkpoint arrived.
    public enum CheckpointPhase: Equatable, Sendable {
        /// An older runtime that hasn't sent a checkpoint: it may be recording or unavailable.
        case unknown
        case capturing
        case unchanged
        case changed
        case unavailable(reason: String, retryable: Bool)
        /// The folder can't have its changes recorded, as when it isn't in Git.
        case untracked(reason: String)
    }

    /// What to show for the turn's file changes, whichever runtime recorded them.
    public var checkpointPhase: CheckpointPhase {
        if let checkpoint, checkpointStatus == nil || checkpointStatus?.state == .ready {
            return checkpoint.totalFiles == 0 ? .unchanged : .changed
        }
        guard let status = checkpointStatus else { return .unknown }
        switch status.state {
        case .capturing: return .capturing
        case .ready: return .unknown
        case .untracked: return .untracked(reason: status.reason ?? "File changes can't be recorded in this folder.")
        default:
            return .unavailable(reason: status.reason ?? "This turn's file changes weren't recorded.", retryable: status.retryable == true)
        }
    }
}
