import AgentCore
import AppKit

/// A finished turn's work folded into one summary line above its answer; opening it
/// shows the tool calls and messages in place.
@MainActor
final class AgentCompletedWorkRow: AgentTimelineRow {
    var turn: AgentChatTurn?
    private var expanded = false
    private let disclosure = PillButton("", style: .plain)
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        disclosure.translatesAutoresizingMaskIntoConstraints = true
        disclosure.alignment = .left
        disclosure.font = AppFont.system(14)
        addSubview(disclosure)
        disclosure.onPress = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.updateDisclosure()
            self.onDisclosure?()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Set when the turn has no answer to show its duration below, so the summary says it.
    var duration: TimeInterval?
    private var toolCount = 0
    private var failedCount = 0
    private var messageCount = 0
    private var icons: [AppIcon] = []

    /// A call the agent made. Thinking, plans, todo updates and compaction are tool
    /// items on the wire, but they aren't calls.
    static func isToolCall(_ item: AgentChatItem) -> Bool {
        guard item.kind == .tool else { return false }
        return !["reasoning", "proposed_plan", "todo_list", "compaction", "error"].contains(item.workContext?.itemType ?? "")
    }

    override func update(_ items: [AgentChatItem]) {
        let calls = items.filter(Self.isToolCall)
        toolCount = calls.count
        failedCount = calls.filter {
            AgentToolRowPresentation.indicatesFailure($0.tool, status: AgentToolRowPresentation.status($0))
        }.count
        messageCount = items.filter { $0.kind == .assistant }.count
        actions = Self.actions(calls.map { $0.tool ?? AgentToolActivity() })
        lines = Self.changedLines(calls.compactMap(\.tool))
        var icons: [AppIcon] = []
        for item in calls {
            let icon = Self.icon(item.tool?.category)
            if !icons.contains(icon) { icons.append(icon) }
        }
        self.icons = Array(icons.prefix(4))
        updateDisclosure()
    }

    /// What the calls did, by kind, in the order the work first did each.
    private var actions: [(category: AgentToolActivity.Category, count: Int)] = []
    /// Lines the work's edits added and removed, when their diffs say.
    private(set) var lines: (added: UInt64, removed: UInt64)?

    static func actions(_ tools: [AgentToolActivity]) -> [(category: AgentToolActivity.Category, count: Int)] {
        var order: [AgentToolActivity.Category] = []
        var counts: [AgentToolActivity.Category: Int] = [:]
        // Reads and edits count the files they touched, so three edits of one file read as one.
        var files: [AgentToolActivity.Category: Set<String>] = [:]
        for tool in tools {
            let category = tool.category ?? .other
            if counts[category] == nil { order.append(category) }
            counts[category, default: 0] += 1
            let paths = (tool.fileChanges?.map(\.path) ?? []) + (tool.filePaths ?? [])
                + (tool.fileChangeDetails.map { [$0.fileName] } ?? [])
            if category == .read || category == .edit, !paths.isEmpty { files[category, default: []].formUnion(paths) }
        }
        return order.map { category in
            let touched = files[category]?.count ?? 0
            return (category, touched > 0 ? touched : counts[category] ?? 0)
        }
    }

    static func changedLines(_ tools: [AgentToolActivity]) -> (added: UInt64, removed: UInt64)? {
        var added: UInt64 = 0, removed: UInt64 = 0, known = false
        for tool in tools where tool.category == .edit {
            if let details = tool.fileChangeDetails, details.additions != nil || details.deletions != nil {
                added += details.additions ?? 0; removed += details.deletions ?? 0; known = true
                continue
            }
            for change in tool.fileChanges ?? [] {
                guard let diff = change.diff else { continue }
                known = true
                let counts = UnifiedDiff.counts(diff)
                added += UInt64(counts.additions); removed += UInt64(counts.deletions)
            }
        }
        return known && added + removed > 0 ? (added, removed) : nil
    }

    /// One phrase per kind of action, as a person would say it: `Ran 2 commands`, `read 3 files`.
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

    /// `Ran 2 commands, read 3 files, 1 message · 1 failed`, naming only what the work holds.
    var summary: String {
        var label = actionsLabel
        if failedCount > 0 { label += " · \(failedCount) failed" }
        if let duration { label += " · " + AgentTurnTime.duration(duration) }
        if turn?.status == .failed { label += " · Failed" }
        return label
    }

    /// At most this many kinds of action are named; the rest are counted together.
    static let namedActions = 2

    /// The actions and messages, naming the first two kinds of action when there are more
    /// than three: `Read 6 files, ran 3 commands and 4 other actions, 2 messages`, so the
    /// line stays short in an inspector.
    private var actionsLabel: String { actionsLabel(brevity: 0) }

    /// How many shorter forms of the label there are after the full one.
    static let brevityLevels = 3

