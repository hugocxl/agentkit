import AgentCore
import AppKit

/// A glass card floating over the conversation: the composer and the panels stacked above it.
/// The transcript scrolls behind it, blurred by the glass and dimmed by a theme fill.
@MainActor
final class AgentSurfaceCard: ThemedView {
    enum Role { case composer, panel }

    let role: Role
    let style: GlassView.Style
    private let glass: GlassView
    /// Sits above the glass: a layer's own background would draw beneath it.
    private let fill = NSView()

    init(_ role: Role) {
        self.role = role
        style = role == .composer ? .agentComposer : .agentPanel
        glass = GlassView(style: style)
        super.init(frame: .zero)
        fill.wantsLayer = true
        addSubview(glass)
        addSubview(fill)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer else { return }
        layer.cornerRadius = style.cornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
        layer.borderWidth = Metrics.border
        layer.borderColor = theme.fg(alpha: theme.palette.isLight ? 0.10 : 0.12).cgColor
        // Enough of the theme's composer color to keep text legible over a busy transcript,
        // while the conversation still reads through the glass; the composer and the
        // panels above it are one glass.
        fill.layer?.backgroundColor = theme.agentComposer.withAlphaComponent(theme.glassEnabled ? 0.3 : 0.82).cgColor
    }

    override func layout() {
        super.layout()
        glass.frame = bounds
        fill.frame = bounds
    }

    override func themeDidChange() {
        appearance = theme.nsAppearance
        glass.appearance = theme.nsAppearance
        needsDisplay = true
    }
}

/// The shared measures of the glass panels stacked above the agent composer, so the
/// notice, activity, task progress, agents and queue line up as one column.
enum AgentPanelMetrics {
    /// Between a card's edge and its rows.
    static let inset: CGFloat = 6
    static let rowHeight: CGFloat = 32
    /// A card of one row.
    static let compactHeight: CGFloat = rowHeight + inset * 2
    /// A row's hover fill, concentric with its card's corners.
    static var rowRadius: CGFloat { max(0, GlassView.Style.agentPanel.cornerRadius - inset) }
    static let iconSide: CGFloat = 16
    static let glyphSize: CGFloat = 15
    /// A row's leading icon and text, from the row's edge.
    static let iconX: CGFloat = 8
    static let textX: CGFloat = iconX + iconSide + 8
    /// Between a row's title, its detail and its trailing facts.
    static let textGap: CGFloat = 8
    /// Between stacked cards.
    static let gap: CGFloat = 8
    static var titleFont: NSFont { AppFont.body }
    static var detailFont: NSFont { AppFont.small }
    /// Running times and counts, in digits that keep their width as they tick.
    static var metaFont: NSFont { AppFont.digits(12) }
}

