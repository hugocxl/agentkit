import AgentCore
import AppKit
import UniformTypeIdentifiers

/// What a plan card can ask of the conversation. A nil writer means the
/// workspace is unavailable, which the card reports when Save is pressed.
@MainActor
struct AgentPlanCardServices {
    /// `(relativePath, contents, cwd)`; returns the path the project server confirmed.
    var writeProjectFile: ((String, String, String?) async throws -> String)?
    /// Asks where to save a download; nil when the person cancels.
    var chooseDownloadURL: (String) async -> URL? = { await AgentPlanCardServices.presentSavePanel(suggestedName: $0) }
    var pasteboard: NSPasteboard = .general
    var cwd: String?
    var now: () -> Date = { Date() }

    static func presentSavePanel(suggestedName: String) async -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard let window = NSApp.keyWindow else { return panel.runModal() == .OK ? panel.url : nil }
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }
}

/// Shared chrome of the transcript's typed cards: one item, an optional rounded card.
@MainActor
class AgentCardRow: AgentTimelineRow {
    private(set) var item: AgentChatItem?
    var cardFill: NSColor? { nil }
    var cardBorder: NSColor? { nil }

    static func make(_ kind: AgentTypedCardKind) -> AgentCardRow {
        switch kind {
        case .plan: AgentPlanCardRow()
        case .todo: AgentTodoCardRow()
        case .compaction: AgentCompactionRow()
        case .error: AgentErrorCardRow()
        case .notice: AgentNoticeRow()
        }
    }

    override func update(_ items: [AgentChatItem]) {
        guard let next = items.first, next != item else { return }
        item = next
        render()
    }

    /// Applies the current item and theme to the row's views.
    func render() {}

    override func themeDidChange() {
        render()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard cardFill != nil || cardBorder != nil else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        if let cardFill { cardFill.setFill(); path.fill() }
        if let cardBorder { cardBorder.setStroke(); path.lineWidth = 1; path.stroke() }
    }
}

