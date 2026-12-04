import Foundation

/// Reads the lines of a unified diff as a patch tool does: `---`/`+++` file headers count
/// only between hunks, so a removed `-- comment` (`--- comment`) or an added `++i`
/// (`+++i`) inside a hunk is a change, not a header. Hunks end when the line counts of
/// their `@@` header are used up; a header without counts runs to the next file or hunk.
/// Diffs that carry no headers at all, as some tools send, read as one hunk.
public enum UnifiedDiff {
    /// What a line of a unified diff is.
    public enum LineKind: Hashable, Sendable {
        /// `diff --git`, `index`, `---`/`+++` file names and other lines before a file's hunks.
        case header
        /// A `@@ -a,b +c,d @@` hunk header.
        case hunk
        case context
        case addition
        case deletion
        /// `\ No newline at end of file`, or text outside any hunk.
        case note
    }

    /// The kind of each line, in order.
    public static func classify<Line: StringProtocol>(_ lines: [Line]) -> [LineKind] {
        var kinds: [LineKind] = []
        kinds.reserveCapacity(lines.count)
        // Lines the current hunk still holds on each side; nil while unknown or between hunks.
        var remaining: (old: Int, new: Int)?
        var inHunk = false
        // Whether a change or hunk came yet in this file: git's file header lines only lead it.
        var sawBody = false
        // Marker columns: one, or one per parent in a merge's combined (`@@@`) hunk.
        var columns = 1
        for (index, line) in lines.enumerated() {
            if line.hasPrefix("@@") {
                kinds.append(.hunk)
                inHunk = true
                sawBody = true
                columns = combinedColumns(line)
                // A combined hunk's counts differ per parent: it runs to the next hunk or file.
                remaining = columns > 1 ? nil : hunkCounts(line)
                continue
            }
            if inHunk, let left = remaining, left.old <= 0, left.new <= 0 {
                inHunk = false
                remaining = nil
            }
            if line.hasPrefix("diff ") {
                kinds.append(.header)
                inHunk = false
                remaining = nil
                sawBody = false
                columns = 1
                continue
            }
            if inHunk, columns > 1 {
                kinds.append(combinedKind(line, columns: columns))
                continue
            }
            if line.hasPrefix("\\") {
                kinds.append(.note)
                continue
            }
            // A hunk with counts ends exactly; one without runs until the next file or hunk,
            // except for a `---`/`+++` pair, which only a new file's header makes.
            let counted = remaining != nil
            if !counted || !inHunk {
                if line.hasPrefix("--- "), index + 1 < lines.count, lines[index + 1].hasPrefix("+++ ") {
                    kinds.append(.header)
                    inHunk = false
                    remaining = nil
                    continue
                }
                if line.hasPrefix("+++ "), index > 0, kinds.last == .header, lines[index - 1].hasPrefix("--- ") {
                    kinds.append(.header)
                    continue
                }
            }
            if !inHunk, !sawBody, isFileHeaderLine(line) {
                kinds.append(.header)
                continue
            }
            // Outside a hunk, lines that look like changes still count, so diffs without
            // headers read; an empty line inside a hunk is context whose space was trimmed.
            switch line.first {
            case "+"?: kinds.append(.addition); consume(&remaining, old: 0, new: 1)
            case "-"?: kinds.append(.deletion); consume(&remaining, old: 1, new: 0)
            case " "?: kinds.append(.context); consume(&remaining, old: 1, new: 1)
            case nil where inHunk: kinds.append(.context); consume(&remaining, old: 1, new: 1)
            default: kinds.append(.note); continue
            }
            sawBody = true
        }
        return kinds
    }

    /// The lines of `diff`, without the empty line after a final newline.
    public static func lines(_ diff: String) -> [Substring] {
        var lines = diff.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            line.hasSuffix("\r") ? line.dropLast() : line
        }
        if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    /// Added and removed lines.
    public static func counts(_ diff: String) -> (additions: Int, deletions: Int) {
        var additions = 0, deletions = 0
        for kind in classify(lines(diff)) {
            if kind == .addition { additions += 1 } else if kind == .deletion { deletions += 1 }
        }
        return (additions, deletions)
    }

