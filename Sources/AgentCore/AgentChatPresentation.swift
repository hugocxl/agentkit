import Foundation

/// Provider-observed tool activity. Input survives output updates and transcript persistence.
public struct AgentToolActivity: Codable, Hashable, Sendable {
    /// What a tool does, for the compact row's icon and wording: runs a command, reads, searches, edits files, reaches the web, starts a subagent, or anything else.
    public enum Category: String, Codable, Hashable, Sendable {
        case command, read, search, edit, web, subagent, other
    }
    /// How far a call got. `denied` is a refusal, not a malfunction; `failed` is an error.
    public enum Status: String, Codable, Hashable, Sendable {
        case queued, running, completed, failed, denied, interrupted, timedOut
    }
    /// Expanded inspector identity is independent of the compact row's semantic category.
    public enum Presentation: String, Codable, Hashable, Sendable {
        case command, dynamicTool, fileChange, fileSearch, webSearch, subagent
    }
    /// A file a tool call changed, with the diff when the provider sent one.
    public struct FileChange: Codable, Hashable, Sendable {
        /// The file's path, as the provider reported it.
        public var path: String
        /// The unified diff; cut short with `diffTruncationMarker` when the transcript could not keep it whole.
        public var diff: String?
        /// The provider's word for what happened to the file, such as `update`; nil when it gave none.
        public var kind: String?
        /// A change to `path`.
        public init(path: String, diff: String? = nil, kind: String? = nil) {
            self.path = path; self.diff = diff; self.kind = kind
        }
    }
    /// What a file search looked for and found.
    public struct FileSearchDetails: Codable, Hashable, Sendable {
        /// One match of a file search.
        public struct Result: Codable, Hashable, Sendable {
            /// The matching file's name or path.
            public var fileName: String
            /// The matching line number, when the provider gives one.
            public var line: UInt64?
            /// The matching column.
            public var column: UInt64?
            /// The matching line's text.
            public var preview: String?
            /// A match in `fileName`.
            public init(fileName: String, line: UInt64? = nil, column: UInt64? = nil, preview: String? = nil) {
                self.fileName = fileName; self.line = line; self.column = column; self.preview = preview
            }
        }
        /// The pattern that was searched for.
        public var pattern: String?
        /// The matches; nil when the provider reported none to show.
        public var results: [Result]?
        /// A search for `pattern`.
        public init(pattern: String? = nil, results: [Result]? = nil) {
            self.pattern = pattern; self.results = results
        }
    }
    /// One result of a web search.
    public struct WebResult: Codable, Hashable, Sendable {
        /// The page's title.
        public var title: String?
        /// The page's address, as the provider gave it.
        public var url: String?
        /// The excerpt the search showed.
        public var snippet: String?
        /// A result; every part is optional because providers send different parts.
        public init(title: String? = nil, url: String? = nil, snippet: String? = nil) {
            self.title = title; self.url = url; self.snippet = snippet
        }
    }
    /// A file-changing tool call in full: each file, its diff and its counts.
    public struct FileChangeDetails: Codable, Hashable, Sendable {
        /// One thing done to a file, such as an update or a move.
        public struct Operation: Codable, Hashable, Sendable {
            /// What happened, in the provider's word, such as `update`.
            public var operation: String
            /// The file the operation affects, or the new path of a move.
            public var path: String
            /// The path a move came from.
            public var oldPath: String?
            /// The kind of file, as the provider reports it.
            public var fileType: String?
            /// The file's MIME type, when the provider reports it.
            public var mimeType: String?
            /// An operation on `path`.
            public init(operation: String, path: String, oldPath: String? = nil, fileType: String? = nil, mimeType: String? = nil) {
                self.operation = operation; self.path = path; self.oldPath = oldPath; self.fileType = fileType; self.mimeType = mimeType
            }
        }
        /// The changed file's name.
        public var fileName: String
        /// The unified diff of the change.
        public var diff: String?
        /// Lines added.
        public var additions: UInt64?
        /// Lines removed.
        public var deletions: UInt64?
        /// What was done to the file, when the provider lists operations.
        public var operations: [Operation]?
        /// A file change; only `fileName` is required.
        public init(fileName: String, diff: String? = nil, additions: UInt64? = nil, deletions: UInt64? = nil, operations: [Operation]? = nil) {
            self.fileName = fileName; self.diff = diff; self.additions = additions; self.deletions = deletions; self.operations = operations
        }
    }

