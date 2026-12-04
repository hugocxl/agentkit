import Foundation
import AgentCore

// Agent Client Protocol `session/update` notifications as transcript items.
internal final class AcpSessionUpdates {
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private var items: [String: AgentChatItem] = [:]
    /// Tools that go on after their prompt ends, by ID, while they run: a shell command the
    /// agent waits on, or a scheduled wake. The agent replies by itself when they finish.
    private var outliving: Set<String> = []
    /// Tools still running when a turn ended, so a later update keeps their title and input.
    private var carried: [String: AgentChatItem] = [:]
    /// The order items began in, so a turn's end completes them in order.
    private var order: [String] = []
    /// The message or thought chunks without an ID of their own join, until something else starts.
    private var openMessage: String?
    private var openThought: String?
    private var counter = 0
    /// Every item ID this turn begins with, unique per runtime.
    private(set) var turnID = "acp-turn-0"
    private var turnNumber = 0
    /// The model the agent says it runs, from its options.
    var currentModel: String?
    /// Registered host application tool names whose provider-side MCP tool updates are
    /// superseded by AgentKit's authoritative application tool items.
    var applicationToolNames: Set<String> = []
    private var ignoredToolCalls: Set<String> = []
    /// Tool calls a turn that ended already settled, so a late update for one, as agents send
    /// after a cancelled prompt answers, doesn't look like new work.
    private var endedToolCalls: Set<String> = []
    /// Item IDs of tool calls that reuse a `toolCallId` an ended turn settled, by that ID, as
    /// agents that number their calls per prompt do: each gets an item of its own, so its
    /// updates aren't taken for the earlier call's and the earlier card stays as it was.
    private var reusedToolCalls: [String: String] = [:]
    /// Plans reported with `plan_update`, by `planId`, which outlive the turn that made them.
    private var plans: [String: AgentChatItem] = [:]
    /// Compactions by ID, which later updates and summary chunks patch in place.
    private var compactions: [String: AgentChatItem] = [:]

    init(onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.onEvent = onEvent }

    /// Whether a tool that outlives its prompt still runs, so the turn stays open after it.
    var holdsTurn: Bool { !outliving.isEmpty }

    /// Whether a tool call of this turn, or one carried from an earlier turn, still runs.
    var runsTools: Bool {
        !outliving.isEmpty || items.values.contains { $0.tool?.status == .running && !$0.isComplete }
    }

    /// Whether an update arriving between turns is for a tool call an ended turn already
    /// settled, rather than for new work or a tool that outlived its prompt.
    func isLateUpdate(_ update: [String: Any]) -> Bool {
        guard update["sessionUpdate"] as? String == "tool_call_update",
              let callID = update["toolCallId"] as? String else { return false }
        return endedToolCalls.contains(itemID(forToolCall: callID))
    }

    /// The transcript item of the tool call the agent names `callID` now.
    func itemID(forToolCall callID: String) -> String {
        reusedToolCalls[callID] ?? "acp-tool:" + callID
    }

    /// Separates surrounding assistant text or thought chunks around an application tool call.
    func breakOpenChunks() {
        openMessage = nil
        openThought = nil
    }

    func beginTurn() {
        turnNumber += 1
        turnID = "acp-turn-\(UUID().uuidString.prefix(8).lowercased())-\(turnNumber)"
        items.removeAll()
        order.removeAll()
        openMessage = nil
        openThought = nil
    }

