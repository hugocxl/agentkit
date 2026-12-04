import AgentCore
import AppKit

/// VoiceOver rotors over the whole conversation, not only the rows mounted around the
/// viewport: Messages, Tool calls, Headings, Links and Code blocks. A rotor step scrolls to
/// the entry it finds, which mounts its row, and returns the row or the text in it.
@MainActor
enum AgentTranscriptRotors {
    enum Kind: CaseIterable {
        case messages, tools, headings, links, code

        var label: String {
            switch self {
            case .messages: "Messages"
            case .tools: "Tool calls"
            case .headings: "Headings"
            case .links: "Links"
            case .code: "Code blocks"
            }
        }

        /// Whether an entry's item can hold a target, from its source alone, so a search
        /// mounts only rows worth looking in.
        func mayContain(_ item: AgentChatItem) -> Bool {
            switch self {
            case .messages: return item.kind == .user || item.kind == .assistant
            case .tools: return item.kind == .tool
            case .headings:
                return item.kind == .assistant && (item.text.hasPrefix("#") || item.text.contains("\n#"))
            case .links:
                return (item.kind == .assistant || item.kind == .user) && (item.text.contains("](") || item.text.contains("://"))
            case .code:
                return (item.kind == .assistant || item.kind == .user) && (item.text.contains("```") || item.text.contains("~~~"))
            }
        }

        /// Whether an entry shows a target, read from its source without mounting it: a
        /// closed line of work counts for Tool calls when it folds any, and a heading or code block
        /// counts only when the message's Markdown has one, not a `#` in a fence.
        @MainActor func holdsTarget(_ entry: (items: [AgentChatItem], grouped: Bool)) -> Bool {
            if self == .tools { return entry.items.contains { mayContain($0) } }
            guard !entry.grouped, let item = entry.items.first, mayContain(item) else { return false }
            switch self {
            case .headings:
                return Self.contains(AgentResponseParser.parse(item.text, parseRawHTML: item.kind == .assistant)) {
                    if case .heading = $0 { return true } else { return false }
                }
            case .code:
                return Self.contains(AgentResponseParser.parse(item.text, parseRawHTML: item.kind == .assistant)) { $0.isCodeLike }
            default:
                return true
            }
        }

        @MainActor private static func contains(_ blocks: [AgentMarkdown.Block], where match: (AgentMarkdown.Block) -> Bool) -> Bool {
            blocks.contains { block in
                if match(block) { return true }
                switch block {
                case .nested(_, let children): return contains(children, where: match)
                // Containers parsed when rendered: look inside them the same way.
                case .quote(let text), .details(_, let text, _), .list(_, let text, _, _), .listBlock(_, let text, _, _):
                    return contains(AgentResponseParser.parse(text, parseRawHTML: false), where: match)
                default: return false
                }
            }
        }
    }

    static func rotors(for document: AgentTranscriptDocument) -> [NSAccessibilityCustomRotor] {
        Kind.allCases.map { kind in
            NSAccessibilityCustomRotor(label: kind.label, itemSearchDelegate: Search(kind: kind, document: document))
        }
    }

    /// A target in reading order: an entry, a text view in it and a range of that text.
    struct Target {
        var entry: Int
        var element: NSView
        var range: NSRange?
    }

    /// The targets of `kind` in a mounted row, in reading order.
    static func targets(_ kind: Kind, in row: AgentTimelineRow, entry: Int) -> [Target] {
        switch kind {
        case .messages, .tools:
            return [Target(entry: entry, element: row, range: nil)]
        case .headings, .links, .code:
            guard let message = row as? AgentMessageRow else { return [] }
            return message.accessibilityTargets(kind).map { Target(entry: entry, element: $0.view, range: $0.range) }
        }
    }

    @MainActor
    final class Search: NSObject, @preconcurrency NSAccessibilityCustomRotorItemSearchDelegate {
        let kind: Kind
        weak var document: AgentTranscriptDocument?

        init(kind: Kind, document: AgentTranscriptDocument) {
            self.kind = kind
            self.document = document
        }

