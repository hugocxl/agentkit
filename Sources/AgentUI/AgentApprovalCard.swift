import AgentCore
import AppKit

/// What a pending approval card shows, worked out from the request and from the tool call it
/// is about: the command as it will run, the edits as a diff, the agent's reason, and the
/// request's scope as labeled rows. Raw input shows only when none of that could be read.
struct AgentApprovalPresentation: Equatable {
    struct Row: Equatable {
        var label: String
        var value: String
        /// The value's first lines and a count of the rest, shown until the person opens
        /// the row; nil for a row short enough to show whole.
        var folded: String? = nil
    }

    /// The entries a long row lists before it folds the rest behind a count.
    static let foldedEntries = 8

    /// The request's own words, as Markdown; nil when they only name the tool or repeat the command.
    var message: String?
    /// The tool's name, when the request's text is only that.
    var tool: String?
    var command: String?
    var rows: [Row] = []
    var fileChanges: [AgentToolActivity.FileChange] = []
    /// The input as `Key: value` lines, when nothing above could be read from it.
    var raw: String?

    /// Hosts in the shown text that may pass for others; see `AgentConfusables`.
    var confusableHosts: [String] {
        var hosts: [String] = []
        for text in ([message, tool, command, raw] + rows.map(\.value) + fileChanges.map(\.path)).compactMap({ $0 }) {
            for host in AgentConfusables.suspiciousHosts(text) where !hosts.contains(host) { hosts.append(host) }
        }
        return hosts
    }

    /// Whether any shown text holds characters a screen wouldn't draw.
    var hasHiddenCharacters: Bool {
        ([message, tool, command, raw] + rows.map(\.value)).contains { $0.map(AgentHiddenCharacters.contains) == true }
            || fileChanges.contains { AgentHiddenCharacters.contains($0.path) || ($0.diff).map(AgentHiddenCharacters.containsInDiff) == true }
    }

    @MainActor
    static func make(_ item: AgentChatItem, tool related: AgentChatItem? = nil) -> AgentApprovalPresentation {
        var result = AgentApprovalPresentation()
        let interaction = item.interaction
        let input = (item.detail ?? "").isEmpty ? nil : item.detail.flatMap(Self.object)
        let activity = related?.tool
        // The command: the input's, else the tool call's, else a command request's summary.
        if let value = input?["command"] {
            result.command = (value as? String) ?? (value as? [String])?.map(Self.shellQuoted).joined(separator: " ")
        }
        if result.command == nil, let activity, activity.presentsCommand {
            let command = AgentCommandPresentation.command(activity)
            if !command.isEmpty { result.command = command }
        }
        if result.command == nil, item.workContext?.requestKind == "command", let summary = interaction?.summary, !summary.isEmpty {
            result.command = summary
        }
        let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isToolName(text) { result.tool = text }
        else if text != result.command?.trimmingCharacters(in: .whitespacesAndNewlines) { result.message = text }
        if result.message == nil, result.command == nil, let summary = interaction?.summary, summary != text, !summary.isEmpty {
            result.message = summary
        }
        // Why the agent asks: Claude's description, Codex's reason.
        let reason = ["description", "reason", "justification"].lazy.compactMap { input?[$0] as? String }.first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let reason, !reason.isEmpty, reason != result.message, reason != result.command {
            result.rows.append(Row(label: "Reason", value: reason))
        }
        if let url = input?["url"] as? String { result.rows.append(Row(label: "URL", value: url)) }
        if let summary = interaction?.summary, !item.isComplete, summary != text, summary != result.command,
           summary != result.message, summary != reason {
            result.rows.append(Row(label: "Request", value: summary))
        }
        if let scope = interaction?.scope { result.rows.append(Row(label: "Scope", value: scope)) }
        let requested = (interaction?.requested ?? []).filter { $0 != reason && $0 != result.command.map { "Command: " + $0 } }
        if !requested.isEmpty {
            let bullets = requested.map { "• " + $0 }
            let hidden = bullets.count - Self.foldedEntries
            let folded = hidden > 1
                ? (bullets.prefix(Self.foldedEntries) + ["• and \(hidden.formatted()) more"]).joined(separator: "\n") : nil
            result.rows.append(Row(label: "Asks for", value: bullets.joined(separator: "\n"), folded: folded))
        }
        if let origin = interaction?.origin, origin.isChild {
            result.rows.append(Row(label: "Asked by", value: (origin.name.map { "Agent " + $0 } ?? "A child agent")
                + (origin.agentID.map { " (\($0.prefix(40)))" } ?? "")))
        }
        // The edits: the request's preview, else the tool call's, else read from the input.
        if let changes = interaction?.fileChanges, changes.contains(where: { $0.diff?.isEmpty == false }) {
            result.fileChanges = changes
        } else if let changes = activity?.fileChanges, changes.contains(where: { $0.diff?.isEmpty == false }) {
            result.fileChanges = changes
        } else if let input, let change = Self.edit(input) {
            result.fileChanges = [change]
        }
        // Every other argument shows as is: what the card doesn't read is still what runs.
        var shown = Set<String>(Self.requestMetadata)
        if input?["command"] is String || input?["command"] is [String] { shown.insert("command") }
        if let reason, !reason.isEmpty,
           let key = ["description", "reason", "justification"].first(where: { input?[$0] is String }) { shown.insert(key) }
        if input?["url"] is String { shown.insert("url") }
        if let scope = interaction?.scope {
            for key in ["cwd", "grantRoot"] where (input?[key] as? String).map({ scope.hasSuffix($0) }) == true { shown.insert(key) }
        }
        if let input, let edit = Self.editPreview(input), result.fileChanges.contains(where: { $0.path == edit.change.path && $0.diff == edit.change.diff }) {
            shown.formUnion(["file_path", "path", "old_string", "new_string", "content", "edits"])
            if !edit.omitted.isEmpty { result.rows.append(Row(label: "Not shown", value: edit.omitted)) }
        }
        if let input {
            let rest = input.filter { !shown.contains($0.key) }
            if !rest.isEmpty { result.raw = Self.readable(rest) }
        } else if let detail = item.detail, !detail.isEmpty, detail != result.command, detail != "null" {
            result.raw = Self.capped(detail)
        }
        return result
    }