    /// One `session/update`'s `update` object. Returns the `sessionUpdate` it was.
    @discardableResult
    func receive(_ update: [String: Any]) -> String? {
        guard let kind = update["sessionUpdate"] as? String else { return nil }
        switch kind {
        case "agent_message_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return kind }
            openThought = nil
            let id = chunkID(update, open: &openMessage, prefix: "msg")
            if items[id] == nil {
                remember(AgentChatItem(id: id, kind: .assistant, text: "", isComplete: false,
                                       workContext: .init(providerTurnID: turnID)))
            }
            items[id]?.text += text
            onEvent(.textDelta(id: id, text: text))
        case "agent_thought_chunk":
            guard let text = Self.text(update["content"]), !text.isEmpty else { return kind }
            openMessage = nil
            let id = chunkID(update, open: &openThought, prefix: "thought")
            var item = items[id] ?? AgentChatItem(id: id, kind: .tool, text: "Thinking", detail: "", isComplete: false,
                workContext: .init(providerTurnID: turnID, itemType: "reasoning", sourceStatus: "running"))
            item.detail = (item.detail ?? "") + text
            remember(item)
        case "tool_call", "tool_call_update":
            openMessage = nil
            openThought = nil
            toolCall(update)
        case "plan":
            let entries = update["entries"] as? [[String: Any]] ?? []
            guard !entries.isEmpty else { return kind }
            remember(plan(id: "turn-plan:" + turnID, entries: entries))
        case "plan_update":
            guard let content = update["plan"] as? [String: Any], let item = identifiedPlan(content) else { return kind }
            if plans[item.id] == nil, plans.count >= 64, let oldest = plans.values.min(by: { ($0.createdAt ?? .distantPast) < ($1.createdAt ?? .distantPast) }) {
                plans.removeValue(forKey: oldest.id)
            }
            plans[item.id] = item
            remember(item)
        case "plan_removed":
            // A removal for a plan this runtime never saw is ignored, as the protocol asks.
            guard let planID = update["planId"] as? String, var item = plans.removeValue(forKey: Self.planItemID(planID)) else { return kind }
            item.isComplete = true
            item.updatedAt = Date()
            item.workContext?.planStatus = "superseded"
            item.workContext?.sourceStatus = "completed"
            if items[item.id] != nil { items[item.id] = item }
            onEvent(.item(item))
        case "available_commands_update":
            let rows = update["availableCommands"] as? [[String: Any]] ?? []
            onEvent(.commandDescriptors(Self.commands(rows)))
        case "usage_update":
            guard let used = agentTokenCount(update["used"]) else { return kind }
            onEvent(.contextUsage(AgentContextUsage(usedTokens: used, contextWindow: agentContextWindow(update["size"]))))
        case "notice":
            notice(update)
        case "compaction_update":
            compaction(update)
        case "compaction_summary_chunk":
            guard let compactionID = update["compactionId"] as? String, let text = Self.text(update["content"]) else { return kind }
            let id = "acp-compaction:" + compactionID
            var item = items[id] ?? compactions[id] ?? Self.compactionItem(id: id, status: "in_progress", turnID: turnID)
            item.detail = String(((item.detail ?? "") + text).suffix(Self.toolTextLimit))
            item.updatedAt = Date()
            compactions[id] = item
            remember(item)
        default:
            // user_message_chunk is the agent's echo of a prompt the transcript already holds;
            // mode, option and session-info changes are the runtime's; the rest aren't shown.
            break
        }
        return kind
    }

    /// Completes every open item as the turn ended: done, or stopped when `interrupted`.
    func endTurn(interrupted: Bool, failed: Bool = false) {
        for id in order where outliving.contains(id) && !interrupted && !failed {
            if let item = items[id] { carried[id] = item }
        }
        if interrupted || failed {
            outliving.removeAll()
            // Tools carried from earlier turns stop with this one.
            for id in carried.keys { endedToolCalls.insert(id) }
            carried.removeAll()
        }
        if carried.count > 64 { carried.removeAll() }
        if endedToolCalls.count > 512 { endedToolCalls.removeAll(); reusedToolCalls.removeAll() }
        for id in order where id.hasPrefix("acp-tool:") && carried[id] == nil { endedToolCalls.insert(id) }
        for id in order {
            guard var item = items[id], !item.isComplete else { continue }
            item.isComplete = true
            item.updatedAt = Date()
            let status = failed ? "failed" : interrupted ? "interrupted" : "completed"
            switch item.workContext?.itemType {
            case "reasoning":
                item.workContext?.sourceStatus = status == "completed" ? "completed" : "interrupted"
            case "todo_list":
                item.workContext?.sourceStatus = status
            default:
                if var tool = item.tool {
                    if tool.status == .running { tool.status = failed ? .failed : interrupted ? .interrupted : .completed }
                    tool.completedAt = tool.completedAt ?? Date()
                    item.tool = tool
                    item.workContext?.sourceStatus = status
                }
            }
            items[id] = item
            onEvent(.item(item))
        }
        items.removeAll()
        order.removeAll()
        openMessage = nil
        openThought = nil
    }

    // MARK: Pieces

    private func remember(_ item: AgentChatItem) {
        if items[item.id] == nil { order.append(item.id) }
        items[item.id] = item
        onEvent(.item(item))
    }

    /// A chunk's item: its message ID when it has one, else the one still open, else a new one.
    private func chunkID(_ update: [String: Any], open: inout String?, prefix: String) -> String {
        if let message = update["messageId"] as? String, !message.isEmpty {
            let id = "acp-\(prefix):\(turnID):\(message)"
            open = id
            return id
        }
        if let open { return open }
        counter += 1
        let id = "acp-\(prefix):\(turnID):\(counter)"
        open = id
        return id
    }

