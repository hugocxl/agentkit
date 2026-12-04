import AgentCore
import AppKit

/// How a stretch of the agent's work reads on its one line: what it is doing now, in a
/// person's words, while it works; a short summary once it is done.
@MainActor
enum AgentWorkPresentation {
    /// A call the agent made. Thinking, plans, todo updates and compaction are tool
    /// items on the wire, but they aren't calls.
    static func isToolCall(_ item: AgentChatItem) -> Bool {
        guard item.kind == .tool else { return false }
        return !["reasoning", "proposed_plan", "todo_list", "compaction", "error"].contains(item.workContext?.itemType ?? "")
    }

    static func isThought(_ item: AgentChatItem) -> Bool {
        item.kind == .tool && item.workContext?.itemType == "reasoning"
    }

    /// One step of the work, read once from its item.
    struct Step: Equatable {
        enum Kind: Equatable {
            case thought, read, search, findFiles, listFiles, fetch, webSearch
            case create, delete, write, edit, command, agent
            /// Any other tool, by its name for people.
            case other(String)
        }
        var kind: Kind
        /// What it worked on, as short as it reads: a file's name, a pattern, a command's first line.
        var target: String?
        var status: AgentToolActivity.Status
        var failed: Bool
        var category: AgentToolActivity.Category?
        /// A thought's newest heading, while it runs.
        var heading: String?
        var added: UInt64?
        var removed: UInt64?
        var started: Date?
        var ended: Date?

        var isRunning: Bool { status == .running || status == .queued }
        var interrupted: Bool { status == .interrupted }
    }

    /// The step `item` is. A turn that ended leaves nothing running: what still says so
    /// was cut off.
    static func step(_ item: AgentChatItem, root: String?, turnEnded: Bool) -> Step {
        var status = AgentToolRowPresentation.status(item)
        if turnEnded, status == .running || status == .queued { status = .interrupted }
        if isThought(item) {
            let heading = item.isComplete ? nil : AgentReasoningPresentation.heading(item.detail ?? "")
            return Step(kind: .thought, target: nil, status: item.isComplete ? .completed : status, failed: false,
                        category: nil, heading: heading, started: item.createdAt, ended: item.isComplete ? item.updatedAt : nil)
        }
        let activity = item.tool ?? AgentToolActivity(name: item.text)
        let name = AgentToolPresentation.displayName(activity)
        let operation = AgentToolPresentation.operation(activity, root: root)
        var kind: Step.Kind
        var target = operation
        switch activity.category ?? .other {
        case .read:
            kind = .read
            target = fileName(activity.filePaths?.first ?? operation)
        case .search:
            kind = name == "Find files" ? .findFiles : name == "List files" ? .listFiles : .search
            target = kind == .listFiles ? fileName(operation) : activity.searchPatterns?.first ?? activity.fileSearchDetails?.pattern ?? operation
        case .web:
            kind = name == "Fetch" ? .fetch : .webSearch
            if kind == .fetch, let url = activity.urls?.first ?? operation { target = host(url) }
            else { target = activity.searchPatterns?.first ?? operation }
        case .edit:
            kind = name == "Create" ? .create : name == "Delete" ? .delete : name == "Write" ? .write : .edit
            let paths = Set((activity.fileChanges ?? []).map(\.path) + (activity.fileChangeDetails.map { [$0.fileName] } ?? []))
            target = paths.count > 1 ? "\(paths.count) files" : fileName(paths.first ?? activity.filePaths?.first ?? operation)
        case .command:
            kind = .command
            let command = AgentCommandPresentation.command(activity)
            target = command.split(whereSeparator: \.isNewline).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? operation
        case .subagent:
            kind = .agent
        case .other:
            kind = .other(name)
        }
        if target?.isEmpty == true { target = nil }
        let counts = AgentToolPresentation.changeCounts(activity)
        return Step(kind: kind, target: target, status: status,
                    failed: AgentToolRowPresentation.indicatesFailure(activity, status: status),
                    category: activity.category, heading: nil, added: counts?.additions, removed: counts?.deletions,
                    started: activity.startedAt ?? item.createdAt,
                    ended: status == .running ? nil : activity.completedAt ?? item.updatedAt)
    }

    /// `Sources/App/Pane.swift` as `Pane.swift`.
    static func fileName(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    }

