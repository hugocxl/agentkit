import Foundation

/// Fetches an immutable turn comparison, independently of bounded chat history.
public struct AgentCheckpointRequest: Codable, Hashable, Sendable {
    /// The conversation the turn is in.
    public var session: SessionId
    /// The ID of the turn's checkpoint, a UUID.
    public var checkpoint: String
    /// One file to read the diff of; nil lists the changed files.
    public var path: String?
    /// Where to continue listing the changed files, from a reply's `nextOffset`.
    public var offset: Int
    /// Unchanged lines around each change in `path`'s diff, read from the checkpoint's own
    /// old and new files; nil for the usual three. Runtimes that predate it ignore it, and
    /// their reply's `context` stays nil.
    public var context: Int?
    /// A request; `path` nil lists files, and `context` is optional.
    public init(session: SessionId, checkpoint: String, path: String? = nil, offset: Int = 0, context: Int? = nil) {
        self.session = session; self.checkpoint = checkpoint; self.path = path; self.offset = offset; self.context = context
    }
    /// Enough context to show every line of any file a diff can hold.
    public static let wholeFile = 1_000_000
    /// Throws `.badRequest` unless the checkpoint is a UUID, the offset and context are in range, and the path is plausible.
    public func validate() throws(ErrorCode) {
        guard UUID(uuidString: checkpoint) != nil, offset >= 0, context.map({ (0...Self.wholeFile).contains($0) }) ?? true,
              path.map({ !$0.isEmpty && $0.utf8.count <= 16 * 1024 && !$0.contains("\0") }) ?? true else { throw .badRequest }
    }
}

/// A turn's recorded file changes, or one file's diff, as an `AgentCheckpointRequest` asked.
public struct AgentCheckpointReply: Codable, Hashable, Sendable {
    /// The checkpoint the reply is about.
    public var checkpoint: String
    /// The changed files in this page.
    public var files: [AgentTurnCheckpoint.File]
    /// How many files changed in all.
    public var totalFiles: Int
    /// Where the next page starts; nil when this is the last.
    public var nextOffset: Int?
    /// The file whose diff is in `diff`.
    public var path: String?
    /// The file's diff, when one was asked for.
    public var diff: GitDiff?
    /// The context lines `diff` was read with, when the runtime honors `context`.
    public var context: Int?
    /// A reply; `diff` and `path` are set only for a single file.
    public init(checkpoint: String, files: [AgentTurnCheckpoint.File], totalFiles: Int,
                nextOffset: Int? = nil, path: String? = nil, diff: GitDiff? = nil, context: Int? = nil) {
        self.checkpoint = checkpoint; self.files = files; self.totalFiles = totalFiles
        self.nextOffset = nextOffset; self.path = path; self.diff = diff; self.context = context
    }
    /// Throws `.badRequest` when the lists are too long or the reply is larger than a wire frame allows.
    public func validate() throws(ErrorCode) {
        guard UUID(uuidString: checkpoint) != nil, files.count <= 128, totalFiles >= files.count,
              nextOffset.map({ $0 > 0 && $0 < totalFiles }) ?? true,
              (try? WireJSON.encode(self).count).map({ $0 < AgentLimits.maxFrame - 1024 }) ?? false else { throw .badRequest }
    }
}