    /// The label at a `brevity`: 0 names up to three kinds; 1 names one and counts the
    /// rest; 2 counts every action; 3 also drops the messages. A narrow row takes the
    /// first that fits, so the line never ends in an ellipsis.
    private func actionsLabel(brevity: Int) -> String {
        let total = actions.reduce(0) { $0 + $1.count }
        var parts: [String]
        if brevity >= 2 {
            parts = total > 0 ? ["\(total) action" + (total == 1 ? "" : "s")] : []
        } else {
            // A single kind left over is named, since counting it takes as many words.
            let limit = brevity == 0 ? Self.namedActions : 1
            let named = actions.count <= limit + 1 && brevity == 0 ? actions.count : min(actions.count, limit)
            parts = actions.prefix(named).map { Self.phrase($0.category, $0.count) }
            let others = actions.dropFirst(named).reduce(0) { $0 + $1.count }
            if others > 0, var last = parts.popLast() {
                last += brevity == 0 ? " and \(others) other action" + (others == 1 ? "" : "s") : " and \(others) more"
                parts.append(last)
            }
        }
        if messageCount > 0, brevity < 3 { parts.append("\(messageCount) message" + (messageCount == 1 ? "" : "s")) }
        let label = parts.isEmpty ? (turn == nil ? "Earlier work" : "Completed work") : parts.joined(separator: ", ")
        return label.prefix(1).uppercased() + label.dropFirst()
    }

    /// What went wrong, said first in the danger color so a narrow row never cuts it off.
    var alert: String? {
        let parts = [turn?.status == .failed ? "Failed" : nil, failedCount > 0 ? "\(failedCount) failed" : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Below this width the row drops its category icons, which repeat what the words say.
    static let iconWidth: CGFloat = 360
    private var laneWidth: CGFloat = 640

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

    private func updateDisclosure() {
        // The fullest label that fits the lane: the row's own inset of 8 is outside it.
        for brevity in 0...Self.brevityLevels {
            let title = disclosureTitle(brevity: brevity)
            disclosure.attributedTitle = title
            if brevity == Self.brevityLevels || ceil(disclosure.cell?.cellSize.width ?? 0) <= laneWidth + 8 { break }
        }
        let label = summary
        disclosure.lineBreakMode = .byTruncatingTail
        disclosure.toolTip = label + (lines.map { "  +\($0.added) −\($0.removed)" } ?? "")
        disclosure.contentTintColor = theme.fgDim
        let spoken = lines.map { ", \($0.added) lines added, \($0.removed) removed" } ?? ""
        disclosure.setAccessibilityLabel((expanded ? "Collapse " : "Expand ") + label + spoken)
        disclosure.setAccessibilityExpanded(expanded)
    }

    private func disclosureTitle(brevity: Int) -> NSAttributedString {
        let title = NSMutableAttributedString()
        func append(_ icon: AppIcon, size: CGFloat, gap: CGFloat) {
            let attachment = NSTextAttachment()
            attachment.image = icon.image(size: size, scale: AppIcon.inlineScale, color: theme.fgDim)?.tiffRepresentation.flatMap(NSImage.init(data:))
            attachment.bounds = NSRect(x: 0, y: -2, width: size, height: size)
            title.append(NSAttributedString(attachment: attachment))
            let space = NSTextAttachment()
            space.bounds = NSRect(x: 0, y: 0, width: gap, height: 1)
            title.append(NSAttributedString(attachment: space))
        }
        append(expanded ? .chevronDown : .chevronRight, size: 12, gap: 10)
        let font = disclosure.font ?? AppFont.system(14)
        title.addAttributes([.font: font, .foregroundColor: theme.fgDim], range: NSRange(location: 0, length: title.length))
        if let alert {
            title.append(NSAttributedString(string: alert + " · ", attributes: [.font: font, .foregroundColor: theme.danger]))
        }
        title.append(NSAttributedString(string: actionsLabel(brevity: brevity) + (duration.map { " · " + AgentTurnTime.duration($0) } ?? ""),
                                        attributes: [.font: font, .foregroundColor: theme.fgDim]))
        if let lines {
            let digits = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize - 1, weight: .regular)
            title.append(NSAttributedString(string: "  "))
            if lines.added > 0 {
                title.append(NSAttributedString(string: "+" + Self.compactCount(lines.added), attributes: [.font: digits, .foregroundColor: theme.diffAdd]))
            }
            if lines.removed > 0 {
                title.append(NSAttributedString(string: (lines.added > 0 ? " " : "") + "−" + Self.compactCount(lines.removed),
                                                attributes: [.font: digits, .foregroundColor: theme.diffRemove]))
            }
        }
        if !icons.isEmpty, laneWidth >= Self.iconWidth, brevity == 0 {
            let space = NSTextAttachment()
            space.bounds = NSRect(x: 0, y: 0, width: 10, height: 1)
            title.append(NSAttributedString(attachment: space))
            for icon in icons { append(icon, size: 14, gap: 4) }
        }
        // The icons after the counts share the label's line metrics.
        title.enumerateAttribute(.font, in: NSRange(location: 0, length: title.length)) { value, range, _ in
            if value == nil { title.addAttribute(.font, value: font, range: range) }
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        title.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: title.length))
        return title
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat { 30 }

    override func layoutRow(width: CGFloat) {
        if laneWidth != width {
            laneWidth = width
            updateDisclosure()
        }
        disclosure.frame = NSRect(x: -8, y: 3, width: min(width, ceil(disclosure.cell?.cellSize.width ?? 180)), height: 24)
    }

    override func themeDidChange() { updateDisclosure() }

    override func captureState() -> AgentTimelineRowState { AgentTimelineRowState(expanded: expanded) }

    override func restoreState(_ state: AgentTimelineRowState) {
        expanded = state.expanded
        updateDisclosure()
    }
}