    /// Codex's request bookkeeping, which says nothing about what runs.
    static let requestMetadata = ["threadId", "turnId", "itemId", "callId", "approvalId", "availableDecisions"]
    /// The most text one argument shows; past it a marker says how much is left out.
    static let textLimit = 64 * 1024

    /// `text`, or its start with a marker saying how much is not shown.
    static func capped(_ text: String, limit: Int = textLimit) -> String {
        guard text.count > limit else { return text }
        let omitted = text.count - limit
        return String(text.prefix(limit)) + "\n⟨truncated: \(omitted.formatted()) more characters not shown⟩"
    }

    /// Arguments as `key: value` lines, keys sorted; nested values as indented JSON.
    static func readable(_ fields: [String: Any]) -> String {
        let lines = fields.keys.sorted().map { key -> String in
            let value = fields[key]
            let text: String
            if let string = value as? String { text = string }
            else if let value, JSONSerialization.isValidJSONObject(value),
                    let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
                    let json = String(data: data, encoding: .utf8) { text = json }
            else if value is NSNull { text = "null" }
            else if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { text = number.boolValue ? "true" : "false" }
            else { text = value.map { String(describing: $0) } ?? "" }
            return key + ": " + text
        }
        return capped(lines.joined(separator: "\n"), limit: textLimit * 4)
    }

    /// The diff an edit tool's input describes: Claude's Edit, MultiEdit and Write.
    static func edit(_ input: [String: Any]) -> AgentToolActivity.FileChange? { editPreview(input)?.change }

    /// The edit's diff and, when it is too long to show whole, what it leaves out.
    static func editPreview(_ input: [String: Any]) -> (change: AgentToolActivity.FileChange, omitted: String)? {
        guard let path = input["file_path"] as? String ?? input["path"] as? String, !path.isEmpty else { return nil }
        let lineLimit = 2000, editLimit = 64
        var omittedLines = 0
        func lines(_ text: String, _ marker: String) -> [String] {
            let all = UnifiedDiff.lines(text)
            omittedLines += max(0, all.count - lineLimit)
            return all.prefix(lineLimit).map { marker + $0 }
        }
        func note(edits: Int = 0) -> String {
            var parts: [String] = []
            if omittedLines > 0 { parts.append("\(omittedLines.formatted()) more \(omittedLines == 1 ? "line" : "lines")") }
            if edits > 0 { parts.append("\(edits.formatted()) more \(edits == 1 ? "edit" : "edits")") }
            return parts.isEmpty ? "" : parts.joined(separator: " and ") + " of this change are not in the preview below."
        }
        if let old = input["old_string"] as? String, let new = input["new_string"] as? String {
            let diff = (lines(old, "-") + lines(new, "+")).joined(separator: "\n")
            return (.init(path: path, diff: diff, kind: "update"), note())
        }
        if let edits = input["edits"] as? [[String: Any]] {
            let diff = edits.prefix(editLimit).flatMap { edit -> [String] in
                lines(edit["old_string"] as? String ?? "", "-") + lines(edit["new_string"] as? String ?? "", "+")
            }
            return diff.isEmpty ? nil : (.init(path: path, diff: diff.joined(separator: "\n"), kind: "update"), note(edits: max(0, edits.count - editLimit)))
        }
        if let content = input["content"] as? String {
            let diff = lines(content, "+").joined(separator: "\n")
            return (.init(path: path, diff: diff, kind: "add"), note())
        }
        return nil
    }

    /// A request's text that is only a tool's name, such as `Bash` or `mcp__github__create_issue`.
    static func isToolName(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 64 && text.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || "_-.:".unicodeScalars.contains($0) }
            && text.first?.isLetter == true
    }

    private static func object(_ json: String) -> [String: Any]? {
        guard json.utf8.count <= 512 * 1024, let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func shellQuoted(_ argument: String) -> String {
        guard !argument.isEmpty, argument.unicodeScalars.contains(where: { !CharacterSet.alphanumerics.contains($0) && !"-_./=:,+@%".unicodeScalars.contains($0) })
        else { return argument.isEmpty ? "''" : argument }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.message == rhs.message && lhs.tool == rhs.tool && lhs.command == rhs.command && lhs.rows == rhs.rows
            && lhs.fileChanges == rhs.fileChanges && lhs.raw == rhs.raw
    }
}