    /// The provider's name for the tool, such as `Bash` or `mcp__github__create_issue`.
    public var name: String?
    /// What the tool does, for the row's icon; see `category(for:)`.
    public var category: Category?
    /// Which expanded view the call opens, when that differs from its category.
    public var presentation: Presentation?
    /// The last line of a diff the server cut to fit the transcript.
    public static let diffTruncationMarker = "[Diff truncated]"
    /// Whether the call is a shell command, so a client shows it as terminal output.
    public var presentsCommand: Bool { presentation == .command || (presentation == nil && (category == .command || name == "commandExecution")) }
    /// The call's input as the provider sent it, usually JSON; `summary` reads it for the row.
    public var input: String?
    /// The call's output so far. When the transcript keeps only part of it, `fullOutputBytes` is the whole size.
    public var output: String?
    /// Distinguishes a structured provider result from text that happens to contain JSON.
    public var outputIsJSON: Bool?
    /// How far the call got.
    public var status: Status?
    /// The files the call names.
    public var filePaths: [String]?
    /// The edits the call made, with diffs where the provider sent them.
    public var fileChanges: [FileChange]?
    /// The addresses the call reached.
    public var urls: [String]?
    /// The patterns the call searched for.
    public var searchPatterns: [String]?
    /// The results of a web search.
    public var webResults: [WebResult]?
    /// A file search's matches, in the structured form the provider sent.
    public var fileSearchDetails: FileSearchDetails?
    /// A file change's operations, in the structured form the provider sent.
    public var fileChangeDetails: FileChangeDetails?
    /// When the call began.
    public var startedAt: Date?
    /// When the call ended; nil while it runs.
    public var completedAt: Date?
    /// A command's exit status.
    public var exitCode: Int?
    /// The size of the whole output when the transcript keeps only part of it; the server
    /// holds the rest, read with `AgentConversationRequest.toolOutput`.
    public var fullOutputBytes: Int?
    /// Host results take precedence over echoed provider notifications.
    public var isApplicationTool: Bool?

    /// A tool activity; every part is optional because providers report them as they go.
    public init(name: String? = nil, category: Category? = nil, input: String? = nil,
                output: String? = nil, status: Status? = nil, filePaths: [String]? = nil,
                fileChanges: [FileChange]? = nil, urls: [String]? = nil,
                startedAt: Date? = nil, completedAt: Date? = nil, exitCode: Int? = nil, presentation: Presentation? = nil) {
        self.name = name; self.category = category; self.input = input; self.output = output
        self.status = status; self.filePaths = filePaths; self.fileChanges = fileChanges
        self.urls = urls; self.startedAt = startedAt; self.completedAt = completedAt; self.exitCode = exitCode
        self.presentation = presentation
    }

    /// The category a tool name belongs to, for providers that don't say; unknown names are `.other`.
    public static func category(for name: String) -> Category {
        let name = name.lowercased()
        if ["bash", "shell", "commandexecution", "exec_command", "terminal"].contains(name) { return .command }
        if ["read", "read_file", "readfile"].contains(name) { return .read }
        if ["glob", "grep", "search", "list_files"].contains(name) { return .search }
        if ["edit", "write", "multiedit", "notebookedit", "apply_patch", "filechange"].contains(name) { return .edit }
        if ["websearch", "webfetch", "web_search", "web_fetch"].contains(name) { return .web }
        if ["task", "agent", "collabagenttoolcall", "spawn_agent"].contains(name) { return .subagent }
        return .other
    }

    /// Compact, readable input; the original JSON is retained in `input` for expansion.
    public var summary: String {
        let values = input.flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let keys: [String]
        switch category {
        case .command: keys = ["command", "cmd"]
        case .read, .edit: keys = ["file_path", "path", "filePath"]
        case .search: keys = ["pattern", "query", "path"]
        case .web: keys = ["query", "url"]
        case .subagent: keys = ["description", "prompt", "message"]
        default: keys = ["description", "command", "query", "path"]
        }
        let value = keys.compactMap { values?[$0] as? String }.first
            ?? filePaths?.first ?? (values == nil ? input : nil) ?? name ?? "Tool"
        return String(value.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(240))
    }
}
