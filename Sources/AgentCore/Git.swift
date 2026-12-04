import Foundation

/// A file's diff as Git wrote it.
public struct GitRawDiff: Hashable, Codable, Sendable {
    /// The diff text.
    public var diff: String
    /// Cut at the line limit.
    public var truncated: Bool

    /// A diff, marked when it was cut short.
    public init(diff: String, truncated: Bool = false) {
        self.diff = diff
        self.truncated = truncated
    }
}

/// What a diff row shows: context, an addition, a removal or a hunk header.
public enum GitDiffKind: OpenEnum {
    /// A `@@` hunk header.
    case hunk
    /// An unchanged line shown around changes.
    case context
    /// A line the change adds.
    case addition
    /// A line the change removes.
    case deletion
    /// A kind from a newer build.
    case unknown(String)

    /// Every kind this build knows.
    public static let knownCases: [GitDiffKind] = [.hunk, .context, .addition, .deletion]

    /// The kind's wire string.
    public var rawValue: String {
        switch self {
        case .hunk: "hunk"
        case .context: "context"
        case .addition: "addition"
        case .deletion: "deletion"
        case .unknown(let value): value
        }
    }
}

/// One row of a diff, with its line numbers.
public struct GitDiffRow: Hashable, Codable, Sendable {
    /// What the row shows.
    public var kind: GitDiffKind
    /// The line's number before the change; nil for an addition or a hunk header.
    public var oldLineNumber: UInt64?
    /// The line's number after the change; nil for a deletion or a hunk header.
    public var newLineNumber: UInt64?
    /// The line's text before the change, without its marker.
    public var oldText: String?
    /// The line's text after the change, without its marker.
    public var newText: String?
    /// The row as the diff wrote it, with its `+`, `-` or space marker.
    public var text: String

    /// A row of `kind`; give the numbers and texts that exist on each side.
    public init(kind: GitDiffKind, oldLineNumber: UInt64? = nil, newLineNumber: UInt64? = nil,
                oldText: String? = nil, newText: String? = nil, text: String) {
        self.kind = kind
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.oldText = oldText
        self.newText = newText
        self.text = text
    }
}

/// A file's diff as rows, cut short past a limit.
public struct GitDiff: Hashable, Codable, Sendable {
    /// The rows, in the diff's order.
    public var rows: [GitDiffRow]
    /// How many lines the change adds.
    public var additions: UInt64
    /// How many lines the change removes.
    public var deletions: UInt64
    /// Rows were left out past the limit.
    public var truncated: Bool
    /// Git compared the file as binary, so it has no rows.
    public var binary: Bool

    /// A diff of `rows`, with the file's totals.
    public init(rows: [GitDiffRow], additions: UInt64 = 0, deletions: UInt64 = 0, truncated: Bool = false,
                binary: Bool = false) {
        self.rows = rows
        self.additions = additions
        self.deletions = deletions
        self.truncated = truncated
        self.binary = binary
    }

    /// Rows grouped by hunk header.
    public var hunks: [ArraySlice<GitDiffRow>] {
        var hunks: [ArraySlice<GitDiffRow>] = []
        var start = rows.startIndex
        for index in rows.indices where rows[index].kind == .hunk && index != start {
            hunks.append(rows[start ..< index])
            start = index
        }
        if start < rows.endIndex { hunks.append(rows[start...]) }
        return hunks
    }
}