/// Host names that may pass for others: a label that mixes plain Latin letters with others,
/// such as `exаmple.com` with a Cyrillic `а`; a label wholly of letters that pass for Latin
/// ones, such as Cyrillic `аррӏе` for `apple`; and any label with letters beyond ASCII beside
/// a plain ASCII name, in the same host or the same text, where it is most likely meant to
/// pass for one. A name wholly in another script, such as `пример.рф`, with letters that
/// don't read as Latin, is a real name and isn't flagged.
enum AgentConfusables {
    /// Letters drawn like a Latin letter: Cyrillic, Greek, Armenian, IPA and fullwidth forms.
    static let lookalikes: Set<UInt32> = [
        // Cyrillic а в с е о р х у і ј ѕ ԁ ӏ һ ԛ ԝ and capitals
        0x430, 0x441, 0x435, 0x43E, 0x440, 0x445, 0x443, 0x456, 0x458, 0x455, 0x501, 0x4CF, 0x4BB, 0x51B, 0x51D,
        0x410, 0x412, 0x415, 0x41A, 0x41C, 0x41D, 0x41E, 0x420, 0x421, 0x422, 0x425, 0x406, 0x408, 0x405, 0x4C0,
        // Greek ο α ν ι κ ρ υ and capitals
        0x3BF, 0x3B1, 0x3BD, 0x3B9, 0x3BA, 0x3C1, 0x3C5,
        0x391, 0x392, 0x395, 0x396, 0x397, 0x399, 0x39A, 0x39C, 0x39D, 0x39F, 0x3A1, 0x3A4, 0x3A5, 0x3A7,
        // Armenian օ ս ց հ ո զ
        0x585, 0x57D, 0x581, 0x570, 0x578, 0x566,
        // IPA and Latin extensions ɑ ɡ ɩ ı ɪ ʏ
        0x251, 0x261, 0x269, 0x131, 0x26A, 0x28F,
    ]

    static func isLookalike(_ scalar: Unicode.Scalar) -> Bool {
        // Fullwidth Latin letters.
        lookalikes.contains(scalar.value) || (0xFF21...0xFF3A).contains(scalar.value) || (0xFF41...0xFF5A).contains(scalar.value)
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool { scalar.isASCII && scalar.properties.isAlphabetic }
    private static func isOtherLetter(_ scalar: Unicode.Scalar) -> Bool { !scalar.isASCII && scalar.properties.isAlphabetic }

    /// Whether a label is plain ASCII.
    private static func isASCII(_ label: Substring) -> Bool { label.unicodeScalars.allSatisfy(\.isASCII) }

    /// Whether `label` can pass for another on its own: plain Latin letters beside lookalikes
    /// or letters of another script, or nothing but lookalikes.
    static func isSuspicious(_ label: Substring) -> Bool {
        let letters = label.unicodeScalars.filter { $0.properties.isAlphabetic }
        guard letters.contains(where: isOtherLetter) else { return false }
        if letters.contains(where: isASCIILetter) {
            // Accented Latin beside plain Latin, as in `café`, reads as itself.
            return letters.contains { isOtherLetter($0) && (isLookalike($0) || !isLatin($0)) }
        }
        return letters.allSatisfy(isLookalike)
    }

    /// Latin letters beyond ASCII that don't pass for a plain one by themselves.
    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0xC0...0x24F, 0x1E00...0x1EFF: !isLookalike(scalar)
        default: false
        }
    }

    /// Host-like runs: letters, digits and hyphens joined by dots, with at least one dot,
    /// such as the host of a URL or a bare domain in a command.
    private static let hostPattern = try? NSRegularExpression(pattern: #"[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+"#)

    /// The host-like runs in `text`, with their ranges.
    private static func hosts(_ text: String) -> [Range<String.Index>] {
        guard let hostPattern, !text.unicodeScalars.allSatisfy(\.isASCII) else { return [] }
        return hostPattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range, in: text) }
    }

    /// The labels of `host` that may pass for others, given whether `text` names an ASCII host.
    private static func suspiciousLabels(_ host: Substring, besideASCIIHost: Bool) -> [Substring] {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        let beside = besideASCIIHost || labels.contains { isASCII($0) && $0.unicodeScalars.contains(where: isASCIILetter) }
        return labels.filter { label in
            isSuspicious(label) || (beside && label.unicodeScalars.contains(where: isOtherLetter))
        }
    }

    /// Whether `text` names a host in plain ASCII letters.
    private static func namesASCIIHost(_ text: String, among spans: [Range<String.Index>]) -> Bool {
        spans.contains { span in
            let labels = text[span].split(separator: ".")
            return labels.allSatisfy(isASCII) && labels.last?.unicodeScalars.allSatisfy(isASCIILetter) == true
        }
    }

    /// The hosts in `text` that may pass for others, in order, each once.
    static func suspiciousHosts(_ text: String) -> [String] {
        let spans = hosts(text), ascii = namesASCIIHost(text, among: spans)
        var found: [String] = []
        for span in spans where !suspiciousLabels(text[span], besideASCIIHost: ascii).isEmpty {
            let host = String(text[span])
            if !found.contains(host) { found.append(host) }
        }
        return found
    }

    /// The ranges, in `text`'s UTF-16, of the letters beyond ASCII in labels that may pass
    /// for others, to mark.
    static func markedRanges(_ text: String) -> [NSRange] {
        let spans = hosts(text), ascii = namesASCIIHost(text, among: spans)
        var ranges: [NSRange] = []
        for span in spans {
            for label in suspiciousLabels(text[span], besideASCIIHost: ascii) {
                for index in label.indices where label[index].unicodeScalars.contains(where: isOtherLetter) {
                    ranges.append(NSRange(index..<label.index(after: index), in: text))
                }
            }
        }
        return ranges
    }

    /// `text` with the lookalike letters of mixed hosts tinted in `flag`.
    static func mark(_ text: NSAttributedString, flag: NSColor) -> NSAttributedString {
        let ranges = markedRanges(text.string)
        guard !ranges.isEmpty else { return text }
        let marked = NSMutableAttributedString(attributedString: text)
        for range in ranges {
            marked.addAttributes([.foregroundColor: flag, .backgroundColor: flag.withAlphaComponent(0.14),
                                  .underlineStyle: NSUnderlineStyle.single.rawValue, .underlineColor: flag], range: range)
        }
        return marked
    }
}