/// A small rounded status label, such as a plan's "Active".
@MainActor
final class AgentStatusPill: NSView {
    var text = "" { didSet { if oldValue != text { needsDisplay = true } } }
    var color = NSColor.secondaryLabelColor { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    private var attributes: [NSAttributedString.Key: Any] { [.font: AppFont.footnoteMedium, .foregroundColor: color] }
    var naturalWidth: CGFloat { ceil((text as NSString).size(withAttributes: attributes).width) + 14 }

    override func draw(_ dirtyRect: NSRect) {
        color.withAlphaComponent(0.13).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityValue() -> Any? { text }
}

// MARK: Plan

/// A proposed plan: read-only Markdown with a status pill and Copy, Download and Save.
@MainActor
final class AgentPlanCardRow: AgentCardRow {
    var services = AgentPlanCardServices()
    private let icon: NSImageView
    private let title: NSTextField
    private let status = AgentStatusPill()
    private let body: AgentResponseView
    private let feedback: NSTextField
    let copyButton = PillButton("", style: .plain)
    let downloadButton = PillButton("", style: .plain)
    let saveButton = PillButton("", style: .plain)
    private var bodyHeight: CGFloat = 0
    /// A long plan shows this much until "Show full plan".
    static let collapsedHeight: CGFloat = 240
    /// The bottom of a folded plan that fades out.
    static let collapsedFade: CGFloat = 40
    private let expandPlan = PillButton("Show full plan", style: .plain)
    private let bodyFade = CAGradientLayer()
    private var planExpanded = false
    /// Whether the plan is long enough to fold: opening it must at least show half as much again.
    private(set) var folds = false
    var isFolded: Bool { folds && !planExpanded }
    private var copyReset: Task<Void, Never>?
    private(set) var feedbackText: String?
    private(set) var feedbackIsFailure = false
    private let padding: CGFloat = 14
    private let headerHeight: CGFloat = 40

    var planStatus: AgentPlanStatus { AgentPlanStatus(item?.workContext?.planStatus) }
    var isStreaming: Bool { item.map { !$0.isComplete || $0.workContext?.sourceStatus == "running" } ?? false }
    var markdown: String { AgentPlanExport.markdown(item?.detail ?? "") }
    override var findTextViews: [AgentRichTextView] { body.textViews }

    override init(frame frameRect: NSRect) {
        icon = NSImageView()
        title = makeLabel("Plan", font: AppFont.header)
        feedback = makeLabel("", font: AppFont.footnote)
        body = AgentResponseView(frame: .zero)
        super.init(frame: frameRect)
        for view in [icon, title, feedback, status] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        body.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        body.onOpenCitation = { [weak self] citation in self?.onOpenCitation?(citation) }
        body.onHeightChanged = { [weak self] in self?.onDisclosure?() }
        addSubview(body)
        feedback.isHidden = true
        feedback.lineBreakMode = .byTruncatingMiddle
        for (button, glyph, label) in [(copyButton, AppIcon.copy, "Copy plan as Markdown"),
                                       (downloadButton, .download, "Download plan"),
                                       (saveButton, .folderPlus, "Save plan to workspace")] {
            button.translatesAutoresizingMaskIntoConstraints = true
            button.image = glyph.image(size: 12, scale: AppIcon.inlineScale)
            button.imagePosition = .imageOnly
            button.toolTip = label
            button.setAccessibilityLabel(label)
            addSubview(button)
        }
        expandPlan.translatesAutoresizingMaskIntoConstraints = true
        expandPlan.font = AppFont.footnote
        expandPlan.isHidden = true
        expandPlan.onPress = { [weak self] in self?.togglePlan() }
        addSubview(expandPlan)
        copyButton.onPress = { [weak self] in self?.copyPlan() }
        downloadButton.onPress = { [weak self] in Task { await self?.downloadPlan() } }
        saveButton.onPress = { [weak self] in Task { await self?.savePlan() } }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var cardFill: NSColor? { theme.fg(alpha: 0.025) }
    override var cardBorder: NSColor? { theme.fg(alpha: 0.1) }

    override func render() {
        guard let item else { return }
        icon.image = AppIcon.fileText.image(size: 15, scale: AppIcon.inlineScale, theme: theme)
        title.textColor = theme.fg
        status.text = planStatus.title
        status.color = switch planStatus {
        case .proposed, .active: theme.accent
        case .completed: theme.diffAdd
        case .superseded: theme.fgDim
        }
        status.setAccessibilityLabel("Plan status")
        body.isStreaming = isStreaming
        body.setContent(item.detail ?? "", theme: theme)
        for button in [copyButton, downloadButton, saveButton] {
            button.contentTintColor = theme.fgDim
            button.isEnabled = !isStreaming
        }
        feedback.textColor = feedbackIsFailure ? theme.danger : theme.fgDim
        needsDisplay = true
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        bodyHeight = body.height(for: max(1, width - 2 * padding))
        // A plan still being written stays open; one that is long folds once it is done.
        folds = !isStreaming && bodyHeight > Self.collapsedHeight * 1.5
        expandPlan.isHidden = !folds
        expandPlan.title = planExpanded ? "Show less" : "Show full plan"
        expandPlan.setTitleColor(theme.fgDim)
        if isFolded { bodyHeight = Self.collapsedHeight }
        return headerHeight + bodyHeight + padding + (folds ? 26 : 0) + (feedback.isHidden ? 0 : 22)
    }

    func togglePlan() {
        planExpanded.toggle()
        onDisclosure?()
    }

    /// Find opens a folded plan to show a match.
    override func revealFindText(_ view: AgentRichTextView, range: NSRange) -> Bool {
        let opened = super.revealFindText(view, range: range)
        guard isFolded else { return opened }
        planExpanded = true
        onDisclosure?()
        return true
    }

    override func layoutRow(width: CGFloat) {
        icon.frame = NSRect(x: padding, y: 12, width: 16, height: 16)
        let titleWidth = ceil(title.intrinsicContentSize.width)
        title.frame = NSRect(x: padding + 24, y: 11, width: titleWidth, height: 18)
        status.frame = NSRect(x: title.frame.maxX + 8, y: 11, width: status.naturalWidth, height: 18)
        var x = width - 8
        for button in [saveButton, downloadButton, copyButton] {
            x -= 28
            button.frame = NSRect(x: x, y: 8, width: 28, height: 24)
        }
        body.frame = NSRect(x: padding, y: headerHeight, width: max(1, width - 2 * padding), height: bodyHeight)
        body.layoutSubtreeIfNeeded()
        body.wantsLayer = true
        body.layer?.masksToBounds = true
        if isFolded {
            bodyFade.frame = body.bounds
            bodyFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            bodyFade.locations = [0, NSNumber(value: Double(max(0, 1 - Self.collapsedFade / max(1, bodyHeight)))), 1]
            bodyFade.startPoint = CGPoint(x: 0.5, y: 0)
            bodyFade.endPoint = CGPoint(x: 0.5, y: 1)
            body.layer?.mask = bodyFade
        } else { body.layer?.mask = nil }
        expandPlan.frame = NSRect(x: padding - 6, y: body.frame.maxY + 2, width: ceil(expandPlan.fittingSize.width) + 4, height: 24)
        feedback.frame = NSRect(x: padding, y: body.frame.maxY + (folds ? 28 : 2), width: max(1, width - 2 * padding), height: 16)
    }

    func copyPlan() {
        do {
            try AgentConversationClipboard.write(flavors: ["text/plain": markdown], to: services.pasteboard)
            copyButton.image = AppIcon.check.image(size: 12, scale: AppIcon.inlineScale)
            copyReset?.cancel()
            copyReset = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.copyButton.image = AppIcon.copy.image(size: 12, scale: AppIcon.inlineScale)
            }
        } catch { show(error.message, failure: true) }
    }

    func downloadPlan() async {
        let contents = markdown
        let name = AgentPlanExport.fileName(contents, date: services.now())
        guard let url = await services.chooseDownloadURL(name) else { return }
        do {
            try Data(contents.utf8).write(to: url, options: .atomic)
            show("Downloaded " + url.lastPathComponent, failure: false)
        } catch { show("The plan could not be downloaded: " + error.message, failure: true) }
    }

    func savePlan() async {
        let contents = markdown
        let path = AgentPlanExport.workspacePath(contents, date: services.now())
        guard let write = services.writeProjectFile else {
            show("Saving to the workspace is unavailable.", failure: true)
            return
        }
        do {
            let saved = try await write(path, contents, services.cwd)
            show("Saved to " + saved, failure: false)
        } catch { show("The plan could not be saved: " + error.message, failure: true) }
    }

    private func show(_ message: String, failure: Bool) {
        let wasHidden = feedback.isHidden
        feedbackText = message
        feedbackIsFailure = failure
        feedback.stringValue = message
        feedback.toolTip = message
        feedback.textColor = failure ? theme.danger : theme.fgDim
        feedback.isHidden = false
        feedback.setAccessibilityLabel(message)
        NSAccessibility.post(element: feedback, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        if wasHidden { onDisclosure?() }
    }

    override func captureState() -> AgentTimelineRowState {
        AgentTimelineRowState(expanded: planExpanded, responseState: body.captureState())
    }

    override func restoreState(_ state: AgentTimelineRowState) {
        planExpanded = state.expanded
        if let response = state.responseState { body.restoreState(response) }
    }
}

// MARK: Todo

/// A todo list: one status glyph per step, completed steps struck through.
@MainActor
final class AgentTodoCardRow: AgentCardRow {
    private let icon: NSImageView
    private let title: NSTextField
    private let progress: NSTextField
    private let explanation = AgentRichTextView(frame: .zero)
    private let steps = AgentRichTextView(frame: .zero)
    private var explanationHeight: CGFloat = 0
    private var stepsHeight: CGFloat = 0
    private let padding: CGFloat = 14
    private let headerHeight: CGFloat = 40
    private(set) var list: AgentTodoList?

    override init(frame frameRect: NSRect) {
        icon = NSImageView()
        title = makeLabel("Todo", font: AppFont.header)
        progress = makeLabel("", font: AppFont.digits(12))
        super.init(frame: frameRect)
        progress.alignment = .right
        for view in [icon, title, progress, explanation, steps] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var cardFill: NSColor? { theme.fg(alpha: 0.025) }
    override var cardBorder: NSColor? { theme.fg(alpha: 0.1) }

    /// Rendered list text, for tests and accessibility checks.
    var stepsText: NSAttributedString { steps.attributedString() }
    var progressText: String { progress.stringValue }

    override func render() {
        guard let item else { return }
        list = AgentTodoList(detail: item.detail)
        icon.image = AppIcon.listTodo.image(size: 15, scale: AppIcon.inlineScale, color: theme.fgDim)
        title.textColor = theme.fg
        progress.textColor = theme.fgDim
        progress.stringValue = list?.progress ?? ""
        progress.setAccessibilityLabel(list?.progress)
        explanation.isHidden = list?.explanation == nil
        explanation.setContent(AgentMarkdown.plain(list?.explanation ?? "", theme: theme, muted: true))
        steps.setContent(list.map { Self.stepsText($0, theme: theme) } ?? NSAttributedString())
        let selection: [NSAttributedString.Key: Any] = [.backgroundColor: theme.accent.withAlphaComponent(0.22)]
        explanation.selectedTextAttributes = selection
        steps.selectedTextAttributes = selection
        needsDisplay = true
    }

    static func stepsText(_ list: AgentTodoList, theme: AgentTheme) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 24)]
        paragraph.headIndent = 24
        paragraph.paragraphSpacing = 6
        paragraph.lineSpacing = 3
        for (index, step) in list.steps.enumerated() {
            let glyph: AppIcon, color: NSColor, accessibility: String
            switch step.status {
            case .pending: (glyph, color, accessibility) = (.circle, theme.fgDim, "Pending")
            case .running: (glyph, color, accessibility) = (.spinner, theme.accent, "In progress")
            case .completed: (glyph, color, accessibility) = (.circleCheck, theme.diffAdd, "Completed")
            }
            let attachment = NSTextAttachment()
            attachment.image = glyph.image(size: 14, scale: AppIcon.inlineScale, color: color)?.tiffRepresentation.flatMap(NSImage.init(data:))
            attachment.image?.accessibilityDescription = accessibility
            attachment.bounds = NSRect(x: 0, y: -2, width: 14, height: 14)
            let line = NSMutableAttributedString(attachment: attachment)
            var attributes: [NSAttributedString.Key: Any] = [.font: AppFont.system(14), .foregroundColor: theme.fg, .paragraphStyle: paragraph]
            if step.status == .completed {
                attributes[.foregroundColor] = theme.fgDim
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                attributes[.strikethroughColor] = theme.fgDim
            } else if step.status == .running {
                attributes[.font] = AppFont.system(14, weight: .medium)
            }
            line.append(NSAttributedString(string: "\t" + step.text, attributes: attributes))
            // Only a high rank tells the reader something; medium and low would be noise.
            if step.priority == "high", step.status != .completed {
                line.append(NSAttributedString(string: "  High priority", attributes: [.font: AppFont.footnoteMedium, .foregroundColor: theme.danger]))
            }
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            if index < list.steps.count - 1 { line.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph])) }
            result.append(line)
        }
        return result
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        let inner = max(1, width - 2 * padding)
        explanationHeight = explanation.isHidden ? 0 : explanation.height(for: inner)
        stepsHeight = (list?.steps.isEmpty ?? true) ? 0 : steps.height(for: inner)
        return headerHeight + (explanationHeight > 0 ? explanationHeight + 8 : 0) + stepsHeight + padding
    }

    override func layoutRow(width: CGFloat) {
        let inner = max(1, width - 2 * padding)
        icon.frame = NSRect(x: padding, y: 12, width: 16, height: 16)
        title.frame = NSRect(x: padding + 24, y: 11, width: 120, height: 18)
        progress.frame = NSRect(x: width - padding - 160, y: 12, width: 160, height: 16)
        explanation.frame = NSRect(x: padding, y: headerHeight, width: inner, height: explanationHeight)
        steps.frame = NSRect(x: padding, y: headerHeight + (explanationHeight > 0 ? explanationHeight + 8 : 0), width: inner, height: stepsHeight)
    }
}

