import AgentCore
import Foundation

/// Completes unclosed inline Markdown at the end of a streaming response, like the removed web
/// renderer: an unfinished `**bold`, `_italic`, `~~strike` or `` `code `` renders styled up to the
/// cursor, an unfinished `[label](partial` shows its label as plain text and an unfinished image
/// is hidden. Only the last block of a streaming message is repaired; completed messages render
/// their source unchanged.
enum AgentStreamingCompletion {
    /// Blocks longer than this are left as they are.
    static let maximumBlock = 50_000

    /// `source` without a last line that could still turn into structure: a lone `-` that
    /// would make the sentence above a heading, `#`, `>`, `1.`, one or two backticks, or a
    /// table whose separator row hasn't arrived. They render once the next text decides.
    static func holdingBackAmbiguousTail(_ source: String) -> String {
        guard !source.isEmpty, !source.hasSuffix("\n\n") else { return source }
        var lines = source.components(separatedBy: "\n")
        let endsLine = lines.last == ""
        if endsLine { lines.removeLast() }
        guard let last = lines.last else { return source }
        let trimmed = last.trimmingCharacters(in: .whitespaces)
        // Inside an open code fence, nothing is structure. The parser's own fence rules
        // decide: a tilde fence ignores backticks, a longer fence ignores shorter runs.
        guard AgentMarkdownFence.open(after: lines.dropLast()) == nil else { return source }
        // A `<details>` summary still arriving would show in the body, then move to the header.
        if let held = holdingBackOpenSummary(lines) { return held }
        if isTableLine(trimmed) {
            var start = lines.count - 1
            while start > 0, isTableLine(lines[start - 1].trimmingCharacters(in: .whitespaces)) { start -= 1 }
            let run = lines[start...].map { $0.trimmingCharacters(in: .whitespaces) }
            if run.count < 2 || !isSeparatorRow(run[run.startIndex + 1], columns: cells(run[run.startIndex]).count) {
                return lines[..<start].joined(separator: "\n") + (start > 0 ? "\n" : "")
            }
            return source
        }
        // A finished line has decided what it is. An unfinished fence opener may still be
        // naming its language: `py` would become `python` and highlight the block again.
        guard !endsLine, isAmbiguous(trimmed) || AgentMarkdownFence.opening(last) != nil else { return source }
        return lines.dropLast().joined(separator: "\n") + (lines.count > 1 ? "\n" : "")
    }

    private static func isAmbiguous(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 8 else { return false }
        if line.allSatisfy({ $0 == "-" }) || line.allSatisfy({ $0 == "=" }) || line.allSatisfy({ $0 == "#" }) { return true }
        if ["*", "+", ">", "`", "``"].contains(line) { return true }
        // A list number with nothing after it yet: `1.` or `12)`.
        if let mark = line.last, ".)".contains(mark), line.dropLast().allSatisfy(\.isNumber), line.count > 1 { return true }
        // Its digits alone, before the `.` arrives.
        if line.count <= 9, line.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        return false
    }

    /// The lines up to an unclosed `<summary>` that opens a `<details>` near the end, or nil.
    private static func holdingBackOpenSummary(_ lines: [String]) -> String? {
        // A summary follows its `<details>` closely; look a few lines back at most.
        for index in stride(from: lines.count - 1, through: max(0, lines.count - 6), by: -1) {
            guard lines[index].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<details") else { continue }
            let rest = lines[index...].joined(separator: "\n")
            guard let summary = rest.range(of: "<summary", options: .caseInsensitive),
                  rest.range(of: "</summary", options: .caseInsensitive, range: summary.upperBound..<rest.endIndex) == nil,
                  let tagEnd = rest[..<summary.lowerBound].firstIndex(of: ">"),
                  rest[rest.index(after: tagEnd)..<summary.lowerBound].allSatisfy(\.isWhitespace) else { return nil }
            return lines[..<index].joined(separator: "\n") + (index > 0 ? "\n" : "") + String(rest[..<summary.lowerBound])
        }
        return nil
    }

