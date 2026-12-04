import AgentCore
import AppKit

/// Nested blocks reuse the same interactive code/table renderer as root blocks.
@MainActor
final class AgentResponseContainer: AgentResponseSection {
    override var kind: Int { 3 }
    let response = AgentResponseView(frame: .zero)
    private let alertIcon = NSImageView()
    private let marker = makeLabel("", font: AgentFont.system(14))
    let disclosure = PillButton("", style: .plain)
    private var container: AgentResponsePart.Container?
    private var expanded = false
    private var leading: CGFloat = 16
    private var top: CGFloat = 0
    private var titleColor: NSColor = .labelColor
    private var border: NSColor = .separatorColor
    private var taskState: Int?
    private var taskIndent: CGFloat = 0
    private var bullet: String?
    private var orderedMarker: String?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        marker.translatesAutoresizingMaskIntoConstraints = true
        disclosure.translatesAutoresizingMaskIntoConstraints = true
        disclosure.alignment = .left
        disclosure.font = AgentFont.system(14, weight: .medium)
        addSubview(marker); addSubview(disclosure); addSubview(response); addSubview(alertIcon)
        response.onHeightChanged = { [weak self] in self?.changed() }
        disclosure.onPress = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.refreshDisclosure()
            self.changed()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    private func changed() { invalidateMeasurement(); onHeightChanged?() }
    /// True for a folded `<details>` block, whose content is hidden.
    var isCollapsed: Bool {
        guard case .details = container else { return false }
        return !expanded
    }

    func reveal() {
        guard isCollapsed else { return }
        expanded = true
        refreshDisclosure()
        changed()
    }

    /// Opens every folded `<details>` block that hides `view`, outermost first, up to
    /// `root`. True when one was opened.
    @discardableResult
    static func revealAncestors(of view: NSView, below root: NSView) -> Bool {
        var folded: [AgentResponseContainer] = []
        var ancestor = view.superview
        while let current = ancestor, current !== root {
            if let container = current as? AgentResponseContainer, container.isCollapsed { folded.append(container) }
            ancestor = current.superview
        }
        for container in folded.reversed() { container.reveal() }
        return !folded.isEmpty
    }
    override func update(_ part: AgentResponsePart, theme: AgentTheme, delegate: NSTextViewDelegate) {
        let next: AgentResponsePart.Container
        switch part {
        case .container(let kind, _), .nested(let kind, _): next = kind
        default: return
        }
        let wasDetails: Bool
        if case .details = container { wasDetails = true } else { wasDetails = false }
        container = next
        titleColor = theme.fg
        border = theme.border.withAlphaComponent(0.6)
        marker.textColor = AgentMarkdownPalette(theme: theme).body
        marker.isHidden = true
        taskState = nil
        bullet = nil
        orderedMarker = nil
        setAccessibilityLabel(nil)
        marker.font = AgentFont.system(compactProse ? 12 : 14)
        alertIcon.isHidden = true
        disclosure.isHidden = true
        response.isHidden = false
        top = 0
        switch next {
        case .quote: leading = AgentMarkdownLayout.units(14.8); border = AgentMarkdownPalette(theme: theme).quoteRule
        case .alert(let title):
            leading = 12; top = 28
            let icon: AppIcon
            switch title {
            case "Tip": border = theme.success; icon = .lightbulb
            case "Important": border = .systemPurple; icon = .commentText
            case "Warning": border = .systemOrange; icon = .triangleAlert
            case "Caution": border = theme.danger; icon = .octagonAlert
            default: border = .systemBlue; icon = .info
            }
            marker.stringValue = title; marker.textColor = border
            marker.font = AgentFont.system(14, weight: .medium)
            marker.isHidden = false; alertIcon.isHidden = false
            alertIcon.image = icon.image(size: 14, scale: AppIcon.inlineScale)
            alertIcon.contentTintColor = border
        case .list(let text, let depth, let indent, let structure):
            leading = indent ?? CGFloat(depth + 1) * 20
            marker.stringValue = text
            marker.isHidden = false
            if AgentListBullet.recognizes(text) {
                bullet = text
                marker.isHidden = true
            }
            if text.hasSuffix(".") {
                orderedMarker = text
                marker.isHidden = true
            }
            taskState = AgentTaskCheckbox.state(marker: text, dark: !theme.palette.isLight)
            if taskState != nil {
                taskIndent = leading - AgentListLayout.gutter(structure: structure, blocks: [], font: AgentFont.system(compactProse ? 12 : 14))
                leading = taskIndent + AgentTaskCheckbox.textInset(font: AgentFont.system(compactProse ? 12 : 14))
                marker.isHidden = true
                setAccessibilityLabel(text == "☑" ? "Completed task" : "Incomplete task")
            } else { setAccessibilityLabel(nil) }
        case .details(_, let initiallyOpen):
            if !wasDetails { expanded = initiallyOpen }
            leading = 24; top = 36
            disclosure.isHidden = false
        }
        switch part {
        case .container(_, let source): response.setContent(source, theme: theme)
        case .nested(_, let blocks): response.setPreparedContent(blocks, theme: theme)
        default: break
        }
        refreshDisclosure()
        disclosure.setTitleColor(theme.fg)
        needsDisplay = true
    }
    /// Renders the nested content again if it asked to, as after streaming ends; the
    /// section itself only re-applies when its part changes.
    func refreshContent(theme: AgentTheme) {
        switch part {
        case .container(_, let source)?: response.setContent(source, theme: theme)
        case .nested(_, let blocks)?: response.setPreparedContent(blocks, theme: theme)
        default: break
        }
    }