    private func toolCall(_ update: [String: Any]) {
        guard let callID = update["toolCallId"] as? String, !callID.isEmpty else { return }
        if !applicationToolNames.isEmpty {
            if ignoredToolCalls.contains(callID) { return }
            if AcpApplicationToolNaming.match(tool: update, registeredNames: applicationToolNames) != nil {
                if ignoredToolCalls.count > 512 { ignoredToolCalls.removeAll() }
                ignoredToolCalls.insert(callID)
                return
            }
        }
        if update["sessionUpdate"] as? String == "tool_call", endedToolCalls.contains(itemID(forToolCall: callID)) {
            // A new call under an ID an ended turn used: an item of this turn's own.
            reusedToolCalls[callID] = "acp-tool:\(turnID):\(callID)"
        }
        let id = itemID(forToolCall: callID)
        // Its turn already settled it; a late update would bring it back as new work.
        if update["sessionUpdate"] as? String == "tool_call_update", endedToolCalls.contains(id) { return }
        let previous = items[id] ?? carried[id]
        let kind = (update["kind"] as? String) ?? previous?.tool?.name.flatMap { Self.kinds[$0] }
        let title = (update["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? previous?.text ?? kind ?? "Tool"
        var activity = previous?.tool ?? AgentToolActivity(name: kind ?? "other", status: .running, startedAt: Date())
        if let kind {
            activity.name = kind
            activity.category = Self.category(kind, title: title)
            activity.presentation = Self.presentation(kind)
        } else if activity.category == nil {
            activity.category = AgentToolActivity.category(for: title)
        }
        if let raw = update["rawInput"] as? [String: Any], !raw.isEmpty {
            let cleaned = Self.stripToolSummary(raw)
            if activity.presentation == .command {
                let line = (cleaned["command"] ?? cleaned["cmd"] ?? cleaned["CommandLine"] ?? cleaned["command_line"] ?? cleaned["commandLine"]) as? String
                activity.input = Self.boundCommandLine(line ?? agentRuntimeJSON(cleaned) ?? "")
            } else {
                activity.input = agentRuntimeJSON(cleaned)
            }
            if let url = cleaned["url"] as? String { activity.urls = [url] }
            if let query = (cleaned["query"] as? String) ?? (cleaned["pattern"] as? String) { activity.searchPatterns = [query] }
        }
        let paths = (update["locations"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        if !paths.isEmpty { activity.filePaths = Array(paths.prefix(64)) }
        if let content = update["content"] as? [[String: Any]] {
            let texts = content.compactMap { block -> String? in
                guard block["type"] as? String == "content" else { return nil }
                return Self.text(block["content"])
            }
            if !texts.isEmpty { activity.output = Self.boundOutput(texts.joined(separator: "\n")) }
        }
        // An ACP diff wins; Antigravity's input previews the edit only until one arrives.
        let diffs = Self.diffChanges(update)
        let changes = !diffs.isEmpty ? diffs : activity.fileChanges?.isEmpty ?? true ? Self.previewChanges(update) : []
        if !changes.isEmpty {
            activity.fileChanges = Array(changes.prefix(64))
            activity.filePaths = changes.map(\.path)
            activity.presentation = .fileChange
            activity.category = .edit
            activity.fileChangeDetails = .init(fileName: changes[0].path, diff: changes[0].diff,
                operations: changes.map { .init(operation: $0.kind ?? "update", path: $0.path) })
        }
        if let raw = update["rawOutput"] as? [String: Any] {
            let metadata = raw["metadata"] as? [String: Any]
            if let exit = (raw["exitCode"] ?? raw["exit_code"] ?? metadata?["exit"]) as? Int { activity.exitCode = exit }
            if activity.output == nil, let output = (raw["output"] ?? raw["stdout"]) as? String, !output.isEmpty {
                activity.output = Self.boundOutput(output)
            }
        }
        let status = (update["status"] as? String) ?? (previous == nil ? "pending" : nil)
        switch status {
        case "completed":
            activity.status = (activity.exitCode ?? 0) == 0 ? .completed : .failed
            activity.completedAt = Date()
        case "failed":
            activity.status = .failed
            activity.completedAt = Date()
        case "pending", "in_progress":
            activity.status = .running
        default:
            break
        }
        let done = activity.status == .completed || activity.status == .failed
        let raw = (update["rawInput"] as? [String: Any]) ?? previous.flatMap { $0.tool?.input?.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if !done, Self.outlivesPrompt(kind: kind, title: title, rawInput: raw) { outliving.insert(id) } else { outliving.remove(id) }
        if done { carried[id] = nil }
        var item = AgentChatItem(id: id, kind: .tool, text: title, isComplete: done, tool: activity,
                                 createdAt: previous?.createdAt ?? Date(), updatedAt: Date(),
                                 workContext: .init(providerTurnID: turnID,
                                                    sourceStatus: done ? (activity.status == .failed ? "failed" : "completed") : "running"))
        item.detail = activity.presentation == .fileChange ? nil : activity.output
        remember(item)
    }

    /// A checklist: the legacy `plan` update's entries, or an `items` plan's.
    private func plan(id: String, entries: [[String: Any]]) -> AgentChatItem {
        let steps = entries.prefix(64).enumerated().map { index, entry -> [String: String] in
            let text = (entry["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let status = entry["status"] as? String
            var step = ["id": "step-\(index + 1)", "text": text.isEmpty ? "Step \(index + 1)" : String(text.prefix(2000)),
                        "status": status == "in_progress" ? "running" : status == "completed" ? "completed" : "pending"]
            if let priority = entry["priority"] as? String, ["high", "medium", "low"].contains(priority) { step["priority"] = priority }
            return step
        }
        let done = !steps.isEmpty && steps.allSatisfy { $0["status"] == "completed" }
        return AgentChatItem(id: id, kind: .tool, text: "Updated plan",
                             detail: agentRuntimeJSON(["steps": steps]), isComplete: done,
                             createdAt: items[id]?.createdAt ?? plans[id]?.createdAt ?? Date(), updatedAt: Date(),
                             workContext: .init(providerTurnID: turnID, itemType: "todo_list",
                                                sourceStatus: done ? "completed" : "running", planStatus: done ? "completed" : "active"))
    }

    /// The transcript item of a plan the agent identifies by `planId`.
    static func planItemID(_ planID: String) -> String { "acp-plan:" + planID }

    /// A `plan_update`'s plan, which replaces the whole plan with its ID: a checklist, or a
    /// Markdown document shown as a proposed plan.
    private func identifiedPlan(_ content: [String: Any]) -> AgentChatItem? {
        guard let planID = content["planId"] as? String, !planID.isEmpty, planID.utf8.count <= 512 else { return nil }
        let id = Self.planItemID(planID)
        switch content["type"] as? String {
        case "items":
            return plan(id: id, entries: content["entries"] as? [[String: Any]] ?? [])
        case "markdown":
            let markdown = (content["content"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !markdown.isEmpty else { return nil }
            return AgentChatItem(id: id, kind: .tool, text: "Proposed plan", detail: String(markdown.prefix(64_000)), isComplete: true,
                                 createdAt: items[id]?.createdAt ?? plans[id]?.createdAt ?? Date(), updatedAt: Date(),
                                 workContext: .init(providerTurnID: turnID, itemType: "proposed_plan",
                                                    sourceStatus: "completed", planStatus: "active"))
        default:
            return nil
        }
    }

    /// A live notice, with its severity: an `error` shows as an error card, others as notices
    /// that keep the severity in `sourceStatus`. A notice never fails or stops the turn.
    private func notice(_ update: [String: Any]) {
        let title = (update["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let description = (update["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let text = [title, description].compactMap({ $0 }).joined(separator: ": ").nonEmpty else { return }
        let severity = (update["severity"] as? String).map { String($0.prefix(64)) }
        let context = severity == "error" ? AgentChatWorkContext(itemType: "error", sourceStatus: "error")
            : AgentChatWorkContext(sourceStatus: severity)
        onEvent(.item(AgentChatItem(kind: .notice, text: String(text.prefix(4000)), workContext: context)))
    }

    /// A `compaction_update`, which creates the compaction or patches it in place.
    private func compaction(_ update: [String: Any]) {
        guard let compactionID = update["compactionId"] as? String, !compactionID.isEmpty else { return }
        let id = "acp-compaction:" + compactionID
        let status = (update["status"] as? String).map { String($0.prefix(64)) } ?? "in_progress"
        var item = Self.compactionItem(id: id, status: status, turnID: turnID)
        let previous = items[id] ?? compactions[id]
        item.createdAt = previous?.createdAt ?? item.createdAt
        item.detail = previous?.detail
        // `summary` patches: omitted keeps it, null or empty clears it, blocks replace it.
        if update.keys.contains("summary") {
            item.detail = Self.text(update["summary"]).map { String($0.suffix(Self.toolTextLimit)) }
        }
        if status == "failed", let error = update["error"] as? String, !error.isEmpty {
            item.detail = String(error.prefix(Self.toolTextLimit))
        }
        if compactions[id] == nil, compactions.count >= 32 { compactions.removeAll() }
        compactions[id] = item
        remember(item)
    }

    private static func compactionItem(id: String, status: String, turnID: String) -> AgentChatItem {
        let done = ["completed", "failed", "cancelled"].contains(status)
        let text = switch status {
        case "failed": "Context compaction failed"
        case "cancelled": "Context compaction cancelled"
        case "completed": "Context compacted"
        case "in_progress": "Compacting context"
        default: "Context compaction"
        }
        return AgentChatItem(id: id, kind: .tool, text: text, isComplete: done, createdAt: Date(), updatedAt: Date(),
            workContext: .init(providerTurnID: turnID, itemType: "compaction", sourceStatus: status == "in_progress" ? "running" : status))
    }

    // MARK: Shapes

    /// Antigravity's own `schedule` call stays in progress until its wake fires.
    private static let scheduleTitles: Set<String> = ["Run schedule", "Running schedule"]

    /// Whether a running tool goes on after the prompt ends: a command the agent waits on,
    /// which isn't a daemon, or a scheduled wake.
    static func outlivesPrompt(kind: String?, title: String, rawInput: [String: Any]?) -> Bool {
        if scheduleTitles.contains(title) { return true }
        return kind == "execute" && rawInput?["IsDaemon"] as? Bool != true
    }

    /// The text of a content block, `{type: "text", text}`; other blocks have none.
    static func text(_ content: Any?) -> String? {
        if let blocks = content as? [[String: Any]] { return blocks.compactMap(text).joined().nonEmpty }
        guard let block = content as? [String: Any] else { return nil }
        switch block["type"] as? String {
        case "text": return block["text"] as? String
        case "resource_link": return (block["uri"] as? String).map { "[\(block["name"] as? String ?? $0)](\($0))" }
        default: return nil
        }
    }

    static func commands(_ rows: [[String: Any]]) -> [AgentCommandDescriptor] {
        var seen = Set<String>()
        return rows.prefix(256).compactMap { row in
            guard let name = row["name"] as? String, AgentSlashCommand.validName(name), seen.insert(name).inserted else { return nil }
            let hint = (row["input"] as? [String: Any])?["hint"] as? String
            return AgentCommandDescriptor(name: name, description: String((row["description"] as? String ?? "").prefix(512)),
                                          argumentHint: hint.map { String($0.prefix(128)) }, isSkill: false)
        }
    }

    /// ACP tool kinds by their own name, for updates that leave the kind out.
    private static let kinds: [String: String] = Dictionary(uniqueKeysWithValues:
        ["read", "edit", "delete", "move", "search", "execute", "think", "fetch", "switch_mode", "other"].map { ($0, $0) })

    static func category(_ kind: String, title: String) -> AgentToolActivity.Category {
        switch kind {
        case "read": .read
        case "edit", "delete", "move": .edit
        case "search": .search
        case "execute": .command
        case "fetch": .web
        default: AgentToolActivity.category(for: title)
        }
    }

    static func presentation(_ kind: String) -> AgentToolActivity.Presentation? {
        switch kind {
        case "execute": .command
        case "edit", "delete", "move": .fileChange
        default: .dynamicTool
        }
    }

    /// A whole-file diff of `old` to `new`, as the transcript's diff view reads it.
    static func diff(old: String?, new: String) -> String {
        let removed = (old ?? "").isEmpty ? [] : (old ?? "").components(separatedBy: "\n").map { "-" + $0 }
        let added = new.isEmpty ? [] : new.components(separatedBy: "\n").map { "+" + $0 }
        let lines = removed + added
        let limited = lines.count > 4000 ? Array(lines.prefix(4000)) + [AgentToolActivity.diffTruncationMarker] : lines
        return limited.joined(separator: "\n")
    }
}

extension AcpSessionUpdates {
    private static let toolTextLimit = 8_000

    /// The edits a tool call's `diff` content blocks make.
    static func diffChanges(_ toolCall: [String: Any]) -> [AgentToolActivity.FileChange] {
        (toolCall["content"] as? [[String: Any]] ?? []).compactMap { block in
            guard block["type"] as? String == "diff", let path = block["path"] as? String, !path.isEmpty else { return nil }
            let old = block["oldText"] as? String
            let new = block["newText"] as? String ?? ""
            return .init(path: path, diff: diff(old: old, new: new), kind: old == nil ? "add" : "update")
        }
    }

    /// The edit Antigravity's tool input describes, before an ACP `diff` arrives.
    static func previewChanges(_ toolCall: [String: Any]) -> [AgentToolActivity.FileChange] {
        guard let raw = toolCall["rawInput"] as? [String: Any] else { return [] }
        let paths = (toolCall["locations"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        return antigravityEditChange(raw: raw, locations: paths).map { [$0] } ?? []
    }

    /// The edits a permission request's tool call would make, bounded for an approval card:
    /// its diffs, else the edit its input previews.
    static func approvalFileChanges(_ toolCall: [String: Any]) -> [AgentToolActivity.FileChange]? {
        let diffs = diffChanges(toolCall)
        let changes = (diffs.isEmpty ? previewChanges(toolCall) : diffs).prefix(AgentApprovalRequest.maxFileChanges).map { change in
            var change = change
            if let diff = change.diff, diff.utf8.count > 64 * 1024 {
                change.diff = String(decoding: diff.utf8.prefix(64 * 1024), as: UTF8.self) + "\n" + AgentToolActivity.diffTruncationMarker
            }
            return change
        }
        return changes.isEmpty ? nil : Array(changes)
    }

    /// Keeps the head of a command line, where the program and its target are.
    static func boundCommandLine(_ text: String) -> String {
        guard text.count > toolTextLimit else { return text }
        return String(text.prefix(toolTextLimit)) + "\n\n[Command truncated]"
    }

    /// Keeps the tail of tool output, where errors and final results are.
    static func boundOutput(_ text: String) -> String {
        guard text.count > toolTextLimit else { return text }
        return "[Earlier output truncated]\n\n" + String(text.suffix(toolTextLimit))
    }

    /// Drops Antigravity's `toolSummary` from a tool's input, which only repeats its title.
    private static func stripToolSummary(_ raw: [String: Any]) -> [String: Any] {
        guard raw["toolSummary"] != nil else { return raw }
        var copy = raw
        copy.removeValue(forKey: "toolSummary")
        return copy
    }

    /// A live unified diff from Antigravity's `replace_file_content` or
    /// `multi_replace_file_content` input, in PascalCase or snake_case, before an ACP `diff`
    /// block arrives.
    static func antigravityEditChange(raw: [String: Any], locations: [String]) -> AgentToolActivity.FileChange? {
        let path = ((raw["TargetFile"] ?? raw["target_file"] ?? raw["path"] ?? raw["file_path"] ?? raw["filePath"]) as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? locations.first
        guard let path else { return nil }
        let rawChunks: [[String: Any]]
        if let list = (raw["ReplacementChunks"] ?? raw["replacement_chunks"]) as? [[String: Any]], !list.isEmpty {
            rawChunks = list
        } else if (raw["TargetContent"] ?? raw["target_content"]) != nil,
                  (raw["ReplacementContent"] ?? raw["replacement_content"]) != nil {
            rawChunks = [raw]
        } else {
            return nil
        }
        var lines: [String] = []
        for chunk in rawChunks {
            guard let target = (chunk["TargetContent"] ?? chunk["target_content"]) as? String,
                  let replacement = (chunk["ReplacementContent"] ?? chunk["replacement_content"]) as? String else { continue }
            let start = ((chunk["StartLine"] ?? chunk["start_line"]) as? Int).flatMap { $0 > 0 ? $0 : nil } ?? 1
            let oldLines = target.isEmpty ? [] : target.components(separatedBy: "\n")
            let newLines = replacement.isEmpty ? [] : replacement.components(separatedBy: "\n")
            lines.append("@@ -\(start),\(oldLines.count) +\(start),\(newLines.count) @@")
            lines += oldLines.map { "-" + $0 }
            lines += newLines.map { "+" + $0 }
            if lines.count > 4000 { break }
        }
        guard !lines.isEmpty else { return nil }
        let limited = lines.count > 4000 ? Array(lines.prefix(4000)) + [AgentToolActivity.diffTruncationMarker] : lines
        return AgentToolActivity.FileChange(path: path, diff: limited.joined(separator: "\n"), kind: "update")
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