/// Characters a screen wouldn't draw, or that reorder what it draws: controls, zero-width
/// and bidirectional formatting characters. A command about to run shows them by name, so
/// what the reader approves is what runs.
enum AgentHiddenCharacters {
    private static let names: [UInt32: String] = [
        0x200B: "ZWSP", 0x200C: "ZWNJ", 0x200D: "ZWJ", 0x200E: "LRM", 0x200F: "RLM", 0x2060: "WJ", 0xFEFF: "BOM",
        0x202A: "LRE", 0x202B: "RLE", 0x202C: "PDF", 0x202D: "LRO", 0x202E: "RLO",
        0x2066: "LRI", 0x2067: "RLI", 0x2068: "FSI", 0x2069: "PDI", 0x061C: "ALM", 0x00AD: "SHY",
        0x1B: "ESC", 0x7F: "DEL", 0x0D: "CR", 0x08: "BS",
    ]

    /// The visible name of `scalar`, or nil when it draws as itself.
    static func name(_ scalar: Unicode.Scalar) -> String? {
        if scalar == "\n" || scalar == "\t" { return nil }
        if let name = names[scalar.value] { return name }
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate:
            return String(format: "U+%04X", scalar.value)
        default:
            return nil
        }
    }

    static func contains(_ text: String) -> Bool { text.unicodeScalars.contains { name($0) != nil } }

    /// Whether a diff holds hidden characters, where a line's own `\r\n` ending is not one.
    static func containsInDiff(_ diff: String) -> Bool { contains(diff.replacingOccurrences(of: "\r\n", with: "\n")) }

    /// `text` with each hidden character spelled `⟨NAME⟩`, for text drawn without attributes.
    static func visible(_ text: String) -> String {
        guard contains(text) else { return text }
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let name = name(scalar) { result.append(contentsOf: ("⟨" + name + "⟩").unicodeScalars) } else { result.append(scalar) }
        }
        return String(result)
    }

    /// A diff with hidden characters spelled out, keeping its `\r\n` line endings.
    static func visibleInDiff(_ diff: String) -> String {
        guard containsInDiff(diff) else { return diff }
        return diff.components(separatedBy: "\n").map { line in
            line.hasSuffix("\r") ? visible(String(line.dropLast())) + "\r" : visible(line)
        }.joined(separator: "\n")
    }

    /// `text` with each hidden character replaced by `⟨NAME⟩` in `flag`, on a tint, so it
    /// can't hide or reorder what surrounds it.
    static func reveal(_ text: String, attributes: [NSAttributedString.Key: Any], flag: NSColor) -> NSAttributedString {
        let result = NSMutableAttributedString()
        var plain = String.UnicodeScalarView()
        func flush() {
            guard !plain.isEmpty else { return }
            result.append(NSAttributedString(string: String(plain), attributes: attributes))
            plain = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            guard let name = name(scalar) else { plain.append(scalar); continue }
            flush()
            var marked = attributes
            marked[.foregroundColor] = flag
            marked[.backgroundColor] = flag.withAlphaComponent(0.14)
            result.append(NSAttributedString(string: "⟨" + name + "⟩", attributes: marked))
        }
        flush()
        return result
    }
}

/// The body of a pending approval card between its message and its buttons: a warning
/// about hidden characters, the command in a code box, labeled rows and the edit's diff.
@MainActor
final class AgentApprovalDetailsView: NSView {
    override var isFlipped: Bool { true }
    private let warning = AgentRichTextView(frame: .zero)
    private let commandBox = ThemedBackground(color: { $0.fg(alpha: 0.05) })
    private let commandScroll = AgentPassThroughScrollView(frame: .zero)
    private let command = AgentRichTextView(frame: .zero)
    private let rows = AgentRichTextView(frame: .zero)
    let fileHeaders = AgentApprovalFileHeaders()
    private let diffFrame = NSView()
    private let diffScroll = AgentPassThroughScrollView(frame: .zero)
    /// Fades the diff's right edge while its lines run past it.
    private lazy var diffFade = AgentHorizontalFadeView(scroll: diffScroll)
    private let diff = DiffRowsView()
    private let raw = AgentRichTextView(frame: .zero)
    private let rawScroll = AgentPassThroughScrollView(frame: .zero)
    private(set) var presentation = AgentApprovalPresentation()
    private var theme = AgentTheme.shared
    private var hasNumbers = false
    static let commandLimit: CGFloat = 168
    static let diffLimit: CGFloat = 220
    static let rawLimit: CGFloat = 200
    /// Where a labeled row's value starts.
    static let labelColumn: CGFloat = 68
    /// How far a capped box fades out at its bottom, so it reads as cut off.
    static let fadeHeight: CGFloat = 28