    private static func isTableLine(_ line: String) -> Bool { line.hasPrefix("|") }

    private static func cells(_ line: String) -> [String] {
        line.split(separator: "|", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// A complete separator row: one dash cell for each of the header's columns.
    private static func isSeparatorRow(_ line: String, columns: Int) -> Bool {
        let cells = cells(line)
        return cells.count == columns && cells.allSatisfy { cell in
            !cell.isEmpty && cell.allSatisfy { "-:".contains($0) } && cell.contains("-")
        }
    }

    /// `blocks` with the last paragraph, heading or list item completed.
    static func completingLastBlock(_ blocks: [AgentMarkdown.Block]) -> [AgentMarkdown.Block] {
        guard let last = blocks.last else { return blocks }
        let repaired: AgentMarkdown.Block
        switch last {
        case .paragraph(let text): repaired = .paragraph(complete(text))
        case .heading(let level, let text): repaired = .heading(level, complete(text))
        case .list(let marker, let text, let depth, let structure): repaired = .list(marker, complete(text), depth, structure: structure)
        case .table(let headers, var rows, let alignments):
            // The cell being written is the last filled one of the last row.
            guard let row = rows.indices.last, let cell = rows[row].lastIndex(where: { !$0.isEmpty }) else { return blocks }
            rows[row][cell] = complete(rows[row][cell])
            repaired = .table(headers, rows, alignments)
        default: return blocks
        }
        guard repaired != last else { return blocks }
        var result = blocks
        result[result.count - 1] = repaired
        return result
    }

    private struct Delimiter {
        let character: Character
        var count: Int
        let index: Int
    }

    /// `text` with its trailing unclosed inline syntax completed or removed.
    static func complete(_ text: String) -> String {
        guard text.count <= maximumBlock, text.contains(where: { "*_~`[<$".contains($0) }) else { return text }
        let characters = Array(text)
        var delimiters: [Delimiter] = []
        var brackets: [(index: Int, image: Bool)] = []
        /// Characters to drop: dangling markers with nothing after them.
        var removals: [Range<Int>] = []
        var openCode: (index: Int, count: Int)?
        var partialLink: (open: Int, image: Bool, close: Int)?
        var index = 0
        scan: while index < characters.count {
            let character = characters[index]
            switch character {
            case "\\":
                index += 2
            case "`":
                let start = index
                while index < characters.count, characters[index] == "`" { index += 1 }
                let count = index - start
                guard let end = closingRun(of: count, in: characters, from: index) else {
                    openCode = (start, count)
                    break scan
                }
                index = end
            case "$":
                // Closed inline math is opaque; an unclosed dollar is ordinary text.
                var cursor = index + 1
                while cursor < characters.count, characters[cursor] != "$", !characters[cursor].isNewline {
                    if characters[cursor] == "\\" { cursor += 1 }
                    cursor += 1
                }
                if cursor >= characters.count, isPartialMath(characters[(index + 1)...]) {
                    // `$x^` still being written would show its LaTeX, then turn into math.
                    removals.append(index..<characters.count)
                    break scan
                }
                index = cursor < characters.count && characters[cursor] == "$" ? cursor + 1 : index + 1
            case "<":
                // Tags and autolinks keep their attributes and URLs out of emphasis.
                var cursor = index + 1
                if cursor < characters.count, characters[cursor].isLetter || characters[cursor] == "/" {
                    while cursor < characters.count, characters[cursor] != ">", !characters[cursor].isNewline, characters[cursor] != "<" { cursor += 1 }
                    if cursor < characters.count, characters[cursor] == ">" { index = cursor + 1; continue }
                    if cursor == characters.count, isPartialTag(characters[(index + 1)...]) {
                        // A tag still arriving shows raw, then vanishes once it closes.
                        removals.append(index..<cursor)
                        break scan
                    }
                }
                index += 1
            case "h" where isURLStart(characters, at: index):
                while index < characters.count, !characters[index].isWhitespace { index += 1 }
            case "!" where index + 1 < characters.count && characters[index + 1] == "[":
                brackets.append((index, true))
                index += 2
            case "[":
                brackets.append((index, false))
                index += 1
            case "]":
                guard let opener = brackets.popLast() else { index += 1; continue }
                guard index + 1 < characters.count, characters[index + 1] == "(" else { index += 1; continue }
                guard let end = destinationEnd(characters, from: index + 2) else {
                    partialLink = (opener.index, opener.image, index)
                    break scan
                }
                index = end
            case "*", "_", "~":
                let start = index
                while index < characters.count, characters[index] == character { index += 1 }
                var count = index - start
                if character == "~" {
                    guard count >= 2 else { continue }
                    count = 2
                }
                let before: Character? = start > 0 ? characters[start - 1] : nil
                let after: Character? = index < characters.count ? characters[index] : nil
                let followedBySpace = after.map { $0.isWhitespace } ?? true
                let precededBySpace = before.map { $0.isWhitespace } ?? true
                var canOpen = !followedBySpace
                var canClose = !precededBySpace
                let alphanumericBefore = before.map { $0.isLetter || $0.isNumber } ?? false
                let alphanumericAfter = after.map { $0.isLetter || $0.isNumber } ?? false
                if character == "_" {
                    canOpen = canOpen && !alphanumericBefore
                    canClose = canClose && !alphanumericAfter
                } else if character == "*", count == 1, alphanumericBefore, alphanumericAfter {
                    // `2*x` is far more often arithmetic than emphasis: closing it would show an
                    // italic `x` that the finished message does not have.
                    canOpen = false
                }
                if canClose, let match = delimiters.lastIndex(where: { $0.character == character }) {
                    let used = min(count, delimiters[match].count)
                    delimiters[match].count -= used
                    count -= used
                    // Unclosed delimiters inside a closed span stay literal, as in CommonMark.
                    delimiters.removeSubrange((delimiters[match].count == 0 ? match : match + 1)...)
                }
                if count > 0, canOpen {
                    delimiters.append(Delimiter(character: character, count: count, index: index - count))
                } else if count > 0, after == nil, precededBySpace {
                    // A marker just streamed in, with no content yet.
                    removals.append(start..<index)
                }
            default:
                index += 1
            }
        }
        var end = characters.count
        var tail = ""
        if let link = partialLink {
            end = link.open
            if !link.image { tail = String(characters[(link.open + 1)..<link.close]) }
            delimiters.removeAll { $0.index >= link.open && link.image }
            // Once a web destination has its host started, the label shows as the link it
            // will be: its icon's room is kept from then on instead of arriving with the
            // closing parenthesis and wrapping the line again.
            let destination = String(characters[min(characters.count, link.close + 2)...])
            let lowered = destination.lowercased()
            if !link.image, !delimiters.contains(where: { $0.index >= link.open }),
               let scheme = ["https://", "http://"].first(where: { lowered.hasPrefix($0) }), destination.count > scheme.count,
               !destination.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" }) {
                tail = "[" + tail + "](<" + destination + ">)"
            }
        } else if let code = openCode {
            let content = String(characters[(code.index + code.count)...])
            if content.trimmingCharacters(in: .whitespaces).isEmpty {
                end = code.index
            } else {
                end = code.index
                let fence = String(repeating: "`", count: code.count)
                tail = fence + content + fence
            }
        } else if let bracket = brackets.last, !characters[bracket.index...].contains(where: \.isNewline),
                  bracket.image || characters.count - bracket.index <= 64 {
            // `[label` without its closing bracket shows the label alone; an image waits.
            // Only a bracket on the last line, shortly before the end, may still be a link:
            // `[0, n)` in prose keeps its bracket.
            end = bracket.index
            if !bracket.image { tail = String(characters[(bracket.index + 1)...]) }
            if bracket.image { delimiters.removeAll { $0.index >= bracket.index } }
        }
        var output = ""
        var cursor = 0
        // Openers with nothing after them are removed instead of closed.
        var dropped: [Range<Int>] = removals
        var closers: [Delimiter] = []
        for delimiter in delimiters {
            let contentStart = delimiter.index + delimiter.count
            let following = contentStart < end ? String(characters[contentStart..<end]) : ""
            let hasContent = following.contains { !$0.isWhitespace && !"*_~".contains($0) } || !tail.trimmingCharacters(in: .whitespaces).isEmpty
            if hasContent { closers.append(delimiter) } else { dropped.append(delimiter.index..<contentStart) }
        }
        for range in dropped.sorted(by: { $0.lowerBound < $1.lowerBound }) where range.lowerBound >= cursor && range.lowerBound < end {
            output += String(characters[cursor..<range.lowerBound])
            cursor = min(range.upperBound, end)
        }
        if cursor < end { output += String(characters[cursor..<end]) }
        output += tail
        guard !closers.isEmpty else { return output }
        // Closing delimiters must follow a non-space character to close.
        while let last = output.last, last.isWhitespace { output.removeLast() }
        for delimiter in closers.reversed() { output += String(repeating: delimiter.character, count: delimiter.count) }
        return output
    }

    private static func closingRun(of count: Int, in characters: [Character], from start: Int) -> Int? {
        var index = start
        while index < characters.count {
            guard characters[index] == "`" else { index += 1; continue }
            let run = index
            while index < characters.count, characters[index] == "`" { index += 1 }
            if index - run == count { return index }
        }
        return nil
    }

    /// The index after a link destination's closing parenthesis, or nil while it is unfinished.
    private static func destinationEnd(_ characters: [Character], from start: Int) -> Int? {
        var depth = 1
        var index = start
        while index < characters.count {
            if characters[index] == "\\" { index += 2; continue }
            if characters[index] == "(" { depth += 1 }
            if characters[index] == ")" { depth -= 1; if depth == 0 { return index + 1 } }
            index += 1
        }
        return nil
    }

    /// Whether `text`, what follows an unclosed `$` at the very end, reads as LaTeX being
    /// written rather than a price: `x^`, `\frac{a`, but not `5 and more`.
    private static func isPartialMath(_ text: ArraySlice<Character>) -> Bool {
        guard let first = text.first, !first.isWhitespace, text.count <= 64 else { return false }
        return text.contains { "\\^_{".contains($0) }
    }

    private static let partialTagNames: Set<String> = ["a", "b", "br", "code", "del", "details", "div", "em", "i", "img", "ins", "kbd",
                                                       "mark", "p", "s", "small", "span", "strong", "sub", "summary", "sup", "u"]

    /// Whether `text`, what follows a `<` at the very end, is the start of an HTML tag: a bare
    /// name, or a known element's name followed by attributes. `a <b` comparisons with words
    /// after them are not.
    private static func isPartialTag(_ text: ArraySlice<Character>) -> Bool {
        let body = text.first == "/" ? text.dropFirst() : text
        let name = body.prefix { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        guard let first = name.first, first.isLetter, text.count <= 200 else { return false }
        let rest = body.dropFirst(name.count)
        if rest.isEmpty { return true }
        return rest.first?.isWhitespace == true && partialTagNames.contains(String(name).lowercased())
            && (rest.contains("=") || rest.allSatisfy(\.isWhitespace))
    }

    private static func isURLStart(_ characters: [Character], at index: Int) -> Bool {
        guard index == 0 || !(characters[index - 1].isLetter || characters[index - 1].isNumber) else { return false }
        let prefix = String(characters[index..<min(characters.count, index + 8)]).lowercased()
        return prefix.hasPrefix("http://") || prefix.hasPrefix("https://")
    }
}