/// A glass card of one row above the composer, such as what the agent waits for or
/// its task list's progress: an icon, a title, a dimmer detail. The whole card presses.
@MainActor
final class AgentPanelLine: ThemedView {
    /// How the icon reads: the accent asks for the user, muted only informs.
    enum Tone { case accent, muted }
    var onPress: (() -> Void)?
    private let card = AgentSurfaceCard(.panel)
    private let highlight = NSView()
    private let icon = NoticeIcon()
    private let title = makeLabel("", font: AgentPanelMetrics.titleFont)
    private let detail = makeLabel("", font: AgentPanelMetrics.detailFont)
    private var tone = Tone.muted
    private var hovered = false { didSet { if hovered != oldValue { applyColors() } } }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init(accessibilityLabel: String) {
        super.init(frame: .zero)
        isHidden = true
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = AgentPanelMetrics.rowRadius
        highlight.layer?.cornerCurve = .continuous
        icon.glyphSize = AgentPanelMetrics.glyphSize
        title.lineBreakMode = .byTruncatingTail
        detail.lineBreakMode = .byTruncatingTail
        addSubview(card)
        for view in [highlight, icon, title, detail] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            card.addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(accessibilityLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Shows `title` and `detail`; nil hides the card.
    func show(_ title: String?, detail: String? = nil, icon: Notice.Icon, tone: Tone) {
        isHidden = title == nil
        guard let title else { return }
        let detail = detail ?? ""
        guard self.title.stringValue != title || self.detail.stringValue != detail || self.icon.icon != icon || self.tone != tone else { return }
        self.title.stringValue = title
        self.detail.stringValue = detail
        self.icon.icon = icon
        self.tone = tone
        toolTip = detail.isEmpty ? title : title + " · " + detail
        setAccessibilityValue(toolTip)
        applyColors()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        card.frame = bounds
        let metrics = AgentPanelMetrics.self
        let row = bounds.insetBy(dx: metrics.inset, dy: metrics.inset)
        highlight.frame = row
        icon.frame = NSRect(x: row.minX + metrics.iconX, y: floor(row.midY - metrics.iconSide / 2),
                            width: metrics.iconSide, height: metrics.iconSide)
        let x = row.minX + metrics.textX
        let right = row.maxX - metrics.iconX
        let titleHeight = ceil(title.intrinsicContentSize.height)
        // The title keeps its whole width first; the detail takes what's left.
        let titleWidth = min(title.singleLineWidth, max(0, right - x))
        title.frame = NSRect(x: x, y: floor(row.midY - titleHeight / 2), width: titleWidth, height: titleHeight)
        let detailX = x + titleWidth + metrics.textGap
        let detailHeight = ceil(detail.intrinsicContentSize.height)
        detail.isHidden = detail.stringValue.isEmpty || right - detailX < 24
        detail.frame = NSRect(x: detailX, y: floor(row.midY - detailHeight / 2), width: max(0, right - detailX), height: detailHeight)
    }

    private func applyColors() {
        icon.color = tone == .accent ? theme.accent : theme.fgDim
        title.textColor = theme.fg
        detail.textColor = theme.fgDim
        highlight.layer?.backgroundColor = hovered ? theme.fg(alpha: 0.05).cgColor : nil
    }

    override func themeDidChange() {
        appearance = theme.nsAppearance
        card.theme = theme
        icon.theme = theme
        applyColors()
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onPress else { return false }
        onPress()
        return true
    }
}

extension AgentChatSnapshot {
    /// Prompts the server will send on its own. One that needs review waits for the user,
    /// so it keeps nothing busy.
    var hasActiveQueue: Bool {
        queuePaused != true && queuedPrompts?.contains { $0.state == .queued || $0.state == .delivering } == true
    }
}

/// Prompts sent while the agent works, waiting above the composer until their turn.
@MainActor
final class AgentQueueView: ThemedView {
    var onEdit: ((AgentQueuedPrompt) -> Void)?
    var onRemove: ((AgentQueuedPrompt) -> Void)?
    var onDeliver: ((AgentQueuedPrompt) -> Void)?
    var onMove: ((AgentQueuedPrompt, String) -> Void)?
    var onResume: (() -> Void)?
    /// Prompts with an edit the backend hasn't saved; their editor brings it back.
    var unsavedEdits: Set<String> = []
    private static let inset = AgentPanelMetrics.inset
    private static let headerHeight = AgentPanelMetrics.rowHeight
    private static let rowHeight = AgentPanelMetrics.rowHeight
    private static let visibleRows = 4
    private let card = AgentSurfaceCard(.panel)
    /// The paused queue's header: a pause mark in the rows' icon column, then why.
    private let pauseIcon = NSImageView()
    private let title = makeLabel("", font: AgentPanelMetrics.detailFont)
    private let resume = PillButton("Resume", style: .plain)
    private let scroll = NSScrollView()
    private let rows = AgentFlippedView()
    private var prompts: [AgentQueuedPrompt] = []
    private var paused = false
    private var enabled = true
    private var signature = ""
    private var rowViews: [String: AgentQueueRow] = [:]
    private(set) var preferredHeight: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = rows
        resume.onPress = { [weak self] in self?.onResume?() }
        addSubview(card)
        for view in [pauseIcon, title, resume, scroll] as [NSView] {
            card.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = true
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var headerHeight: CGFloat { paused ? Self.headerHeight : 0 }

    func update(_ queued: [AgentQueuedPrompt], paused: Bool, enabled: Bool) {
        // A prompt being delivered already shows in the conversation; listing it here
        // too would flash this card over the composer on every send.
        let prompts = queued.filter { $0.state != .delivering }
        // Resume only means something while a prompt waits to be sent.
        let paused = paused && prompts.contains { $0.state == .queued }
        let signature = prompts.map { "\($0.id):\($0.revision):\($0.state)" }.joined(separator: ",") + "|\(paused)|\(enabled)"
        guard self.signature != signature else { return }
        self.signature = signature
        self.prompts = prompts
        self.paused = paused
        self.enabled = enabled
        isHidden = prompts.isEmpty
        let visible = CGFloat(min(prompts.count, Self.visibleRows))
        preferredHeight = prompts.isEmpty ? 0 : headerHeight + visible * Self.rowHeight + Self.inset * 2
        // Short enough for an inspector column; the rest is a hover away.
        title.stringValue = "Queue paused"
        title.toolTip = "Queued messages wait until you resume them."
        resume.toolTip = "Send the queued messages, in order, once the agent is free"
        title.isHidden = !paused
        pauseIcon.isHidden = !paused
        resume.isHidden = !paused
        resume.isEnabled = enabled
        rebuildRows()
        applyColors()
        needsLayout = true
    }

    private func rebuildRows() {
        let ids = Set(prompts.map(\.id))
        for id in Array(rowViews.keys) where !ids.contains(id) {
            rowViews.removeValue(forKey: id)?.removeFromSuperview()
        }
        for (offset, prompt) in prompts.enumerated() {
            let row = rowViews[prompt.id] ?? AgentQueueRow()
            rowViews[prompt.id] = row
            if row.superview == nil { rows.addSubview(row) }
            if row.actions.isEmpty {
                row.actions = [(.pencil, "Edit queued prompt"), (.chevronUp, "Move earlier in queue"),
                               (.arrowUp, "Send now"), (.trash, "Remove queued prompt")].map { icon, title in
                    let button = AgentIconButton(icon: icon, label: title, iconSize: 13)
                    button.onFocusChange = { [weak row] focused in row?.actionFocused = focused }
                    return button
                }
            }
            let files = prompt.attachments.count
            let attachmentText = files == 0 ? "" : files == 1 ? "1 attachment" : "\(files) attachments"
            row.text.stringValue = prompt.text.isEmpty ? attachmentText : prompt.text.replacingOccurrences(of: "\n", with: " ")
            row.text.toolTip = prompt.error ?? prompt.text
            row.detail.stringValue = prompt.text.isEmpty ? "" : attachmentText
            row.needsReview = prompt.state == .uncertain || prompt.state == .failed
            row.status.stringValue = row.needsReview ? "Needs review" : ""
            row.status.toolTip = prompt.error
            row.status.setAccessibilityHelp(prompt.error)
            let earlier = prompt.state == .queued ? prompts.prefix(offset).last(where: { $0.state == .queued }) : nil
            for button in row.actions { button.isEnabled = enabled }
            row.actions[0].onPress = { [weak self] in self?.onEdit?(prompt) }
            row.offered = [true, earlier != nil, true, true]
            row.actions[1].onPress = { [weak self] in if let earlier { self?.onMove?(prompt, earlier.id) } }
            row.actions[2].onPress = { [weak self] in self?.onDeliver?(prompt) }
            let deliveryLabel = row.needsReview ? "Review and retry delivery" : "Send now"
            row.actions[2].toolTip = deliveryLabel
            row.actions[2].setAccessibilityLabel(deliveryLabel)
            row.actions[3].onPress = { [weak self] in self?.onRemove?(prompt) }
            row.apply(theme)
        }
    }

    override func layout() {
        super.layout()
        card.frame = bounds
        let inset = Self.inset
        let metrics = AgentPanelMetrics.self
        let headerMid = inset + Self.headerHeight / 2
        let resumeWidth = resume.isHidden ? 0 : ceil(resume.fittingSize.width)
        resume.frame = NSRect(x: bounds.width - inset - 4 - resumeWidth, y: floor(headerMid - 12), width: resumeWidth, height: 24)
        pauseIcon.frame = NSRect(x: inset + metrics.iconX, y: floor(headerMid - metrics.iconSide / 2), width: metrics.iconSide, height: metrics.iconSide)
        let titleX = inset + metrics.textX
        let titleHeight = ceil(title.intrinsicContentSize.height)
        title.frame = NSRect(x: titleX, y: floor(headerMid - titleHeight / 2),
                             width: max(0, resume.frame.minX - metrics.textGap - titleX), height: titleHeight)
        let top = inset + headerHeight
        scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top - inset))
        let width = max(1, scroll.contentSize.width)
        for (index, prompt) in prompts.enumerated() {
            guard let row = rowViews[prompt.id] else { continue }
            row.frame = NSRect(x: inset, y: CGFloat(index) * Self.rowHeight, width: width - inset * 2, height: Self.rowHeight)
        }
        rows.frame = NSRect(x: 0, y: 0, width: width, height: CGFloat(rows.subviews.count) * Self.rowHeight)
    }

    private func applyColors() {
        title.textColor = theme.fgMuted
        pauseIcon.image = AppIcon.pauseCircle.image(size: AgentPanelMetrics.glyphSize, color: theme.warning)
        resume.setTitleColor(theme.fg)
        for case let row as AgentQueueRow in rows.subviews { row.apply(theme) }
    }

    override func themeDidChange() {
        appearance = theme.nsAppearance
        card.theme = theme
        applyColors()
    }
}

/// One queued prompt, styled like the conversation's text. Its actions appear on hover,
/// and stay visible while it needs review.
@MainActor
private final class AgentQueueRow: NSView {
    let icon = NSImageView()
    let text = makeLabel("", font: AgentPanelMetrics.titleFont)
    let detail = makeLabel("", font: AgentPanelMetrics.detailFont)
    let status = makeLabel("", font: AgentPanelMetrics.detailFont)
    /// Says "Needs review" as a mark when the row is too narrow for the words.
    private let statusIcon = NSImageView()
    /// Holds the actions as a menu when the row is too narrow for four buttons and a
    /// readable prompt; the prompt's text gets the room.
    private let more = AgentIconButton(icon: .ellipsis, label: "Queued prompt actions", iconSize: 13)
    /// Below this the prompt's text would truncate to a word or two beside full controls.
    static let readableText: CGFloat = 150
    var needsReview = false
    /// Which actions apply to this prompt now, in `actions` order: Move earlier only
    /// when a queued prompt is ahead of it.
    var offered: [Bool] = [] { didSet { if offered != oldValue { needsLayout = true } } }
    private var offeredActions: [AgentIconButton] {
        actions.enumerated().filter { offered.indices.contains($0.offset) ? offered[$0.offset] : true }.map(\.element)
    }
    var actionFocused = false { didSet { updateHover() } }
    var actions: [AgentIconButton] = [] {
        didSet {
            oldValue.forEach { $0.removeFromSuperview() }
            actions.forEach { addSubview($0); $0.translatesAutoresizingMaskIntoConstraints = true }
            // More follows the actions it holds, in the view and keyboard order.
            addSubview(more)
            updateHover()
        }
    }
    private var theme: AgentTheme = .shared
    private var hovered = false { didSet { if hovered != oldValue { updateHover() } } }
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = AgentPanelMetrics.rowRadius
        layer?.cornerCurve = .continuous
        text.lineBreakMode = .byTruncatingTail
        statusIcon.setAccessibilityElement(true)
        statusIcon.setAccessibilityRole(.staticText)
        statusIcon.setAccessibilityLabel("Needs review")
        more.onPress = { [weak self] in self?.showActionsMenu() }
        more.onFocusChange = { [weak self] focused in self?.actionFocused = focused }
        more.translatesAutoresizingMaskIntoConstraints = true
        for view in [icon, text, detail, status, statusIcon] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
    }