    /// A box that may be taller than the card shows by default.
    enum Section: CaseIterable { case command, diff, raw }
    /// Boxes opened to their full height.
    private(set) var expanded = Set<Section>()
    /// Boxes holding more than their capped height shows.
    private(set) var overflowing = Set<Section>()
    private var flashed = Set<Section>()
    private var lineCounts: [Section: Int] = [:]
    private let showAll: [Section: PillButton] = Dictionary(uniqueKeysWithValues: Section.allCases.map { ($0, PillButton("", style: .plain)) })
    /// Whether long rows, such as every location a request affects, show in full.
    private(set) var rowsExpanded = false
    /// Opens or folds the long rows; hidden when none is long.
    let showAllRows = PillButton("", style: .plain)
    /// Called when a box opens or closes, so the row can measure again.
    var onHeightChanged: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commandBox.cornerRadius = 8
        for scroll in [commandScroll, diffScroll, rawScroll] {
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.scrollerStyle = .overlay
            scroll.wantsLayer = true
            scroll.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(boxDidScroll(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        }
        diffScroll.hasHorizontalScroller = true
        diffScroll.layer?.cornerRadius = 8
        diffScroll.layer?.masksToBounds = true
        diffFrame.wantsLayer = true
        diffFrame.layer?.cornerRadius = 8
        diffFrame.layer?.borderWidth = 1
        commandScroll.documentView = command
        diffScroll.documentView = diff
        rawScroll.documentView = raw
        diff.font = AppFont.mono(11.5)
        diff.bottomInset = 6
        diff.setAccessibilityElement(true)
        diff.setAccessibilityRole(.textArea)
        diff.setAccessibilityLabel("Proposed changes")
        command.setAccessibilityLabel("Command")
        rows.setAccessibilityLabel("Request details")
        raw.setAccessibilityLabel("Input")
        for view in [warning, commandBox, commandScroll, rows, fileHeaders, diffFrame, diffFade, rawScroll] as [NSView] { addSubview(view) }
        for section in Section.allCases {
            guard let button = showAll[section] else { continue }
            button.font = AppFont.footnote
            button.translatesAutoresizingMaskIntoConstraints = true
            button.isHidden = true
            button.onPress = { [weak self] in self?.toggle(section) }
            addSubview(button)
        }
        showAllRows.font = AppFont.footnote
        showAllRows.translatesAutoresizingMaskIntoConstraints = true
        showAllRows.isHidden = true
        showAllRows.onPress = { [weak self] in self?.toggleRows() }
        addSubview(showAllRows)
    }

    /// Opens long rows in full, or folds them again.
    func toggleRows() {
        rowsExpanded.toggle()
        rows.setContent(AgentConfusables.mark(Self.rowsText(presentation.rows, theme: theme, expanded: rowsExpanded), flag: theme.danger))
        updateShowAllTitles()
        needsLayout = true
        onHeightChanged?()
    }

    /// Whether a row folds part of its value.
    private var rowsFold: Bool { presentation.rows.contains { $0.folded != nil } }

    /// Opens a capped box to its full height, or caps it again.
    func toggle(_ section: Section) {
        if expanded.contains(section) { expanded.remove(section) } else { expanded.insert(section) }
        updateShowAllTitles()
        needsLayout = true
        onHeightChanged?()
    }

    /// The button that opens `section` in full, for tests.
    func showAllButton(_ section: Section) -> PillButton? { showAll[section] }

    private func scroll(_ section: Section) -> NSScrollView {
        switch section {
        case .command: commandScroll
        case .diff: diffScroll
        case .raw: rawScroll
        }
    }

    private func updateShowAllTitles() {
        for section in Section.allCases {
            guard let button = showAll[section] else { continue }
            let count = lineCounts[section] ?? 0
            let what = section == .command ? "command" : section == .diff ? "changes" : "input"
            button.title = expanded.contains(section) ? "Show less"
                : count > 1 ? "Show all \(count.formatted()) lines" : "Show the full \(what)"
            button.setAccessibilityLabel(expanded.contains(section) ? "Show less of the \(what)" : "Show the full \(what)"
                + (count > 1 ? ", \(count.formatted()) lines" : ""))
            button.setTitleColor(theme.accent)
        }
        let entries = presentation.rows.compactMap { $0.folded == nil ? nil : $0.value.components(separatedBy: "\n").count }.max() ?? 0
        showAllRows.title = rowsExpanded ? "Show less" : "Show all \(entries.formatted())"
        showAllRows.setAccessibilityLabel(rowsExpanded ? "Show fewer of what the request asks for"
            : "Show all \(entries.formatted()) things the request asks for")
        showAllRows.setTitleColor(theme.accent)
    }

    @objc private func boxDidScroll(_ notification: Notification) { updateFades() }

    /// Fades a capped box's bottom edge until it is scrolled to its end.
    private func updateFades() {
        for section in Section.allCases {
            let scroll = scroll(section)
            let clip = scroll.contentView
            let documentHeight = scroll.documentView?.frame.height ?? 0
            let atEnd = clip.bounds.maxY >= documentHeight - 1
            let fades = !scroll.isHidden && overflowing.contains(section) && !expanded.contains(section) && !atEnd
                && scroll.bounds.height > Self.fadeHeight * 2
            guard fades else { scroll.layer?.mask = nil; continue }
            let mask = (scroll.layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            mask.frame = scroll.bounds
            // A scroll view's layer is unflipped: the gradient's start is its bottom edge.
            mask.colors = [NSColor.black.withAlphaComponent(0.08).cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
            mask.locations = [0, NSNumber(value: Double(Self.fadeHeight / scroll.bounds.height)), 1]
            scroll.layer?.mask = mask
            CATransaction.commit()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var isEmpty: Bool {
        presentation.command == nil && presentation.rows.isEmpty && presentation.fileChanges.isEmpty && presentation.raw == nil
    }

    /// The text views, for selection colors and tests.
    var textViews: [AgentRichTextView] { [warning, command, rows, raw] }

    func update(_ presentation: AgentApprovalPresentation, theme: AgentTheme) {
        if presentation != self.presentation {
            expanded = []
            rowsExpanded = false
            flashed = []
            for section in Section.allCases { scroll(section).contentView.scroll(to: .zero) }
        }
        self.presentation = presentation
        self.theme = theme
        let flag = theme.danger
        let hosts = presentation.confusableHosts
        warning.isHidden = !presentation.hasHiddenCharacters && hosts.isEmpty
        var warnings: [String] = []
        if presentation.hasHiddenCharacters {
            warnings.append("Contains hidden or direction-changing characters, shown here as ⟨…⟩. Check before allowing.")
        }
        if !hosts.isEmpty {
            let named = hosts.prefix(3).map { "“\($0)”" }.joined(separator: ", ")
            let one = hosts.count == 1
            warnings.append("\(named) \(one ? "uses" : "use") letters that can pass for others (marked below), so \(one ? "it" : "they") may not be "
                + "the \(one ? "site it looks" : "sites they look") like. Check before allowing.")
        }
        let warningText = NSMutableAttributedString(string: warnings.joined(separator: "\n"),
            attributes: [.font: AppFont.system(12, weight: .medium), .foregroundColor: flag, .paragraphStyle: Self.paragraph(lineSpacing: 2)])
        warning.setContent(warningText)
        warning.setAccessibilityLabel("Warning")
        let mono: [NSAttributedString.Key: Any] = [.font: AgentFont.mono(12), .foregroundColor: theme.fg, .paragraphStyle: Self.paragraph(lineSpacing: 3)]
        commandBox.isHidden = presentation.command == nil
        commandScroll.isHidden = presentation.command == nil
        commandBox.theme = theme
        if let value = presentation.command {
            let text = NSMutableAttributedString(string: "$ ", attributes: mono.merging([.foregroundColor: theme.fgDim]) { $1 })
            let shown = AgentApprovalPresentation.capped(value)
            text.append(AgentHiddenCharacters.reveal(shown, attributes: mono, flag: flag))
            command.setContent(AgentConfusables.mark(text, flag: flag))
            lineCounts[.command] = shown.components(separatedBy: "\n").count
        } else { command.setContent(NSAttributedString()) }
        rows.isHidden = presentation.rows.isEmpty
        rows.setContent(AgentConfusables.mark(Self.rowsText(presentation.rows, theme: theme, expanded: rowsExpanded), flag: flag))
        // Hidden characters in a path or a line show by name, as in the command.
        let visibleChanges = presentation.fileChanges.map { change in
            AgentToolActivity.FileChange(path: AgentHiddenCharacters.visible(change.path),
                                         diff: change.diff.map(AgentHiddenCharacters.visibleInDiff), kind: change.kind)
        }
        let document = visibleChanges.isEmpty ? nil
            : AgentFileChangePanel.previewDocument(AgentToolActivity(category: .edit, fileChanges: visibleChanges))
        lineCounts[.diff] = document?.rows.count ?? 0
        diffScroll.isHidden = document == nil
        fileHeaders.isHidden = document == nil
        if diff.document != document {
            diff.document = document
            hasNumbers = document?.rows.contains { $0.oldLineNumber != nil || $0.newLineNumber != nil } == true
        }
        diff.theme = theme
        diff.themeDidChange()
        diff.setAccessibilityValue(document.map { AgentFileChangePanel.spokenDiff($0.diff) })
        // Every path written, each in its own header row, so none hides behind a count.
        fileHeaders.update(files: presentation.fileChanges.map { change in
            let counts = AgentFileChangePanel.previewDocument(AgentToolActivity(category: .edit, fileChanges: [change]))?.diff
            return .init(path: change.path, additions: counts?.additions ?? 0, deletions: counts?.deletions ?? 0)
        }, partial: document?.diff.truncated == true, theme: theme)
        rawScroll.isHidden = presentation.raw == nil
        raw.setContent(presentation.raw.map { AgentConfusables.mark(AgentHiddenCharacters.reveal($0, attributes: mono.merging([.foregroundColor: theme.fgMuted]) { $1 }, flag: flag), flag: flag) }
            ?? NSAttributedString())
        lineCounts[.raw] = presentation.raw?.components(separatedBy: "\n").count ?? 0
        for view in textViews { view.selectedTextAttributes = [.backgroundColor: theme.accent.withAlphaComponent(0.22)] }
        diffFrame.layer?.borderColor = theme.fg(alpha: 0.1).cgColor
        updateShowAllTitles()
        needsLayout = true
    }

    static func paragraph(lineSpacing: CGFloat, indent: CGFloat = 0) -> NSParagraphStyle {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byWordWrapping
        if indent > 0 {
            paragraph.headIndent = indent
            paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
            paragraph.defaultTabInterval = indent
        }
        paragraph.paragraphSpacing = 4
        return paragraph
    }

    /// `Label⇥value` rows with values hanging at one column, labels quiet.
    static func rowsText(_ rows: [AgentApprovalPresentation.Row], theme: AgentTheme, expanded: Bool = false) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let paragraph = paragraph(lineSpacing: 3, indent: labelColumn)
        // A value's later lines start under the column too.
        let continued = NSMutableParagraphStyle()
        continued.setParagraphStyle(paragraph)
        continued.firstLineHeadIndent = labelColumn
        for (index, row) in rows.enumerated() {
            if index > 0 { text.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph])) }
            text.append(NSAttributedString(string: row.label + "\t", attributes: [
                .font: AppFont.system(12, weight: .medium), .foregroundColor: theme.fgDim, .paragraphStyle: paragraph]))
            for (offset, line) in ((expanded ? nil : row.folded) ?? row.value).components(separatedBy: "\n").enumerated() {
                let style = offset == 0 ? paragraph : continued
                if offset > 0 { text.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: style])) }
                text.append(AgentHiddenCharacters.reveal(line, attributes: [
                    .font: AppFont.system(13), .foregroundColor: theme.fg, .paragraphStyle: style], flag: theme.danger))
            }
        }
        return text
    }

    private struct Frames {
        var warning = NSRect.zero, command = NSRect.zero, rows = NSRect.zero, path = NSRect.zero, diff = NSRect.zero, raw = NSRect.zero
        var showAll: [Section: NSRect] = [:]
        var showAllRows: NSRect?
        var overflowing = Set<Section>()
        var height: CGFloat = 0
    }

    static let showAllHeight: CGFloat = 20

    private func frames(width: CGFloat) -> Frames {
        var frames = Frames()
        var y: CGFloat = 0
        func next(_ height: CGFloat) -> NSRect {
            if y > 0 { y += 10 }
            let rect = NSRect(x: 0, y: y, width: width, height: height)
            y = rect.maxY
            return rect
        }
        // A box taller than its cap shows the cap, unless opened, with a button under it
        // saying how much there is: nothing about to run or be written hides in a scroll.
        func box(_ section: Section, natural: CGFloat, limit: CGFloat) -> NSRect {
            let overflows = natural > limit + 0.5
            let rect = next(overflows && !expanded.contains(section) ? limit : natural)
            if overflows {
                frames.overflowing.insert(section)
                frames.showAll[section] = NSRect(x: 0, y: y + 2, width: width, height: Self.showAllHeight)
                y += 2 + Self.showAllHeight
            }
            return rect
        }
        if !warning.isHidden { frames.warning = next(warning.height(for: width)) }
        if !commandScroll.isHidden {
            frames.command = box(.command, natural: command.height(for: max(1, width - 20)) + 16, limit: Self.commandLimit)
        }
        if !rows.isHidden {
            frames.rows = next(rows.height(for: width))
            if rowsFold {
                frames.showAllRows = NSRect(x: 0, y: y + 2, width: width, height: Self.showAllHeight)
                y += 2 + Self.showAllHeight
            }
        }
        if !diffScroll.isHidden {
            frames.path = next(fileHeaders.height(for: width))
            y -= 4
            diff.showsLineNumbers = hasNumbers && width >= AgentFileChangePanel.lineNumberWidth
            diff.fitWidth(max(1, width - 2))
            // A horizontal scroller, when lines are wider than the box, sits over its last row.
            let natural = diff.frame.height + (diff.frame.width > width - 2 + 0.5 ? 12 : 0)
            frames.diff = box(.diff, natural: natural, limit: Self.diffLimit)
        }
        if !rawScroll.isHidden { frames.raw = box(.raw, natural: raw.height(for: width), limit: Self.rawLimit) }
        frames.height = y
        return frames
    }

    func height(for width: CGFloat) -> CGFloat { isEmpty ? 0 : frames(width: max(1, width)).height }

    override func layout() {
        super.layout()
        let frames = frames(width: bounds.width)
        let newlyOverflowing = frames.overflowing.subtracting(overflowing)
        overflowing = frames.overflowing
        warning.frame = frames.warning
        commandBox.frame = frames.command
        commandScroll.frame = frames.command.height > 16 ? frames.command.insetBy(dx: 10, dy: 8) : .zero
        command.frame = NSRect(x: 0, y: 0, width: max(1, commandScroll.contentSize.width), height: command.height(for: max(1, commandScroll.contentSize.width)))
        rows.frame = frames.rows
        fileHeaders.frame = frames.path
        diffFrame.isHidden = diffScroll.isHidden
        diffFrame.frame = frames.diff
        diffFade.isHidden = diffScroll.isHidden
        diffFade.frame = frames.diff
        diffScroll.frame = diffFade.bounds
        diff.fitWidth(max(1, diffScroll.contentSize.width))
        diffFade.updateFade()
        rawScroll.frame = frames.raw
        raw.frame = NSRect(x: 0, y: 0, width: max(1, rawScroll.contentSize.width), height: raw.height(for: max(1, rawScroll.contentSize.width)))
        for section in Section.allCases {
            guard let button = showAll[section] else { continue }
            let rect = frames.showAll[section]
            button.isHidden = rect == nil || scroll(section).isHidden
            guard let rect else { continue }
            let size = button.fittingSize
            button.frame = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, size.width), height: rect.height)
        }
        showAllRows.isHidden = frames.showAllRows == nil
        if let rect = frames.showAllRows {
            showAllRows.frame = NSRect(x: rect.minX, y: rect.minY, width: min(rect.width, showAllRows.fittingSize.width), height: rect.height)
        }
        updateFades()
        // A capped box shows its scroller once, so its edge reads as one that scrolls.
        for section in newlyOverflowing where window != nil && !flashed.contains(section) {
            flashed.insert(section)
            scroll(section).flashScrollers()
        }
    }
}