        func rotor(_ rotor: NSAccessibilityCustomRotor, resultFor searchParameters: NSAccessibilityCustomRotor.SearchParameters)
            -> NSAccessibilityCustomRotor.ItemResult? {
            guard let document else { return nil }
            let current = searchParameters.currentItem
            let forward = searchParameters.searchDirection == .next
            guard let target = Self.search(kind, in: document, from: (current?.targetElement as? NSView).map { ($0, current?.targetRange) },
                                           forward: forward) else { return nil }
            let result = NSAccessibilityCustomRotor.ItemResult(targetElement: target.element)
            if let range = target.range { result.targetRange = range }
            return result
        }

        /// The next target of `kind` after `current` (or from the start or end), scrolled into
        /// view. Entries are picked from their sources; only those that hold a target mount.
        /// A search that finds nothing leaves the view where it was, and one that moves it
        /// tells the host, so following the end lets go.
        static func search(_ kind: Kind, in document: AgentTranscriptDocument, from current: (view: NSView, range: NSRange?)?, forward: Bool) -> Target? {
            let entries = document.accessibilityEntries
            guard !entries.isEmpty else { return nil }
            let saved = document.accessibilityViewport()
            let found = find(kind, in: document, entries: entries, from: current, forward: forward)
            guard let found else {
                document.restoreAccessibilityViewport(saved)
                return nil
            }
            if document.entry(at: found.entry, intersects: saved.rect) {
                // Already in view: put the view back exactly, so finding it moves nothing.
                document.restoreAccessibilityViewport(saved)
            } else {
                _ = document.revealEntry(at: found.entry)
                document.onAccessibilityReveal?()
            }
            return found
        }

        private static func find(_ kind: Kind, in document: AgentTranscriptDocument, entries: [(items: [AgentChatItem], grouped: Bool)],
                                 from current: (view: NSView, range: NSRange?)?, forward: Bool) -> Target? {
            let start = current.flatMap { document.entryIndex(containing: $0.view) }
            var order = Array(entries.indices)
            if !forward { order.reverse() }
            if let start, let position = order.firstIndex(of: start) { order = Array(order[position...]) }
            for index in order {
                guard kind.holdsTarget(entries[index]) else { continue }
                // A closed line of work stands for its steps: open it, as Find does, so the
                // rotor lands on each call's own row, then look again.
                if kind == .tools, entries[index].grouped, document.openWork(at: index) {
                    return find(kind, in: document, entries: document.accessibilityEntries, from: current, forward: forward)
                }
                guard let row = document.revealEntry(at: index) else { continue }
                var targets = targets(kind, in: row, entry: index)
                if !forward { targets.reverse() }
                if index == start, let current {
                    if let position = targets.firstIndex(where: { isSame($0, current) }) {
                        targets = Array(targets.dropFirst(position + 1))
                    } else if kind == .messages || kind == .tools {
                        // On the row itself: the next one is the next row.
                        targets = []
                    }
                }
                if let target = targets.first { return target }
            }
            return nil
        }

        private static func isSame(_ target: Target, _ current: (view: NSView, range: NSRange?)) -> Bool {
            guard target.element === current.view else { return false }
            guard let range = target.range else { return true }
            return current.range == range
        }
    }
}

extension AgentMessageRow {
    /// Headings, links or code blocks of a message, in reading order, for the rotors.
    func accessibilityTargets(_ kind: AgentTranscriptRotors.Kind) -> [(view: NSView, range: NSRange?)] {
        switch kind {
        case .headings:
            return headingTargets.map { ($0.text, $0.range) }
        case .code:
            return messageTextViews.filter { view in
                var parent = view.superview
                while let current = parent, !(current is AgentMessageRow) {
                    if current is AgentResponseCode { return true }
                    parent = current.superview
                }
                return false
            }.map { ($0, NSRange?.none) }
        case .links:
            return messageTextViews.flatMap { view -> [(view: NSView, range: NSRange?)] in
                guard let storage = view.textStorage else { return [] }
                var ranges: [(view: NSView, range: NSRange?)] = []
                storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                    if value != nil { ranges.append((view, range)) }
                }
                return ranges
            }
        case .messages, .tools:
            return [(self, nil)]
        }
    }
}