    /// The row's actions as a menu under More, each as its button names it.
    private func showActionsMenu() {
        let menu = NSMenu()
        for button in offeredActions {
            let item = ClosureMenuItem(button.accessibilityLabel() ?? button.title, enabled: button.isEnabled) { [weak button] in
                button?.onPress?()
            }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: more.bounds.maxY + 4), in: more)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private func updateHover() {
        // Hidden actions stay in the accessibility tree and keyboard loop; only their ink fades.
        actions.forEach { $0.alphaValue = showsActions ? 1 : 0 }
        more.alphaValue = showsActions ? 1 : 0
        needsLayout = true
        layer?.backgroundColor = hovered ? theme.fg(alpha: 0.05).cgColor : nil
    }

    private var showsActions: Bool { hovered || needsReview || actionFocused }

    func apply(_ theme: AgentTheme) {
        self.theme = theme
        icon.image = AppIcon.history.image(size: AgentPanelMetrics.glyphSize, color: theme.fgDim)
        text.textColor = theme.fg
        detail.textColor = theme.fgDim
        status.textColor = needsReview ? theme.warning : theme.fgMuted
        statusIcon.image = AppIcon.triangleAlert.image(size: 13, color: theme.warning)
        statusIcon.toolTip = status.toolTip ?? "Needs review"
        actions.forEach { $0.chatTheme = theme }
        more.chatTheme = theme
        updateHover()
    }