/// The files an approval would change, one header row each: the path, shortened in the
/// middle so its name stays, and its added and removed lines. A hairline sets each row
/// off from the one above, so two paths never read as one.
@MainActor
final class AgentApprovalFileHeaders: NSView {
    struct File: Equatable {
        var path: String
        var additions: UInt64
        var deletions: UInt64
    }

    override var isFlipped: Bool { true }
    static let rowHeight: CGFloat = 24
    private var files: [File] = []
    private var partial = false
    private var theme = AgentTheme.shared
    private var pathLabels: [NSTextField] = []
    private var statLabels: [NSTextField] = []
    private let note = makeLabel("The agent sent only part of this change; the rest is not shown.", font: AppFont.small)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        note.lineBreakMode = .byWordWrapping
        note.maximumNumberOfLines = 0
        note.isHidden = true
        addSubview(note)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The path labels shown, for tests.
    var paths: [String] { pathLabels.prefix(files.count).map(\.stringValue) }

    func update(files: [File], partial: Bool, theme: AgentTheme) {
        self.files = files
        self.partial = partial
        self.theme = theme
        while pathLabels.count < files.count {
            let path = makeLabel("", font: AgentFont.mono(12)), stat = makeLabel("", font: AppFont.small)
            path.lineBreakMode = .byTruncatingMiddle
            path.isSelectable = true
            addSubview(path)
            addSubview(stat)
            pathLabels.append(path)
            statLabels.append(stat)
        }
        for (index, label) in pathLabels.enumerated() {
            let shown = index < files.count
            label.isHidden = !shown
            statLabels[index].isHidden = !shown
            guard shown else { continue }
            let file = files[index]
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingMiddle
            // Hidden characters in a path show by name, as in the command.
            label.attributedStringValue = AgentHiddenCharacters.reveal(file.path, attributes: [
                .font: AgentFont.mono(12), .foregroundColor: theme.fgMuted, .paragraphStyle: style], flag: theme.danger)
            label.toolTip = file.path
            statLabels[index].attributedStringValue = AgentChangedFilesRow.stat(file.additions, file.deletions, font: AppFont.small, theme: theme)
        }
        note.isHidden = !partial
        note.textColor = theme.danger
        needsLayout = true
        needsDisplay = true
    }