    /// `diff` as rows with line numbers, as the checkpoint diff shows them. Lines before any
    /// `@@` header have no numbers: nothing says where they are.
    public static func parse(_ diff: String) -> GitDiff {
        let lines = lines(diff)
        let kinds = classify(lines)
        var result = GitDiff(rows: [])
        var old: UInt64?, new: UInt64?
        var columns = 1
        for (line, kind) in zip(lines, kinds) {
            switch kind {
            case .header, .note:
                if line.hasPrefix("diff ") { columns = 1 }
                continue
            case .hunk:
                columns = combinedColumns(line)
                if columns > 1 {
                    // Old line numbers differ per parent: a combined hunk numbers its result only.
                    old = nil; new = combinedNewStart(line)
                } else {
                    let starts = hunkStarts(line)
                    old = starts.old; new = starts.new
                }
                result.rows.append(GitDiffRow(kind: .hunk, text: String(line)))
            case .context, .addition, .deletion:
                let content = String(line.dropFirst(columns))
                let rowKind: GitDiffKind = kind == .context ? .context : kind == .addition ? .addition : .deletion
                let hasOld = kind != .addition, hasNew = kind != .deletion
                result.rows.append(GitDiffRow(kind: rowKind, oldLineNumber: hasOld ? old : nil, newLineNumber: hasNew ? new : nil,
                                              oldText: hasOld ? content : nil, newText: hasNew ? content : nil, text: String(line)))
                if hasOld { old = old.map { $0 &+ 1 } }
                if hasNew { new = new.map { $0 &+ 1 } }
                if kind == .addition { result.additions += 1 }
                if kind == .deletion { result.deletions += 1 }
            }
        }
        return result
    }

    /// A hunk header's marker columns: `@@` has one, a combined diff's `@@@` one per parent.
    static func combinedColumns<Line: StringProtocol>(_ line: Line) -> Int {
        max(1, line.prefix(while: { $0 == "@" }).count - 1)
    }

    /// A combined diff's line: removed when any parent column says `-`, added when any says
    /// `+`, context when all are blank.
    private static func combinedKind<Line: StringProtocol>(_ line: Line, columns: Int) -> LineKind {
        let markers = line.prefix(columns)
        if markers.isEmpty { return .context }
        if markers.contains("-") { return .deletion }
        if markers.contains("+") { return .addition }
        return markers.allSatisfy({ $0 == " " }) ? .context : .note
    }

    /// Where a combined hunk's result side starts: its `+` range.
    private static func combinedNewStart<Line: StringProtocol>(_ line: Line) -> UInt64 {
        guard let part = line.split(separator: " ").first(where: { $0.hasPrefix("+") }),
              let start = part.dropFirst().split(separator: ",").first.flatMap({ UInt64($0) }) else { return 1 }
        return max(1, start)
    }

    /// Lines git writes about a file before its first hunk.
    private static func isFileHeaderLine<Line: StringProtocol>(_ line: Line) -> Bool {
        ["index ", "new file mode", "deleted file mode", "old mode", "new mode", "similarity index", "dissimilarity index",
         "rename from", "rename to", "copy from", "copy to", "Binary files "].contains { line.hasPrefix($0) }
    }

    private static func consume(_ remaining: inout (old: Int, new: Int)?, old: Int, new: Int) {
        guard let left = remaining else { return }
        remaining = (left.old - old, left.new - new)
    }

    /// The `-a,b +c,d` ranges of a hunk header; a missing count is 1, as in git.
    private static func ranges<Line: StringProtocol>(_ line: Line) -> (old: (UInt64, Int), new: (UInt64, Int))? {
        let parts = line.split(separator: " ")
        guard parts.count >= 3, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ part: Line.SubSequence) -> (UInt64, Int)? {
            let fields = part.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard let start = fields.first.flatMap({ UInt64($0) }) else { return nil }
            let count = fields.count > 1 ? Int(fields[1]) : 1
            return count.map { (start, $0) }
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return (old, new)
    }

    private static func hunkCounts<Line: StringProtocol>(_ line: Line) -> (old: Int, new: Int)? {
        ranges(line).map { ($0.old.1, $0.new.1) }
    }

    private static func hunkStarts<Line: StringProtocol>(_ line: Line) -> (old: UInt64, new: UInt64) {
        guard let ranges = ranges(line) else { return (1, 1) }
        // An empty side starts one line before where it would be.
        return (ranges.old.1 == 0 ? ranges.old.0 + 1 : max(1, ranges.old.0), ranges.new.1 == 0 ? ranges.new.0 + 1 : max(1, ranges.new.0))
    }
}