// MARK: Compaction

/// A quiet boundary row; the summary is behind a disclosure.
@MainActor
final class AgentCompactionRow: AgentCardRow {
    var provider: AgentChatProvider? { didSet { if oldValue != provider { render() } } }
    let header = AgentToolHeader(frame: .zero)
    private let summary: AgentResponseView
    private var summaryHeight: CGFloat = 0
    private(set) var expanded = false
    private var hoverArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        summary = AgentResponseView(frame: .zero)
        super.init(frame: frameRect)
        header.translatesAutoresizingMaskIntoConstraints = true
        header.font = AppFont.system(13)
        header.activityIcon = .foldVertical
        header.onPress = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.render()
            self.onDisclosure?()
        }
        addSubview(header)
        summary.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        summary.onOpenCitation = { [weak self] citation in self?.onOpenCitation?(citation) }
        summary.onHeightChanged = { [weak self] in self?.onDisclosure?() }
        summary.isHidden = true
        addSubview(summary)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var title: String { item.map { AgentCompactionPresentation.label($0, provider: provider) } ?? "" }
    private var summarySource: String { item?.detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    override func render() {
        guard item != nil else { return }
        let hasSummary = !summarySource.isEmpty
        header.title = title
        header.isEnabled = hasSummary
        header.expanded = expanded && hasSummary
        header.labelColor = theme.fgDim
        header.iconColor = item?.workContext?.sourceStatus == "failed" ? AgentToolRowPresentation.failureIconColor(theme: theme) : theme.fgDim
        header.focusColor = theme.accent
        header.plateColor = theme.fg(alpha: 0.06)
        header.setAccessibilityLabel((hasSummary ? (expanded ? "Collapse " : "Expand ") : "") + title)
        header.needsDisplay = true
        summary.isHidden = !(expanded && hasSummary)
        if !summary.isHidden { summary.setContent(summarySource, theme: theme) }
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        summaryHeight = summary.isHidden ? 0 : summary.height(for: max(1, width - 40))
        return 28 + (summaryHeight > 0 ? summaryHeight + 12 : 0)
    }

    override func layoutRow(width: CGFloat) {
        let inset = AgentToolHeader.leadingInset
        header.frame = NSRect(x: -inset, y: 0, width: header.naturalWidth(maximum: width + inset), height: 28)
        summary.frame = NSRect(x: 32 - inset, y: 32, width: max(1, width - 40), height: summaryHeight)
        summary.layoutSubtreeIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { header.hovered = true }
    override func mouseExited(with event: NSEvent) { header.hovered = false }

    override func captureState() -> AgentTimelineRowState { AgentTimelineRowState(expanded: expanded) }

    override func restoreState(_ state: AgentTimelineRowState) {
        guard expanded != state.expanded else { return }
        expanded = state.expanded
        render()
    }
}

// MARK: Error

/// A failed run: danger-tinted, never folded into completed work. A typed failure reads as
/// its kind and short sentence, with the provider's redacted diagnostic behind "Show
/// details"; an older, untyped one reads its JSON error as the message and a long log as
/// its first lines, with the whole text a click away. The pane's notice above the composer
/// carries the recovery, such as Sign In or Compact and Retry, for the latest failure.
@MainActor
final class AgentErrorCardRow: AgentCardRow {
    private let icon: NSImageView
    private let title: NSTextField
    private let body = AgentRichTextView(frame: .zero)
    private let details = PillButton("Show details", style: .plain)
    /// Copies the diagnostic, shown while the details are open.
    let copyDetails = PillButton("Copy", style: .plain)
    private var copyReset: Task<Void, Never>?
    var pasteboard: NSPasteboard = .general
    private var expanded = false
    private var bodyHeight: CGFloat = 0
    private let padding: CGFloat = 12

    override init(frame frameRect: NSRect) {
        icon = NSImageView()
        title = makeLabel("Agent failed", font: AppFont.header)
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingTail
        for view in [icon, title, body, details, copyDetails] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        details.font = AppFont.footnote
        details.onPress = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.render()
            self.onDisclosure?()
        }
        copyDetails.font = AppFont.footnote
        copyDetails.isHidden = true
        copyDetails.toolTip = "Copy the message and its details"
        copyDetails.onPress = { [weak self] in self?.copy() }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Agent failed")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var cardFill: NSColor? { theme.danger.withAlphaComponent(0.07) }
    override var cardBorder: NSColor? { theme.danger.withAlphaComponent(0.3) }

    /// The typed failure, when the notice carries one.
    var failure: AgentTurnFailure? { item?.failure }
    var message: String { AgentErrorPresentation.message(failure?.message ?? item?.text ?? "") }
    /// The diagnostic "Show details" opens, when there is more than the message.
    var detailText: String? {
        if let failure { return AgentFailurePresentation.details(failure) }
        return AgentErrorPresentation.readable(message).detail
    }
    /// What the card shows: the readable summary, or the whole message once opened.
    var shownMessage: String {
        if failure != nil { return expanded ? [message, detailText].compactMap { $0 }.joined(separator: "\n\n") : message }
        let readable = AgentErrorPresentation.readable(message)
        return expanded ? readable.detail ?? readable.summary : readable.summary
    }
    var isMonospaced: Bool { AgentErrorPresentation.looksLikeStackTrace(shownMessage) }
    var titleText: String { title.stringValue }
    var bodyText: String { body.string }
    var bodyFont: NSFont? { body.textStorage?.length ?? 0 > 0 ? body.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont : nil }
    var showsDetailsButton: Bool { !details.isHidden }
    /// Opens or closes the whole message, as "Show details" does.
    func toggleDetails() { details.perform() }

    override func render() {
        guard item != nil else { return }
        icon.image = AppIcon.triangleAlert.image(size: 15, scale: AppIcon.inlineScale, color: theme.danger)
        let heading = failure.map { AgentFailurePresentation.title($0.kind) } ?? "Agent failed"
        if title.stringValue != heading { title.stringValue = heading }
        title.textColor = theme.danger
        setAccessibilityLabel(heading)
        let text = shownMessage
        if let failure, expanded, let detail = detailText {
            // The sentence reads as prose; the diagnostic below it as the provider wrote it.
            let content = NSMutableAttributedString(attributedString: AgentMarkdown.plain(failure.message, theme: theme))
            content.append(AgentMarkdown.plain("\n\n", theme: theme))
            content.append(AgentMarkdown.plain(detail, theme: theme, muted: true, monospaced: true))
            body.setContent(content)
        } else {
            body.setContent(AgentMarkdown.plain(text, theme: theme, monospaced: isMonospaced || (expanded && text.contains("{"))))
        }
        body.selectedTextAttributes = [.backgroundColor: theme.accent.withAlphaComponent(0.22)]
        details.isHidden = detailText == nil
        details.title = expanded ? "Hide details" : "Show details"
        details.setTitleColor(theme.fgDim)
        copyDetails.isHidden = details.isHidden || !expanded
        copyDetails.setTitleColor(theme.fgDim)
        setAccessibilityValue(text)
        needsDisplay = true
    }

    /// Copies the message with its diagnostic, for a bug report.
    func copy() {
        pasteboard.clearContents()
        pasteboard.setString([title.stringValue, shownMessage].joined(separator: "\n"), forType: .string)
        copyDetails.title = "Copied"
        copyDetails.setTitleColor(theme.fgDim)
        needsLayout = true
        copyReset?.cancel()
        copyReset = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self else { return }
            self.copyDetails.title = "Copy"
            self.copyDetails.setTitleColor(self.theme.fgDim)
            self.needsLayout = true
        }
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        bodyHeight = body.height(for: max(1, width - 2 * padding))
        return padding + 20 + 6 + bodyHeight + (details.isHidden ? 0 : 26) + padding
    }

    override func layoutRow(width: CGFloat) {
        icon.frame = NSRect(x: padding, y: padding + 2, width: 16, height: 16)
        title.frame = NSRect(x: padding + 24, y: padding + 1, width: max(1, width - 2 * padding - 24), height: 18)
        body.frame = NSRect(x: padding, y: padding + 26, width: max(1, width - 2 * padding), height: bodyHeight)
        details.frame = NSRect(x: padding - 8, y: body.frame.maxY + 2, width: ceil(details.fittingSize.width) + 4, height: 24)
        copyDetails.frame = NSRect(x: details.frame.maxX + 2, y: details.frame.minY, width: ceil(copyDetails.fittingSize.width) + 4, height: 24)
    }

    override func layout() {
        super.layout()
        if !copyDetails.isHidden { copyDetails.frame.size.width = ceil(copyDetails.fittingSize.width) + 4 }
    }

    override func captureState() -> AgentTimelineRowState { AgentTimelineRowState(expanded: expanded) }
    override func restoreState(_ state: AgentTimelineRowState) {
        guard expanded != state.expanded else { return }
        expanded = state.expanded
        render()
    }
}