    private func noteHeight(for width: CGFloat) -> CGFloat {
        guard partial else { return 0 }
        let box = (note.stringValue as NSString).boundingRect(
            with: NSSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin], attributes: [.font: AppFont.small])
        return ceil(box.height) + 4
    }

    func height(for width: CGFloat) -> CGFloat {
        CGFloat(files.count) * Self.rowHeight + noteHeight(for: width)
    }

    override func layout() {
        super.layout()
        for index in files.indices where index < pathLabels.count {
            let y = CGFloat(index) * Self.rowHeight
            let stat = statLabels[index]
            let statWidth = ceil(stat.fittingSize.width)
            stat.frame = NSRect(x: bounds.width - statWidth, y: y + 4, width: statWidth, height: 16)
            let gap: CGFloat = statWidth > 0 ? 8 : 0
            pathLabels[index].frame = NSRect(x: 0, y: y + 4, width: max(1, bounds.width - statWidth - gap), height: 16)
        }
        note.frame = NSRect(x: 0, y: CGFloat(files.count) * Self.rowHeight, width: bounds.width, height: noteHeight(for: bounds.width))
    }

    override func draw(_ dirtyRect: NSRect) {
        theme.fg(alpha: 0.1).setFill()
        for index in 1..<max(1, files.count) {
            NSRect(x: 0, y: CGFloat(index) * Self.rowHeight, width: bounds.width, height: 1).fill()
        }
    }
}