    private static func host(_ url: String) -> String {
        let bare = url.replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        let host = bare.split(separator: "/").first.map(String.init) ?? bare
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: Words

    /// `Reading`, `Searching for`: what the step is doing, before its target.
    static func doing(_ kind: Step.Kind) -> String {
        switch kind {
        case .thought: return "Thinking"
        case .read: return "Reading"
        case .search: return "Searching for"
        case .findFiles: return "Finding"
        case .listFiles: return "Listing"
        case .fetch: return "Fetching"
        case .webSearch: return "Searching the web for"
        case .create: return "Creating"
        case .delete: return "Deleting"
        case .write: return "Writing"
        case .edit: return "Editing"
        case .command: return "Running"
        case .agent: return "Agent:"
        case .other(let name): return "Using " + name
        }
    }

    /// `Read`, `Searched for`: what the step did, before its target.
    static func did(_ kind: Step.Kind) -> String {
        switch kind {
        case .thought: return "Thought"
        case .read: return "Read"
        case .search: return "Searched for"
        case .findFiles: return "Found"
        case .listFiles: return "Listed"
        case .fetch: return "Fetched"
        case .webSearch: return "Searched the web for"
        case .create: return "Created"
        case .delete: return "Deleted"
        case .write: return "Wrote"
        case .edit: return "Edited"
        case .command: return "Ran"
        case .agent: return "Agent:"
        case .other(let name): return "Used " + name
        }
    }

    /// What a verb stands for when its step has no target.
    private static func bare(_ kind: Step.Kind, doing: Bool) -> String {
        switch kind {
        case .search: return doing ? "Searching" : "Searched"
        case .findFiles: return doing ? "Finding files" : "Found files"
        case .listFiles: return doing ? "Listing files" : "Listed files"
        case .webSearch: return doing ? "Searching the web" : "Searched the web"
        case .agent: return doing ? "Running an agent" : "Ran an agent"
        case .read: return doing ? "Reading a file" : "Read a file"
        case .command: return doing ? "Running a command" : "Ran a command"
        case .edit, .create, .write, .delete: return doing ? "Editing a file" : "Edited a file"
        default: return doing ? Self.doing(kind) : did(kind)
        }
    }

    /// Several steps of one kind running at once: `Reading 3 files`.
    private static func doingMany(_ kind: Step.Kind, _ count: Int) -> String {
        switch kind {
        case .thought: return "Thinking"
        case .read: return "Reading \(count) files"
        case .search, .findFiles, .listFiles: return "Running \(count) searches"
        case .fetch: return "Fetching \(count) pages"
        case .webSearch: return "Searching the web"
        case .create, .delete, .write, .edit: return "Editing \(count) files"
        case .command: return "Running \(count) commands"
        case .agent: return "Running \(count) agents"
        case .other: return "Running \(count) tools"
        }
    }

    /// The parts of a phrase: a verb, a target set apart, and a font for the target.
    struct Phrase: Equatable {
        var lead: String
        var target: String?
        /// Commands read as code.
        var code = false
        /// Prose, such as an agent's task, keeps its start when shortened, as a command does.
        var prose = false
        var keepsStart: Bool { code || prose }
        /// Words after the target, such as `failed`.
        var trail: String?

        var plain: String { [lead, target, trail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
    }

    static func phrase(doing step: Step) -> Phrase {
        if step.kind == .thought { return Phrase(lead: step.heading ?? "Thinking") }
        guard let target = step.target else { return Phrase(lead: bare(step.kind, doing: true)) }
        return Phrase(lead: doing(step.kind), target: target, code: step.kind == .command, prose: step.kind == .agent)
    }

    static func phrase(done step: Step) -> Phrase {
        if step.kind == .thought {
            guard let start = step.started, let end = step.ended, end.timeIntervalSince(start) >= 1 else { return Phrase(lead: "Thought") }
            return Phrase(lead: "Thought for " + AgentTurnTime.duration(end.timeIntervalSince(start)))
        }
        guard let target = step.target else { return Phrase(lead: bare(step.kind, doing: false)) }
        return Phrase(lead: did(step.kind), target: target, code: step.kind == .command, prose: step.kind == .agent)
    }

    /// What went wrong with a step, said plainly: `swift build failed`, `Couldn't read Pane.swift`,
    /// `swift test interrupted`, `Interrupted while reading Pane.swift`.
    static func phrase(failed step: Step) -> Phrase {
        if step.interrupted, step.kind == .command, let target = step.target {
            return Phrase(lead: "", target: target, code: true, trail: "interrupted")
        }
        if step.interrupted {
            let doing = phrase(doing: step)
            let lead = doing.lead.prefix(1).lowercased() + doing.lead.dropFirst()
            return Phrase(lead: "Interrupted while " + lead, target: doing.target, code: doing.code)
        }
        if step.kind == .command, let target = step.target { return Phrase(lead: "", target: target, code: true, trail: "failed") }
        let doing = phrase(doing: step)
        if step.status == .denied { return Phrase(lead: "Not allowed:", target: doing.lead.lowercasedFirst + (doing.target.map { " " + $0 } ?? "")) }
        return Phrase(lead: "Couldn't " + verb(step.kind), target: doing.target, code: doing.code)
    }

    /// What the line says while the stretch runs: the step running now, several at once by
    /// their kind, else the newest one, so a pause between steps doesn't flicker.
    static func live(_ steps: [Step]) -> Phrase {
        // A call running says more than a thought the provider hasn't closed yet.
        let all = steps.filter(\.isRunning)
        let calls = all.filter { $0.kind != .thought }
        let running = calls.isEmpty ? all : calls
        if running.count > 1 {
            let kinds = running.map { family($0.kind) }
            if kinds.allSatisfy({ $0 == kinds[0] }) { return Phrase(lead: doingMany(running[0].kind, running.count)) }
            return Phrase(lead: "Running \(running.count) steps")
        }
        if let step = running.first ?? steps.last { return phrase(doing: step) }
        return Phrase(lead: "Thinking")
    }

    /// Kinds that read as one when several run at once.
    private static func family(_ kind: Step.Kind) -> Int {
        switch kind {
        case .thought: return 0
        case .read: return 1
        case .search, .findFiles, .listFiles: return 2
        case .fetch, .webSearch: return 3
        case .create, .delete, .write, .edit: return 4
        case .command: return 5
        case .agent: return 6
        case .other: return 7
        }
    }

    // MARK: Summary

    /// What the calls did, by kind, most telling first: edits, then commands, agents, the
    /// web, reads and searches. Reads and edits count the files they touched, so three
    /// edits of one file read as one.
    static func actions(_ tools: [AgentToolActivity]) -> [(category: AgentToolActivity.Category, count: Int)] {
        var counts: [AgentToolActivity.Category: Int] = [:]
        var files: [AgentToolActivity.Category: Set<String>] = [:]
        for tool in tools {
            let category = tool.category ?? .other
            counts[category, default: 0] += 1
            let paths = (tool.fileChanges?.map(\.path) ?? []) + (tool.filePaths ?? [])
                + (tool.fileChangeDetails.map { [$0.fileName] } ?? [])
            if category == .read || category == .edit, !paths.isEmpty { files[category, default: []].formUnion(paths) }
        }
        let order: [AgentToolActivity.Category] = [.edit, .command, .subagent, .web, .read, .search, .other]
        return order.compactMap { category in
            guard let count = counts[category] else { return nil }
            let touched = files[category]?.count ?? 0
            return (category, touched > 0 ? touched : count)
        }
    }

    static func changedLines(_ tools: [AgentToolActivity]) -> (added: UInt64, removed: UInt64)? {
        var added: UInt64 = 0, removed: UInt64 = 0, known = false
        for tool in tools where tool.category == .edit {
            guard let counts = AgentToolPresentation.changeCounts(tool) else { continue }
            added += counts.additions; removed += counts.deletions; known = true
        }
        return known && added + removed > 0 ? (added, removed) : nil
    }

    /// One phrase per kind of action, as a person would say it: `ran 2 commands`, `read 3 files`.
    static func phrase(_ category: AgentToolActivity.Category, _ count: Int) -> String {
        func plural(_ noun: String, _ plural: String? = nil) -> String {
            count == 1 ? "1 \(noun)" : "\(count) \(plural ?? noun + "s")"
        }
        switch category {
        case .command: return "ran " + plural("command")
        case .read: return "read " + plural("file")
        case .search: return "searched " + (count == 1 ? "once" : "\(count) times")
        case .edit: return "edited " + plural("file")
        case .web: return "browsed " + plural("page")
        case .subagent: return "ran " + plural("agent")
        case .other: return "used " + plural("tool")
        }
    }

    /// `1.2k`, `34k`, `1.5m`: a count that stays short however large it grows.
    static func compactCount(_ value: UInt64) -> String {
        func scaled(_ unit: Double, _ suffix: String) -> String {
            let scaled = Double(value) / unit
            let text = scaled < 10 ? String(format: "%.1f", scaled) : String(Int(scaled.rounded()))
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + suffix
        }
        if value < 1000 { return String(value) }
        if value < 999_500 { return scaled(1000, "k") }
        return scaled(1_000_000, "m")
    }

    static func icon(_ category: AgentToolActivity.Category?) -> AppIcon {
        switch category {
        case .command: return .terminal
        case .read: return .eye
        case .search: return .search
        case .edit: return .pencil
        case .web: return .globe
        case .subagent: return .cpu
        default: return .wrench
        }
    }

    /// How a settled line is drawn: its parts, so the row can try shorter forms until one fits.
    struct Style {
        var font: NSFont
        var code: NSFont
        var digits: NSFont
        var text: NSColor
        var strong: NSColor
        var danger: NSColor
        var added: NSColor
        var removed: NSColor
    }

    /// The summary of a finished stretch, the fullest form that fits `width`; never one cut
    /// off at its end. A failure leads, in the danger color, and is the last thing dropped.
    ///
    /// - Many steps: `Worked for 32s · edited 2 files, ran 3 commands and 4 more +12 −3`,
    ///   then one kind and a count, then a count of steps, then the time alone.
    /// - One step: `Ran swift build · 12s`, its target shortened in the middle to fit.
    /// - Thinking alone: `Thought for 12s`.
    static func summary(_ steps: [Step], tools: [AgentToolActivity], duration: TimeInterval?, width: CGFloat, style: Style) -> NSAttributedString {
        let time = duration.flatMap { $0 >= 1 ? AgentTurnTime.duration($0) : nil }
        let calls = steps.filter { $0.kind != .thought }
        let failures = steps.filter { $0.failed || $0.interrupted }
        let lines = changedLines(tools)

        func text(_ string: String, _ color: NSColor? = nil, font: NSFont? = nil) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [.font: font ?? style.font, .foregroundColor: color ?? style.text])
        }
        func render(_ phrase: Phrase, color: NSColor, targetLimit: CGFloat? = nil) -> NSMutableAttributedString {
            let result = NSMutableAttributedString()
            if !phrase.lead.isEmpty { result.append(text(phrase.lead, color)) }
            if var target = phrase.target {
                if let targetLimit { target = shortened(target, width: targetLimit, font: phrase.code ? style.code : style.font, code: phrase.keepsStart) }
                if result.length > 0 { result.append(text(" ", color)) }
                result.append(text(target, color, font: phrase.code ? style.code : style.font))
            }
            if let trail = phrase.trail { result.append(text(" " + trail, color)) }
            return result
        }
        func diff(_ result: NSMutableAttributedString) {
            guard let lines else { return }
            result.append(text("  "))
            if lines.added > 0 { result.append(text("+" + compactCount(lines.added), style.added, font: style.digits)) }
            if lines.removed > 0 {
                result.append(text((lines.added > 0 ? " " : "") + "−" + compactCount(lines.removed), style.removed, font: style.digits))
            }
        }
        func fits(_ string: NSAttributedString) -> Bool { ceil(string.size().width) <= width }
        func joined(_ parts: [NSAttributedString]) -> NSMutableAttributedString {
            let result = NSMutableAttributedString()
            for part in parts where part.length > 0 {
                if result.length > 0 { result.append(text(" · ")) }
                result.append(part)
            }
            return result
        }

        // What failed, from fullest to shortest.
        var failure: [NSAttributedString] = []
        if failures.count == 1, let step = failures.first {
            let phrase = phrase(failed: step)
            failure.append(render(phrase, color: style.danger))
            failure.append(text(step.interrupted ? "Interrupted" : "1 failed", style.danger))
        } else if failures.count > 1 {
            let interrupted = failures.allSatisfy(\.interrupted)
            failure.append(text(interrupted ? "\(failures.count) steps interrupted" : "\(failures.count) steps failed", style.danger))
            failure.append(text(interrupted ? "Interrupted" : "\(failures.count) failed", style.danger))
        }

        var forms: [NSAttributedString] = []
        if calls.isEmpty {
            // Thinking alone reads as the time it took.
            forms = [text(time.map { "Thought for " + $0 } ?? "Thought")]
        } else if calls.count == 1, let step = calls.first {
            if step.failed || step.interrupted {
                forms = [time.map { text($0) } ?? NSAttributedString(), NSAttributedString()]
            } else {
                let done = phrase(done: step)
                func single(_ limit: CGFloat?, timed: Bool) -> NSAttributedString {
                    let line = render(done, color: style.text, targetLimit: limit)
                    if timed, let time { line.append(text(" · " + time)) }
                    diff(line)
                    return line
                }
                // The step whole, then without its time, then with its target shortened: a
                // command keeps its start and its time after it, so no line ends in an ellipsis.
                forms = [single(nil, timed: true), single(nil, timed: false)]
                if let untimed = forms.last, !fits(untimed) {
                    let longest = single(nil, timed: done.keepsStart)
                    let over = ceil(longest.size().width) - width
                    let targetWidth = done.target.map { ceil(($0 as NSString).size(withAttributes: [.font: done.code ? style.code : style.font]).width) } ?? 0
                    forms.append(single(max(40, targetWidth - over - 4), timed: done.keepsStart))
                    forms.append(render(Phrase(lead: bare(step.kind, doing: false)), color: style.text))
                }
            }
        } else {
            let kinds = actions(calls.isEmpty ? [] : tools)
            let total = kinds.reduce(0) { $0 + $1.count }
            let steps = "\(total) step" + (total == 1 ? "" : "s")
            /// What the work did, then how long it took: the words lead, so a narrow line
            /// says what happened before it says for how long.
            func sentence(_ parts: [String], timed: Bool = true) -> NSMutableAttributedString {
                let words = parts.joined(separator: ", ")
                return joined([text(words.prefix(1).uppercased() + words.dropFirst()), timed ? time.map { text($0) } : nil].compactMap { $0 })
            }
            func named(_ count: Int, timed: Bool = true) -> NSMutableAttributedString {
                var parts = kinds.prefix(count).map { phrase($0.category, $0.count) }
                let others = kinds.dropFirst(count).reduce(0) { $0 + $1.count }
                if others > 0, var last = parts.popLast() {
                    last += " and \(others) more"
                    parts.append(last)
                }
                let line = sentence(parts, timed: timed)
                if kinds.prefix(count).contains(where: { $0.category == .edit }) { diff(line) }
                return line
            }
            // What the work did outlasts how long it took.
            forms += [named(2), named(2, timed: false), named(1), named(1, timed: false)]
            forms.append(sentence([steps]))
            forms.append(sentence([steps], timed: false))
        }
        guard !failure.isEmpty else { return forms.first(where: fits) ?? forms.last ?? NSAttributedString() }
        // What went wrong leads and is the last thing to give way: the work beside it
        // shortens first, then the failure's own target, in the middle.
        if failures.count == 1, let step = failures.first, let full = failure.first, !fits(full) {
            let phrase = phrase(failed: step)
            if let target = phrase.target {
                let font = phrase.code ? style.code : style.font
                let targetWidth = ceil((target as NSString).size(withAttributes: [.font: font]).width)
                let limit = max(40, targetWidth - (ceil(full.size().width) - width) - 4)
                failure.insert(render(phrase, color: style.danger, targetLimit: limit), at: 1)
            }
        }
        for fail in failure {
            for form in forms where form.length > 0 {
                let line = joined([fail, form])
                if fits(line) { return line }
            }
            if fits(fail) { return fail }
        }
        return failure.last ?? NSAttributedString()
    }

    /// `text` shortened to `width`: a command keeps its start, which says what it runs; a
    /// path or pattern its start and end, `Sources/…/Pane.swift`.
    static func shortened(_ text: String, width: CGFloat, font: NSFont, code: Bool) -> String {
        let attributes: [NSAttributedString.Key: Any] = [.font: font]
        guard (text as NSString).size(withAttributes: attributes).width > width, text.count > 4 else { return text }
        var keep = text.count - 1
        while keep > 2 {
            let head = text.prefix(code ? keep : (keep + 1) / 2), tail = code ? "" : text.suffix(keep / 2)
            let candidate = head.trimmingCharacters(in: .whitespaces) + "…" + String(tail)
            if (candidate as NSString).size(withAttributes: attributes).width <= width { return candidate }
            keep -= max(1, keep / 12)
        }
        return String(text.prefix(1)) + "…"
    }
}

private extension String {
    var lowercasedFirst: String { prefix(1).lowercased() + dropFirst() }
}

extension AgentWorkPresentation {
    /// The verb a "Couldn't" takes: `read`, `search for`.
    static func verb(_ kind: Step.Kind) -> String {
        switch kind {
        case .read: return "read"
        case .search: return "search for"
        case .findFiles: return "find"
        case .listFiles: return "list"
        case .fetch: return "fetch"
        case .webSearch: return "search the web for"
        case .create: return "create"
        case .delete: return "delete"
        case .write: return "write"
        case .edit: return "edit"
        case .command: return "run"
        case .agent: return "run an agent:"
        case .thought: return "think"
        case .other(let name): return "use " + name
        }
    }
}