// MARK: Notice

/// An informational notice from the app or provider, quiet like the compaction row. A
/// notice that reports an error reads in full contrast behind an alert icon, its JSON or
/// long log summarized like the error card's.
@MainActor
final class AgentNoticeRow: AgentCardRow {
    private let icon: NSImageView
    private let body = AgentRichTextView(frame: .zero)
    private let details = PillButton("Show details", style: .plain)
    private var expanded = false
    private var bodyHeight: CGFloat = 0
    /// The longest notice text shown, even opened.
    static let limit = 8_192

    override init(frame frameRect: NSRect) {
        icon = NSImageView()
        super.init(frame: frameRect)
        for view in [icon, body, details] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = true
            addSubview(view)
        }
        details.font = AppFont.footnote
        details.isHidden = true
        details.onPress = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.render()
            self.onDisclosure?()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Whether the notice reports a failure rather than informs.
    static func reportsError(_ text: String) -> Bool {
        let start = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40).lowercased()
        return start.hasPrefix("error") || start.hasPrefix("api error") || start.contains("failed") || start.hasPrefix("fatal")
    }

    var bodyText: String { body.string }

    override func render() {
        guard let item else { return }
        let isError = Self.reportsError(item.text)
        icon.image = (isError ? AppIcon.circleAlert : AppIcon.info).image(size: 16, scale: AppIcon.inlineScale, color: isError ? theme.danger : theme.fgDim)
        let text = String(item.text.prefix(Self.limit))
        let readable = AgentErrorPresentation.readable(text)
        let shown = expanded ? readable.detail ?? readable.summary : readable.summary
        let content = NSMutableAttributedString(attributedString: AgentMarkdown.plain(shown, theme: theme, muted: !isError,
            monospaced: expanded && AgentErrorPresentation.looksLikeStackTrace(shown)))
        if isError {
            content.addAttribute(.foregroundColor, value: theme.fg(alpha: 0.88), range: NSRange(location: 0, length: content.length))
        }
        body.setContent(content)
        body.selectedTextAttributes = [.backgroundColor: theme.accent.withAlphaComponent(0.22)]
        details.isHidden = readable.detail == nil
        details.title = expanded ? "Hide details" : "Show details"
        details.setTitleColor(theme.fgDim)
    }

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        bodyHeight = body.height(for: max(1, width - 32))
        return max(24, bodyHeight + 4) + (details.isHidden ? 0 : 26)
    }

    override func layoutRow(width: CGFloat) {
        icon.frame = NSRect(x: 6, y: 4, width: 16, height: 16)
        body.frame = NSRect(x: 32, y: 1, width: max(1, width - 32), height: bodyHeight)
        details.frame = NSRect(x: 24, y: body.frame.maxY + 2, width: ceil(details.fittingSize.width) + 4, height: 24)
    }

    override func captureState() -> AgentTimelineRowState { AgentTimelineRowState(expanded: expanded) }
    override func restoreState(_ state: AgentTimelineRowState) {
        guard expanded != state.expanded else { return }
        expanded = state.expanded
        render()
    }
}