    override func layout() {
        super.layout()
        let button: CGFloat = 26
        let metrics = AgentPanelMetrics.self
        let offered = offeredActions
        let labels = [status, detail].filter { !$0.stringValue.isEmpty }
        // The full row: every action as a button and the state in words. When that leaves
        // the prompt less than a readable width, the actions fold into More, the state
        // becomes a mark and the attachment count goes to the tooltip.
        let fullWidth = CGFloat(offered.count) * button + 6 + labels.reduce(0) { $0 + $1.singleLineWidth + metrics.textGap }
        let compact = bounds.width - metrics.textX - fullWidth < Self.readableText
        let y = floor((bounds.height - button) / 2)
        var right = bounds.width - 3
        if compact {
            right -= button
            more.frame = NSRect(x: right, y: y, width: button, height: button)
            for view in offered { view.frame = .zero }
        } else {
            for view in offered.reversed() {
                right -= button
                view.frame = NSRect(x: right, y: y, width: button, height: button)
            }
        }
        more.isHidden = !compact
        for view in actions { view.isHidden = compact || !offered.contains(view) }
        // Hidden actions give their room back to the prompt's text.
        right = showsActions ? right - 6 : bounds.width - 10
        statusIcon.isHidden = !(compact && needsReview)
        if !statusIcon.isHidden {
            right -= 16
            statusIcon.frame = NSRect(x: right, y: floor((bounds.height - 16) / 2), width: 16, height: 16)
            right -= metrics.textGap
        }
        for label in labels where !compact {
            let width = label.singleLineWidth
            let height = ceil(label.intrinsicContentSize.height)
            right -= width
            label.frame = NSRect(x: right, y: floor((bounds.height - height) / 2), width: width, height: height)
            right -= metrics.textGap
        }
        status.isHidden = status.stringValue.isEmpty || compact
        detail.isHidden = detail.stringValue.isEmpty || compact
        icon.frame = NSRect(x: metrics.iconX, y: floor((bounds.height - metrics.iconSide) / 2), width: metrics.iconSide, height: metrics.iconSide)
        let textHeight = ceil(text.intrinsicContentSize.height)
        text.frame = NSRect(x: metrics.textX, y: floor((bounds.height - textHeight) / 2), width: max(0, right - metrics.textX), height: textHeight)
    }
}