    private func refreshDisclosure() {
        guard case .details(let title, _) = container else { return }
        disclosure.title = title
        disclosure.image = (expanded ? AppIcon.chevronDown : .chevronRight).image(size: 12, scale: AppIcon.inlineScale)
        disclosure.imagePosition = .imageLeading
        disclosure.contentTintColor = titleColor
        disclosure.setTitleColor(titleColor)
        disclosure.setAccessibilityLabel((expanded ? "Collapse " : "Expand ") + title)
        response.isHidden = !expanded
    }
    override func height(for width: CGFloat) -> CGFloat {
        if response.isHidden { return top + 1 }
        return top + response.height(for: max(1, width - leading)) + (top > 0 ? 12 : 0)
    }
    private func firstText(in view: NSView) -> AgentRichTextView? {
        if let text = view as? AgentRichTextView, !text.string.isEmpty { return text }
        for child in view.subviews { if let text = firstText(in: child) { return text } }
        return nil
    }

    /// A quote or list item whose text starts right to left keeps its rule and marker on the
    /// right, the side its text starts from; alerts keep their left-to-right title row.
    private var mirrored: Bool {
        switch container {
        case .quote?, .list?: break
        default: return false
        }
        guard let storage = firstText(in: response)?.textStorage, storage.length > 0 else { return false }
        return AgentWritingDirection.isRightToLeft(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
    }

    override func layoutSection(width: CGFloat) {
        let mirrored = mirrored
        if case .alert = container {
            marker.frame = NSRect(x: leading + 20, y: 0, width: max(0, width - leading - 20), height: 22)
            alertIcon.frame = NSRect(x: leading, y: 3, width: 14, height: 14)
        } else {
            marker.frame = NSRect(x: mirrored ? min(width - 22, width - leading + 2) : max(0, leading - 24), y: 0, width: 22, height: 22)
            marker.alignment = mirrored ? .left : .natural
        }
        disclosure.frame = NSRect(x: 0, y: 3, width: width, height: 30)
        response.frame = NSRect(x: mirrored ? 0 : leading, y: top, width: max(1, width - leading), height: max(0, bounds.height - top - (top > 0 ? 12 : 0)))
        response.layoutSubtreeIfNeeded()
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let mirrored = mirrored
        /// `x` as drawn: mirrored across the section for right-to-left content.
        func edge(_ x: CGFloat, width: CGFloat) -> CGFloat { mirrored ? bounds.width - x - width : x }
        if bullet != nil || orderedMarker != nil {
            var baseline: CGFloat = compactProse ? 14 : 16
            if let text = firstText(in: response), let manager = text.layoutManager, manager.numberOfGlyphs > 0 {
                baseline = text.convert(NSPoint.zero, to: self).y + manager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).minY + manager.location(forGlyphAt: 0).y
            }
            if let bullet {
                var rect = AgentListBullet.rect(textX: leading, baseline: baseline, font: AgentFont.system(compactProse ? 12 : 14))
                rect.origin.x = edge(rect.minX, width: rect.width)
                AgentListBullet.draw(bullet, rect: rect, color: marker.textColor ?? .labelColor)
            }
            if let orderedMarker {
                let font = AgentFont.digits(compactProse ? 12 : 14)
                let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: marker.textColor ?? .labelColor]
                let width = ((orderedMarker + " ") as NSString).size(withAttributes: attributes).width
                let x = mirrored ? bounds.width - leading + (width - (orderedMarker as NSString).size(withAttributes: attributes).width) : leading - width
                (orderedMarker as NSString).draw(at: NSPoint(x: x, y: baseline - font.ascender), withAttributes: attributes)
            }
        }
        if let taskState {
            AgentTaskCheckbox.draw(state: taskState, in: NSRect(x: edge(taskIndent, width: AgentTaskCheckbox.size), y: AgentTaskCheckbox.top,
                width: AgentTaskCheckbox.size, height: AgentTaskCheckbox.size))
        }
        border.setFill()
        switch container {
        case .quote, .alert: NSRect(x: edge(0, width: 2), y: 0, width: 2, height: bounds.height).fill()
        case .details:
            NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
            NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        default: break
        }
    }
    override func captureState() -> AgentResponseState {
        var state = response.captureState()
        state.expanded = expanded
        return state
    }
    override func restoreState(_ state: AgentResponseState) {
        if let expanded = state.expanded { self.expanded = expanded }
        response.restoreState(state)
        refreshDisclosure()
        invalidateMeasurement()
    }
}
