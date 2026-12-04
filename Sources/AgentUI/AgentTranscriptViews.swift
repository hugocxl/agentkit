import AgentCore
import AppKit

@MainActor
class AgentTimelineRow: ThemedView {
    var onOpenAttachment: ((String, AgentChatAttachmentDescriptor, Bool) -> Void)?
    var fetchAttachment: AgentAttachmentCache.Fetch?
    var onHTMLDocument: ((AgentHtmlDocumentCard.Action, AgentHtmlDocumentReference) -> Void)?
    var onPreviewAttachments: ((String, [AgentChatAttachmentDescriptor], Int) -> Void)?
    var onDisclosure: (() -> Void)?
    var onApproval: ((String, Bool) -> Void)?
    var onApprovalChoice: ((String, AgentApprovalChoice) -> Void)?
    var onRunShellCommand: ((String) -> Void)? { didSet { runCommandHandlerDidChange() } }
    func runCommandHandlerDidChange() {}
    var onOpenFile: ((String, Int?) -> Void)?
    var workspaceRoot: String?
    var onOpenToolDiff: ((String, AgentToolActivity) -> Void)?
    var onOpenCheckpoint: ((String, String?) -> Void)?
    /// Opens the steps of the agent an Agent tool row started, by its tool ID.
    var onOpenSubagent: ((String) -> Void)? { didSet { subagentHandlerDidChange() } }
    /// Puts a user message's text into the composer as a new prompt.
    var onEditPrompt: ((AgentChatItem) -> Void)? { didSet { editPromptHandlerDidChange() } }
    func editPromptHandlerDidChange() {}
    /// Opens a new conversation holding what came before a user message.
    var onForkPrompt: ((AgentChatItem) -> Void)? { didSet { editPromptHandlerDidChange() } }
    /// Quotes an assistant response into the composer as a reply.
    var onReplyResponse: ((AgentChatItem) -> Void)? { didSet { replyResponseHandlerDidChange() } }
    func replyResponseHandlerDidChange() {}
    /// Reverts a turn's changes: all of its files, or the given paths.
    var onRevert: ((AgentTurnCheckpoint, [String]?) -> Void)? { didSet { revertHandlerDidChange() } }
    /// Records a turn's file changes again after recording failed, by its user message ID.
    var onRetryCheckpoint: ((String) -> Void)? { didSet { revertHandlerDidChange() } }
    /// Shows a tool's whole output, by its item ID.
    var onShowFullOutput: ((String) -> Void)?
    func revertHandlerDidChange() {}
    func subagentHandlerDidChange() {}
    var onOpenCitation: ((AgentAssistantCitation) -> Void)?
    var onOpenThread: ((AgentThreadLink) -> Void)?
    /// Link cards and file-link tooltips of assistant responses.
    var linkServices: AgentConversationLinkServices?
    /// The services' pull-request hosts changed; rows render their responses again.
    func linkServicesDidChange() {}
    func update(_ items: [AgentChatItem]) {}
    func preferredHeight(for width: CGFloat) -> CGFloat { 0 }
    func layoutRow(width: CGFloat) {}
    func setApprovalsEnabled(_ enabled: Bool) {}
    func setTimestamp(_ date: Date?) {}
    func captureState() -> AgentTimelineRowState { AgentTimelineRowState() }
    func restoreState(_ state: AgentTimelineRowState) {}
    /// The text views showing this row's searchable text, in reading order, for Find;
    /// empty for rows Find does not search. Hidden views, such as a folded `<details>`,
    /// are included: Find counts their text and opens them to show a match.
    var findTextViews: [AgentRichTextView] { [] }
    private var cachedFindText: AgentMessageTextMap?
    /// Changes whenever the row may show other text, so Find knows what it painted is stale.
    private(set) var findTextGeneration = 0

    /// The row's searchable text as rendered, built once per content generation.
    var findText: AgentMessageTextMap {
        if let cachedFindText { return cachedFindText }
        let text = AgentMessageTextMap(views: findTextViews)
        cachedFindText = text
        return text
    }

    /// The row rendered or measured again (tables build their text when measured).
    func invalidateFindText() {
        cachedFindText = nil
        findTextGeneration &+= 1
    }

    /// Opens the row for a Find match that isn't in its text views, such as a tool call's
    /// output. True when the row is the match's place to show.
    func revealForFind() -> Bool { false }

    /// Opens what hides `range` of `view`, one of `findTextViews`: a folded `<details>`
    /// block, or a collapsed message. True when the row changed.
    func revealFindText(_ view: AgentRichTextView, range: NSRange) -> Bool {
        AgentResponseContainer.revealAncestors(of: view, below: self)
    }

    static func bounded(_ text: String) -> String {
        guard text.utf8.count > 32_000 else { return text }
        return "[Earlier output omitted from this preview]\n" + String(text.suffix(32_000))
    }
}

@MainActor
final class AgentMessageRow: AgentTimelineRow, NSTextViewDelegate {
    private var item: AgentChatItem?
    private var hoverArea: NSTrackingArea?
    private var hovered = false
    private var actionsFocused = false
    private let messageFade = CAGradientLayer()
    var showsResponseActions = true { didSet { if oldValue != showsResponseActions { renderText() } } }
    private let body = AgentRichTextView(frame: .zero)
    private let response = AgentResponseView(frame: .zero)
    private let media = AgentMessageMediaView(frame: .zero)
    private var mediaSize = NSSize.zero
    private let changes = AgentChangedFilesRow(frame: .zero)
    private var changesHeight: CGFloat = 0
    var checkpoint: AgentTurnCheckpoint? {
        didSet {
            changes.checkpoint = checkpoint
            changes.isHidden = !checkpointPhase.showsCard
        }
    }
    /// The answered turn's recording state, shown in its changes card.
    var checkpointPhase: AgentChatTurn.CheckpointPhase = .unknown {
        didSet {
            changes.phase = checkpointPhase
            changes.isHidden = !checkpointPhase.showsCard
        }
    }
    /// The answered turn's user message, for retrying its recording.
    var turnID: String? { didSet { changes.turnID = turnID } }
    private let copy = PillButton("Copy", style: .plain)
    /// Puts this message's text in the composer; it starts a new prompt, nothing is rewound.
    private let editPrompt = PillButton("", style: .plain)
    /// Quotes this assistant response into the composer as a reply.
    private let replyResponse = PillButton("", style: .plain)
    /// Opens a new conversation from before this message, beside this one.
    private let forkPrompt = PillButton("", style: .plain)
    /// The conversation's provider can resume at an earlier message.
    var forkable = false { didSet { if oldValue != forkable { renderText() } } }
    private let expandMessage = PillButton("Show full message", style: .plain)
    /// A long user message shows this much of its text until "Show full message".
    static let collapsedMessageHeight: CGFloat = 176
    /// The bottom of a collapsed message that fades out.
    static let collapsedMessageFade: CGFloat = 28
    private var messageExpanded = false
    private let timestamp = makeLabel("", font: AppFont.footnote)
    private var timestampDate: Date?
    /// How long the turn this message answers took, shown before its time.
    var duration: TimeInterval? { didSet { if oldValue != duration { updateTimestampText() } } }
    /// What the turn this message answers used, for the footer's tooltip.
    var usage: AgentTurnUsage? { didSet { if oldValue != usage { updateTimestampText() } } }
    /// User and assistant messages fill at most this fraction of the conversation lane.
    static let widthFraction: CGFloat = 0.8
    private var copyReset: Task<Void, Never>?
    private let detail = AgentRichTextView(frame: .zero)
    private let bubble = ThemedBackground(color: { $0.accent.withAlphaComponent(0.12) })
    private let permissionTitle = makeLabel("Approval needed", font: AppFont.system(12, weight: .semibold))
    /// An approval's card: a quiet bordered box around its title, message, details and buttons.
    private let approvalCard = ThemedBackground(color: { $0.fg(alpha: 0.035) })
    private let approvalDetails = AgentApprovalDetailsView(frame: .zero)
    private var approvalDetailsHeight: CGFloat = 0
    /// The tool call an approval is about, when the transcript holds it: its command and
    /// edits fill the card when the request carries none.
    var relatedTool: AgentChatItem? { didSet { if oldValue != relatedTool, item?.kind == .approval { renderText() } } }
    /// Between an approval card's edge and its content.
    static let approvalPadding: CGFloat = 12
    private let deny = PillButton("Deny", style: .normal)
    private let allow = PillButton("Allow", style: .primary)
    private let allowAlways = PillButton("Always Allow", style: .normal)
    /// The provider's offered decisions for a request carrying them, in its order.
    private var decisionButtons: [PillButton] = []
    private var decisionsHeight: CGFloat = 0
    /// Whether this approval's tool may be allowed for the rest of the conversation.
    var alwaysAllowable = false { didSet { if oldValue != alwaysAllowable { renderText() } } }
    private var bubbleWidth: CGFloat = 0
    private var bodyHeight: CGFloat = 0
    private var detailHeight: CGFloat = 0
    private var attachmentCards: [AgentFileAttachmentCard] = []
    private var attachmentsHeight: CGFloat = 0
    private var cardWidth: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bubble.cornerRadius = AgentMessageShape.radius
        bubble.layer?.cornerCurve = .continuous
        addSubview(bubble)
        approvalCard.cornerRadius = Metrics.radiusLarge
        approvalCard.layer?.cornerCurve = .continuous
        approvalCard.layer?.borderWidth = 1
        approvalCard.isHidden = true
        addSubview(approvalCard)
        addSubview(body)
        body.delegate = self
        addSubview(response)
        addSubview(media)
        media.onHeightChanged = { [weak self] in self?.onDisclosure?() }
        changes.isHidden = true
        addSubview(changes)
        changes.onDisclosure = { [weak self] in self?.onDisclosure?() }
        changes.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        changes.onOpenCheckpoint = { [weak self] id, path in self?.onOpenCheckpoint?(id, path) }
        copy.translatesAutoresizingMaskIntoConstraints = true
        copy.font = AppFont.footnote
        copy.toolTip = "Copy response as Markdown"
        copy.setAccessibilityLabel("Copy response")
        addSubview(copy)
        timestamp.translatesAutoresizingMaskIntoConstraints = true
        timestamp.isHidden = true
        addSubview(timestamp)
        expandMessage.translatesAutoresizingMaskIntoConstraints = true
        expandMessage.font = AppFont.footnote
        addSubview(expandMessage)
        expandMessage.onPress = { [weak self] in
            guard let self else { return }
            self.messageExpanded.toggle()
            self.renderText()
            self.onDisclosure?()
        }
        copy.onFocusChange = { [weak self] focused in
            self?.actionsFocused = focused
            self?.updateActionVisibility()
        }
        replyResponse.translatesAutoresizingMaskIntoConstraints = true
        replyResponse.font = AppFont.footnote
        replyResponse.toolTip = "Reply to this response"
        replyResponse.setAccessibilityLabel("Reply to response")
        replyResponse.imagePosition = .imageOnly
        replyResponse.isHidden = true
        addSubview(replyResponse)
        replyResponse.onFocusChange = { [weak self] focused in
            self?.actionsFocused = focused
            self?.updateActionVisibility()
        }
        replyResponse.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onReplyResponse?(item)
        }
        editPrompt.translatesAutoresizingMaskIntoConstraints = true
        editPrompt.font = AppFont.footnote
        editPrompt.toolTip = "Edit as a new prompt, or edit from here"
        editPrompt.setAccessibilityLabel("Edit message")
        editPrompt.imagePosition = .imageOnly
        editPrompt.isHidden = true
        addSubview(editPrompt)
        editPrompt.onFocusChange = { [weak self] focused in
            self?.actionsFocused = focused
            self?.updateActionVisibility()
        }
        editPrompt.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onEditPrompt?(item)
        }
        forkPrompt.translatesAutoresizingMaskIntoConstraints = true
        forkPrompt.toolTip = "Fork from here: a new conversation with what came before this message"
        forkPrompt.setAccessibilityLabel("Fork from here")
        forkPrompt.imagePosition = .imageOnly
        forkPrompt.isHidden = true
        addSubview(forkPrompt)
        forkPrompt.onFocusChange = { [weak self] focused in
            self?.actionsFocused = focused
            self?.updateActionVisibility()
        }
        forkPrompt.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onForkPrompt?(item)
        }
        copy.onPress = { [weak self] in
            guard let text = self?.item?.text else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self?.copy.image = AppIcon.check.image(size: 12, scale: AppIcon.inlineScale)
            self?.copyReset?.cancel()
            self?.copyReset = Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                self?.copy.image = AppIcon.copy.image(size: 12, scale: AppIcon.inlineScale)
            }
        }
        response.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        response.onOpenCitation = { [weak self] citation in self?.onOpenCitation?(citation) }
        response.onOpenThread = { [weak self] link in self?.onOpenThread?(link) }
        response.onHeightChanged = { [weak self] in self?.onDisclosure?() }
        response.onReveal = { [weak self] in
            guard let self, self.item?.kind == .user, !self.messageExpanded else { return }
            self.messageExpanded = true
            self.renderText()
            self.onDisclosure?()
        }
        addSubview(detail)
        addSubview(approvalDetails)
        approvalDetails.onHeightChanged = { [weak self] in
            guard let self else { return }
            self.needsLayout = true
            self.onDisclosure?()
        }
        for child in [permissionTitle, deny, allowAlways, allow] {
            child.translatesAutoresizingMaskIntoConstraints = true
            addSubview(child)
        }
        allow.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onApproval?(item.id, true)
        }
        deny.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onApproval?(item.id, false)
        }
        allowAlways.onPress = { [weak self] in
            guard let self, let item = self.item else { return }
            self.onApprovalChoice?(item.id, .allowAlways)
        }
        allowAlways.style = .plain
        allow.font = AppFont.system(13, weight: .semibold)
        addSubview(moreDecisions)
        moreDecisions.onPress = { [weak self] in self?.showMoreDecisions() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private var pendingApproval: AgentChatItem? {
        guard let item, item.kind == .approval, !item.isComplete, item.questionnaire == nil else { return nil }
        return item
    }
    /// Whether Always Allow is offered: for the scoped grant the runtime proposed, or, from a
    /// backend that predates scoped grants, only for tools that are safe to grant whole.
    private var canAlwaysAllow: Bool {
        guard let pendingApproval, alwaysAllowable, onApprovalChoice != nil else { return false }
        if pendingApproval.grant != nil { return true }
        return AgentApprovalScope.keepsWholeToolGrant(pendingApproval.text)
    }

    /// What Always Allow grants, as its button and menu name it.
    static func alwaysAllowTitle(_ item: AgentChatItem) -> String {
        AgentGrantPresentation.title(item.grant ?? AgentApprovalGrant(tool: item.text))
    }

    /// The help of Always Allow: what it grants, in full.
    static func alwaysAllowHelp(_ item: AgentChatItem) -> String {
        AgentGrantPresentation.help(item.grant ?? AgentApprovalGrant(tool: item.text))
    }
    /// Only Claude takes a reason with a denial.
    private var canGiveReason: Bool { pendingApproval != nil && alwaysAllowable && onApprovalChoice != nil }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let item = pendingApproval else { return super.menu(for: event) }
        let menu = NSMenu()
        if let interaction = item.interaction {
            for decision in interaction.decisions {
                menu.addItem(ClosureMenuItem(Self.decisionLabel(decision, item: item)) { [weak self] in
                    self?.onApprovalChoice?(item.id, .decision(decision.id))
                })
            }
            return menu
        }
        menu.addItem(ClosureMenuItem("Allow") { [weak self] in self?.onApproval?(item.id, true) })
        if canAlwaysAllow {
            menu.addItem(ClosureMenuItem(Self.alwaysAllowTitle(item)) { [weak self] in
                self?.onApprovalChoice?(item.id, .allowAlways)
            })
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem("Deny") { [weak self] in self?.onApproval?(item.id, false) })
        if canGiveReason {
            menu.addItem(ClosureMenuItem("Deny with Reason…") { [weak self] in self?.onApprovalChoice?(item.id, .denyWithReason) })
        }
        return menu
    }

    /// The rendered assistant message, or nil for user, notice and approval rows.
    var assistantItem: AgentChatItem? { item?.kind == .assistant ? item : nil }

    /// The message's headings and text views, for the transcript's rotors.
    var headingTargets: [AgentMarkdownHeadingTarget] { item?.kind == .assistant ? response.headingTargets : [] }
    var messageTextViews: [AgentRichTextView] { item?.kind == .assistant || item?.kind == .user ? response.textViews : [] }

    /// Who speaks and when, as VoiceOver says it before the message: `You, 12:04`.
    static func accessibilityLabel(_ item: AgentChatItem, time: Date?) -> String {
        let speaker: String
        switch item.kind {
        case .user: speaker = "You"
        case .assistant: speaker = item.isComplete ? "Assistant" : "Assistant, writing"
        case .approval: speaker = item.isComplete ? "Request" : "Approval needed"
        default: speaker = "Notice"
        }
        return speaker + (time.map { ", " + AgentTurnTime.moment($0) } ?? "")
    }

    private func updateAccessibility() {
        guard let item else { return }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription(item.kind == .approval ? "request" : "message")
        setAccessibilityLabel(Self.accessibilityLabel(item, time: timestampDate))
    }

    /// The message as rendered, for selections, citations and highlights.
    var textMap: AgentMessageTextMap { AgentMessageTextMap(views: response.textViews) }

    override func update(_ items: [AgentChatItem]) {
        guard let next = items.first, next != item else { return }
        item = next
        renderText()
    }

    override func runCommandHandlerDidChange() {
        response.onRunShellCommand = item?.kind == .assistant ? onRunShellCommand : nil
    }

    override func editPromptHandlerDidChange() { renderText() }
    override func revertHandlerDidChange() {
        changes.onRevert = onRevert
        changes.onRetryCheckpoint = onRetryCheckpoint
    }

    override func linkServicesDidChange() { renderText() }

    private func renderText() {
        guard let item else { return }
        let text = item.text
        response.isStreaming = !item.isComplete
        runCommandHandlerDidChange()
        // Whether it folds depends on its laid-out height; see `preferredHeight(for:)`.
        if item.kind != .user { expandMessage.isHidden = true }
        expandMessage.title = messageExpanded ? "Show less" : "Show full message"
        expandMessage.setTitleColor(theme.fgDim)
        body.isHidden = item.kind == .assistant || item.kind == .user
        let allAttachments = item.kind == .user ? item.attachments ?? [] : []
        let images = allAttachments.filter { $0.mimeType.lowercased().hasPrefix("image/") }
        let attachments = allAttachments.filter { !$0.mimeType.lowercased().hasPrefix("image/") }
        media.fetch = fetchAttachment
        media.onPreview = onPreviewAttachments
        media.update(item: item.id, attachments: images, theme: theme)
        while attachmentCards.count > attachments.count { attachmentCards.removeLast().removeFromSuperview() }
        while attachmentCards.count < attachments.count {
            let card = AgentFileAttachmentCard(frame: .zero)
            addSubview(card)
            attachmentCards.append(card)
        }
        for (index, attachment) in attachments.enumerated() {
            let card = attachmentCards[index]
            card.update(attachment, theme: theme)
            card.onOpen = { [weak self] download in self?.onOpenAttachment?(item.id, attachment, download) }
            card.fetchData = fetchAttachment.map { fetch in { try await fetch(item.id, attachment) } }
        }
        response.isHidden = item.kind != .assistant && item.kind != .user
        copy.isHidden = (item.kind != .assistant && item.kind != .user) || (item.kind == .user && item.text.isEmpty) || !item.isComplete || (item.kind == .assistant && !showsResponseActions)
        copy.toolTip = item.kind == .user ? "Copy message" : "Copy response as Markdown"
        copy.setAccessibilityLabel(item.kind == .user ? "Copy message" : "Copy response")
        copy.title = ""
        copy.image = AppIcon.copy.image(size: 12, scale: AppIcon.inlineScale)
        copy.imagePosition = .imageOnly
        replyResponse.isHidden = item.kind != .assistant || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !item.isComplete || !showsResponseActions || onReplyResponse == nil
        replyResponse.image = AppIcon.quote.image(size: 12, scale: AppIcon.inlineScale)
        replyResponse.setTitleColor(theme.fgDim)
        editPrompt.isHidden = item.kind != .user || (item.text.isEmpty && (item.attachments ?? []).isEmpty) || !item.isComplete || onEditPrompt == nil
        editPrompt.image = AppIcon.pencil.image(size: 12, scale: AppIcon.inlineScale)
        editPrompt.setTitleColor(theme.fgDim)
        forkPrompt.isHidden = item.kind != .user || !item.isComplete || onForkPrompt == nil || !forkable
        forkPrompt.image = AppIcon.gitBranch.image(size: 12, scale: AppIcon.inlineScale)
        updateActionVisibility()
        copy.setTitleColor(theme.fgDim)
        timestamp.textColor = theme.fgDim
        if item.kind == .assistant || item.kind == .user {
            response.parseRawHTML = item.kind == .assistant
            response.lineBreaks = item.kind == .user
            response.linkServices = item.kind == .assistant ? linkServices : nil
            response.setContent(text, theme: theme)
        }
        else if item.kind == .approval {
            // The request's words as Markdown, so `code` and **emphasis** read as such.
            let presentation = AgentApprovalPresentation.make(item, tool: relatedTool)
            // Words holding hidden characters show as written, each hidden one by name.
            body.setContent(presentation.message.map { message in
                AgentHiddenCharacters.contains(message)
                    ? AgentHiddenCharacters.reveal(message, attributes: [.font: AgentFont.system(14), .foregroundColor: theme.fg], flag: theme.danger)
                    : AgentMarkdown.inline(message, theme: theme, font: AgentFont.system(14), color: theme.fg)
            } ?? NSAttributedString())
            approvalDetails.update(presentation, theme: theme)
            approvalToolName = presentation.tool
        }
        else { body.setContent(AgentMarkdown.plain(text, theme: theme, muted: item.kind == .notice)) }
        approvalCard.isHidden = item.kind != .approval
        approvalCard.layer?.borderColor = (item.kind == .approval && !item.isComplete ? theme.accent.withAlphaComponent(0.35) : theme.fg(alpha: 0.1)).cgColor
        approvalDetails.isHidden = item.kind != .approval || approvalDetails.isEmpty
        body.selectedTextAttributes = [.backgroundColor: theme.accent.withAlphaComponent(0.22)]
        detail.selectedTextAttributes = body.selectedTextAttributes
        // A message's images, then its files, sit above its text; with no text there's no bubble.
        bubble.isHidden = item.kind != .user || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        media.joinsTextBubble = !bubble.isHidden
        let pending = item.kind == .approval && !item.isComplete
        permissionTitle.isHidden = item.kind != .approval
        permissionTitle.stringValue = item.questionnaire != nil && pending ? "Answer in the form below"
            : pending ? (item.interaction?.origin?.isChild == true ? "Approval needed · asked by a child agent" : "Approval needed")
                + (approvalToolName.map { " · " + $0 } ?? "")
            : Self.settledTitle(item.interaction)
        permissionTitle.textColor = pending ? theme.accent : theme.fgDim
        let offered = pending && item.questionnaire == nil ? item.interaction?.decisions ?? [] : []
        updateDecisionButtons(offered, item: item)
        if offered.isEmpty { moreDecisions.isHidden = true }
        allow.isHidden = !pending || item.questionnaire != nil || item.interaction != nil
        deny.isHidden = !pending || item.questionnaire != nil || item.interaction != nil
        allowAlways.isHidden = allow.isHidden || !canAlwaysAllow
        if !allowAlways.isHidden {
            let title = Self.alwaysAllowTitle(item)
            if allowAlways.title != title { allowAlways.title = title }
            allowAlways.lineBreakMode = .byTruncatingMiddle
            allowAlways.toolTip = Self.alwaysAllowHelp(item)
            allowAlways.setAccessibilityHelp(allowAlways.toolTip)
        }
        deny.toolTip = canGiveReason ? "Deny. Right-click to tell the agent why." : nil
        // An approval's input shows through its details, read rather than raw.
        detail.isHidden = true
        updateAccessibility()
    }

    private var approvalToolName: String?

    override func preferredHeight(for width: CGFloat) -> CGFloat {
        guard let item else { return 0 }
        if item.kind == .user {
            let plain = item.text as NSString
            let natural = plain.boundingRect(with: NSSize(width: max(1, width * Self.widthFraction - 28), height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: AgentFont.system(14, weight: .light)]).width
            bubbleWidth = min(width * Self.widthFraction, max(48, ceil(natural) + 28))
            let hasRichBlocks = AgentResponsePart.partition(AgentResponseParser.parse(item.text, parseRawHTML: false)).contains { $0.kind != 0 }
            if hasRichBlocks { bubbleWidth = width * Self.widthFraction }
            bodyHeight = item.text.isEmpty ? 0 : response.height(for: max(1, bubbleWidth - 28))
            // A message folds only when opening it at least doubles what shows: a fold that
            // hides a line or two costs a click for nothing.
            expandMessage.isHidden = bodyHeight < Self.collapsedMessageHeight * 2
            if !expandMessage.isHidden && !messageExpanded { bodyHeight = min(Self.collapsedMessageHeight, bodyHeight) }
            cardWidth = min(width * Self.widthFraction, AgentFileAttachmentCard.size.width)
            let cards = CGFloat(attachmentCards.count)
            attachmentsHeight = cards * AgentFileAttachmentCard.size.height + max(0, cards - 1) * 4
            mediaSize = media.measuredSize(maxWidth: max(1, width * Self.widthFraction))
            let stack = stackHeight
            if bubble.isHidden { return stack + 28 }
            return stack + (stack > 0 ? 4 : 0) + bodyHeight + 14 + expandRoom + 28
        }
        if item.kind == .approval {
            let inner = max(1, width - Self.approvalPadding * 2)
            bodyHeight = body.string.isEmpty ? 0 : body.height(for: inner)
            approvalDetailsHeight = approvalDetails.isHidden ? 0 : approvalDetails.height(for: inner)
            decisionsHeight = approvalButtons.isEmpty ? 0 : placeDecisions(width: inner, apply: false)
            let actions: CGFloat = decisionsHeight > 0 ? 14 + decisionsHeight : 0
            return Self.approvalPadding * 2 + 18 + (bodyHeight > 0 ? 6 + bodyHeight : 0)
                + (approvalDetailsHeight > 0 ? 12 + approvalDetailsHeight : 0) + actions
        }
        bodyHeight = item.kind == .assistant ? response.height(for: width) : body.height(for: width)
        detailHeight = 0
        changesHeight = item.kind == .assistant && !changes.isHidden ? changes.preferredHeight(for: width) : 0
        return bodyHeight + (changesHeight > 0 ? 16 + changesHeight : 0) + (copy.isHidden ? 0 : 28)
    }

    /// Room under a long message's text for its fold button, which sits below the text,
    /// never on its faded last line, so the two never overlap.
    private var expandRoom: CGFloat { expandMessage.isHidden ? 0 : messageExpanded ? 26 : 22 }

    /// The images and file cards above a user message's text.
    private var stackHeight: CGFloat {
        mediaSize.height + (mediaSize.height > 0 && attachmentsHeight > 0 ? 4 : 0) + attachmentsHeight
    }

    override func layoutRow(width: CGFloat) {
        guard let item else { return }
        if item.kind == .user {
            let left = width - bubbleWidth
            media.frame = NSRect(x: width - mediaSize.width, y: 0, width: mediaSize.width, height: mediaSize.height)
            media.layoutSubtreeIfNeeded()
            var cardTop = mediaSize.height + (mediaSize.height > 0 ? 4 : 0)
            for card in attachmentCards {
                card.frame = NSRect(x: width - cardWidth, y: cardTop, width: cardWidth, height: AgentFileAttachmentCard.size.height)
                card.layoutSubtreeIfNeeded()
                cardTop += AgentFileAttachmentCard.size.height + 4
            }
            let stack = stackHeight
            let bubbleY = stack + (stack > 0 && !bubble.isHidden ? 4 : 0)
            bubble.frame = NSRect(x: left, y: bubbleY, width: bubbleWidth, height: max(0, bounds.height - 28 - bubbleY))
            if stack > 0 && !bubble.isHidden {
                bubble.cornerRadius = 0
                AgentMessageShape.apply(to: bubble, topRight: AgentMessageShape.joinedRadius)
            } else { bubble.cornerRadius = AgentMessageShape.radius; bubble.layer?.mask = nil }
            response.frame = NSRect(x: left + 14, y: bubbleY + 7, width: max(1, bubbleWidth - 28), height: bodyHeight)
            // The button sits under the text: folded, right below the fade, whose last line is
            // already clear, so its label never draws over the text.
            let expandY = response.frame.maxY + (messageExpanded ? 4 : 0)
            expandMessage.frame = NSRect(x: max(left, width - 146), y: expandY, width: min(140, bubbleWidth), height: 24)
            response.layoutSubtreeIfNeeded()
            response.wantsLayer = true
            response.layer?.masksToBounds = true
            if !expandMessage.isHidden && !messageExpanded {
                messageFade.frame = response.bounds
                messageFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
                messageFade.locations = [0, NSNumber(value: Double(max(0, 1 - Self.collapsedMessageFade / max(1, bodyHeight)))), 1]
                messageFade.startPoint = CGPoint(x: 0.5, y: 0)
                messageFade.endPoint = CGPoint(x: 0.5, y: 1)
                response.layer?.mask = messageFade
            } else { response.layer?.mask = nil }
            copy.frame = NSRect(x: width - 60, y: (bubble.isHidden ? stack : bubble.frame.maxY) + 4, width: 60, height: 24)
            editPrompt.frame = NSRect(x: copy.frame.minX - 28, y: copy.frame.minY, width: 28, height: 24)
            forkPrompt.frame = NSRect(x: (editPrompt.isHidden ? copy.frame.minX : editPrompt.frame.minX) - 28, y: copy.frame.minY, width: 28, height: 24)
            let actionsWidth: CGFloat = (copy.isHidden ? 0 : 70) + (editPrompt.isHidden ? 0 : 28) + (forkPrompt.isHidden ? 0 : 28)
            timestamp.frame = NSRect(x: max(0, width - 150 - actionsWidth), y: copy.frame.minY + 4, width: 150, height: 18)
            timestamp.alignment = .right
        } else if item.kind == .approval {
            let padding = Self.approvalPadding
            let inner = max(1, width - padding * 2)
            approvalCard.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
            permissionTitle.frame = NSRect(x: padding, y: padding, width: inner, height: 18)
            body.frame = NSRect(x: padding, y: permissionTitle.frame.maxY + (bodyHeight > 0 ? 6 : 0), width: inner, height: bodyHeight)
            approvalDetails.frame = NSRect(x: padding, y: body.frame.maxY + (approvalDetailsHeight > 0 ? 12 : 0), width: inner, height: approvalDetailsHeight)
            approvalDetails.layoutSubtreeIfNeeded()
            decisionsTop = approvalDetails.frame.maxY + 14
            for button in [deny, allowAlways, allow, moreDecisions] where button.isHidden { button.frame = .zero }
            _ = placeDecisions(width: inner, apply: true)
        } else if item.kind == .assistant {
            response.frame = NSRect(x: 0, y: 0, width: width, height: bodyHeight)
            response.layoutSubtreeIfNeeded()
            let footerY = bodyHeight + (changesHeight > 0 ? 16 + changesHeight : 0)
            changes.frame = NSRect(x: 0, y: bodyHeight + 16, width: width, height: changesHeight)
            changes.layoutRow(width: width)
            let timestampWidth = timestamp.isHidden ? 0 : min(max(0, width - 40), ceil(timestamp.attributedStringValue.size().width) + 4)
            timestamp.frame = NSRect(x: 0, y: footerY + 8, width: timestampWidth, height: 18)
            timestamp.alignment = .left
            // The icons' centers sit on the time's x-height, close beside it.
            copy.frame = NSRect(x: timestampWidth + (timestampWidth > 0 ? -2 : -4), y: footerY + 3, width: 28, height: 24)
            replyResponse.frame = NSRect(x: copy.frame.maxX, y: footerY + 3, width: 28, height: 24)
        } else {
            body.frame = NSRect(x: 0, y: 0, width: width, height: bodyHeight)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; updateActionVisibility() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateActionVisibility() }

    /// Below this lane width an answer uses the whole lane: a gutter costs most in narrow splits.
    static let fullWidthLane: CGFloat = 680

    /// An assistant message's width: the whole lane while it is narrow, the shared message
    /// fraction once that is wider, and the narrow width in between, so resizing a split
    /// never makes the text jump.
    static func responseWidth(_ width: CGFloat) -> CGFloat {
        max(1, floor(min(width, max(fullWidthLane, width * widthFraction))))
    }

    private func updateActionVisibility() {
        // An answer's footer always shows when its turn ended; a user message's only on hover.
        // Keep controls in the accessibility tree while matching the quiet resting footer.
        let opacity: CGFloat = hovered || actionsFocused || item?.kind == .assistant ? 1 : 0
        copy.alphaValue = opacity
        replyResponse.alphaValue = opacity
        editPrompt.alphaValue = opacity
        forkPrompt.alphaValue = opacity
        timestamp.alphaValue = opacity
    }

    override func replyResponseHandlerDidChange() {
        if item != nil { renderText() }
    }

    override func setApprovalsEnabled(_ enabled: Bool) {
        let pending = item?.kind == .approval && item?.isComplete == false
        allow.isEnabled = enabled && pending
        deny.isEnabled = enabled && pending
        decisionsEnabled = enabled
        decisionButtons.forEach { $0.isEnabled = enabled && pending }
        moreDecisions.isEnabled = enabled && pending
    }

    private var decisionsEnabled = true
    private var decisionsTop: CGFloat = 0

    /// How strongly a decision's button reads: the one-time allowance leads in the accent,
    /// the first refusal sits beside it as a bordered button, other refusals (lasting ones,
    /// ending the turn) follow as quiet buttons that always show, and standing grants follow
    /// as quiet buttons, or in the More menu when they don't fit. A refusal never hides.
    enum DecisionTier: Equatable { case primary, decline, refusal, secondary }

    /// The tier of each decision, in the provider's order. Only the first one-time allowance
    /// and the first refusal, a plain one when offered, else ending the turn, else a lasting
    /// one, earn the main row; a standing grant never leads.
    static func decisionTiers(_ decisions: [AgentApprovalDecision]) -> [DecisionTier] {
        let primary = decisions.firstIndex { $0.kind.allows && !persists($0.kind) }
        let decline = [AgentApprovalDecision.Kind.decline, .cancel, .declineAlways].lazy
            .compactMap { kind in decisions.firstIndex { $0.kind == kind } }.first
        return decisions.indices.map { index in
            if index == primary { return .primary }
            if index == decline { return .decline }
            return isRefusal(decisions[index].kind) ? .refusal : .secondary
        }
    }

    /// Whether a decision refuses the request, for now or for good.
    static func isRefusal(_ kind: AgentApprovalDecision.Kind) -> Bool {
        kind == .decline || kind == .cancel || kind == .declineAlways
    }

    /// The offered decisions as buttons, in the provider's order, with their consequences as help.
    private func updateDecisionButtons(_ decisions: [AgentApprovalDecision], item: AgentChatItem) {
        let titles = decisions.map { Self.decisionLabel($0, item: item) }
        let tiers = Self.decisionTiers(decisions)
        if decisionButtons.map(\.title) != titles || decisionTiers != tiers {
            decisionButtons.forEach { $0.removeFromSuperview() }
            // None takes Return: a key press must never grant or refuse on its own.
            decisionButtons = zip(titles, tiers).map { title, tier in
                let button = PillButton(title, style: tier == .primary ? .primary : tier == .decline ? .normal : .plain)
                // The lead also reads by weight, which holds when an inactive window greys its accent.
                if tier == .primary { button.font = AppFont.system(13, weight: .semibold) }
                button.translatesAutoresizingMaskIntoConstraints = true
                button.lineBreakMode = .byTruncatingMiddle
                addSubview(button)
                return button
            }
            decisionTiers = tiers
        }
        offeredDecisions = decisions
        for (button, decision) in zip(decisionButtons, decisions) {
            let help = decision.kind == .allowSession && item.grant != nil ? Self.alwaysAllowHelp(item) : decision.consequence
            button.toolTip = help
            button.setAccessibilityHelp(help)
            button.isEnabled = decisionsEnabled
            button.onPress = { [weak self] in self?.onApprovalChoice?(item.id, .decision(decision.id)) }
        }
        moreDecisions.isEnabled = decisionsEnabled
    }

    private var decisionTiers: [DecisionTier] = []
    private var offeredDecisions: [AgentApprovalDecision] = []
    /// Holds the secondary decisions when they don't fit beside or below the main ones.
    private let moreDecisions: PillButton = {
        let button = PillButton("More", style: .plain)
        button.translatesAutoresizingMaskIntoConstraints = true
        button.image = AppIcon.chevronDown.image(size: 10, scale: AppIcon.inlineScale)
        button.imagePosition = .imageTrailing
        button.setAccessibilityLabel("More choices")
        button.toolTip = "Standing grants and other choices"
        button.isHidden = true
        return button
    }()

    /// Whether a decision answers later requests too, rather than only this one.
    static func persists(_ kind: AgentApprovalDecision.Kind) -> Bool {
        kind == .allowSession || kind == .allowAlways || kind == .declineAlways
    }

    /// A decision's button title: a Claude standing grant names what it covers; others
    /// keep the provider's label. Labels are plain text, so Markdown code marks go.
    static func decisionLabel(_ decision: AgentApprovalDecision, item: AgentChatItem) -> String {
        let label = decision.kind == .allowSession && item.grant != nil ? alwaysAllowTitle(item) : decision.label
        return label.replacingOccurrences(of: "`", with: "")
    }

    /// The approval's buttons and their tiers, in the order they lay out: the provider's
    /// offer, else Allow, Deny and Always Allow.
    private var approvalButtons: [(button: PillButton, tier: DecisionTier)] {
        guard let item, item.kind == .approval, !item.isComplete, item.questionnaire == nil else { return [] }
        if item.interaction != nil { return Array(zip(decisionButtons, decisionTiers)) }
        return [(allow, DecisionTier.primary), (deny, .decline), (allowAlways, .secondary)].filter { !$0.button.isHidden }
    }

    static let decisionHeight: CGFloat = 28
    static let decisionRowGap: CGFloat = 6

    /// Lays the approval's buttons out at their own widths, leading edge first: the main
    /// decisions and the quiet ones on one row when all fit; else the quiet ones on a row
    /// of their own; else the standing grants behind More, refusals staying out. Past that,
    /// rows filled in order. No button stretches to the card's width while it has room.
    /// Returns their height.
    private func placeDecisions(width: CGFloat, apply: Bool) -> CGFloat {
        let buttons = approvalButtons
        guard !buttons.isEmpty else {
            if apply { moreDecisions.isHidden = true }
            return 0
        }
        let gap: CGFloat = 8, height = Self.decisionHeight, rowGap = Self.decisionRowGap
        func buttonWidth(_ button: NSButton, tier: DecisionTier) -> CGFloat {
            min(width, max(tier == .secondary ? 44 : 72, ceil(button.fittingSize.width) + (tier == .secondary ? 0 : 4)))
        }
        func rowWidth(_ widths: [CGFloat]) -> CGFloat { widths.reduce(0, +) + gap * CGFloat(max(0, widths.count - 1)) }
        let main = buttons.filter { $0.tier == .primary || $0.tier == .decline }
        let refusals = buttons.filter { $0.tier == .refusal }
        let secondary = buttons.filter { $0.tier == .secondary }
        let mainWidths = main.map { buttonWidth($0.button, tier: $0.tier) }
        let refusalWidths = refusals.map { buttonWidth($0.button, tier: .secondary) }
        let secondaryWidths = secondary.map { buttonWidth($0.button, tier: .secondary) }
        let moreWidth = buttonWidth(moreDecisions, tier: .secondary)
        // The legacy card's Always Allow uses `isHidden` to say whether it is offered, so
        // only offered decisions fold into More; refusals never do.
        let canFold = item?.interaction != nil && secondary.count > 1
        typealias Entry = (view: NSButton, width: CGFloat)
        var rows: [[Entry]]
        var folded = false
        let mainRow: [Entry] = zip(main, mainWidths).map { ($0.button, $1) }
        let refusalRow: [Entry] = zip(refusals, refusalWidths).map { ($0.button, $1) }
        let secondaryRow: [Entry] = zip(secondary, secondaryWidths).map { ($0.button, $1) }
        let more: [Entry] = [(moreDecisions, moreWidth)]
        /// `entries` in rows filled in order, each button at most the card's width.
        func flow(_ entries: [Entry]) -> [[Entry]] {
            var rows: [[Entry]] = [[]]
            for entry in entries {
                let entry = (view: entry.view, width: min(entry.width, width))
                if let last = rows.last, !last.isEmpty, rowWidth(last.map(\.width) + [entry.width]) > width { rows.append([]) }
                rows[rows.count - 1].append(entry)
            }
            return rows
        }
        let quiet = refusalRow + secondaryRow
        if rowWidth(mainWidths + refusalWidths + secondaryWidths) <= width {
            rows = [mainRow + quiet]
        } else if rowWidth(mainWidths) <= width, rowWidth(quiet.map(\.width)) <= width {
            rows = [mainRow, quiet]
        } else if canFold, rowWidth(mainWidths + refusalWidths + [moreWidth]) <= width {
            rows = [mainRow + refusalRow + more]
            folded = true
        } else if canFold, rowWidth(mainWidths) <= width {
            rows = [mainRow] + flow(refusalRow + more)
            folded = true
        } else {
            // Too narrow to pair them as above: rows filled in order, More holding what folds.
            folded = canFold
            rows = flow(mainRow + refusalRow + (canFold ? more : secondaryRow))
        }
        rows.removeAll { $0.isEmpty }
        if apply {
            moreDecisions.isHidden = !folded
            if folded { for entry in secondary { entry.button.isHidden = true; entry.button.frame = .zero } }
            else if item?.interaction != nil { for entry in secondary { entry.button.isHidden = false } }
            var y = decisionsTop
            for row in rows {
                var x = Self.approvalPadding
                for entry in row {
                    entry.view.frame = NSRect(x: x, y: y, width: entry.width, height: height)
                    x += entry.width + gap
                }
                y += height + rowGap
            }
        }
        return CGFloat(rows.count) * height + CGFloat(max(0, rows.count - 1)) * rowGap
    }

    /// The secondary decisions folded into More, as a menu under it.
    private func showMoreDecisions() {
        guard let item = pendingApproval else { return }
        let menu = NSMenu()
        for (decision, tier) in zip(offeredDecisions, decisionTiers) where tier == .secondary {
            let entry = ClosureMenuItem(Self.decisionLabel(decision, item: item)) { [weak self] in
                self?.onApprovalChoice?(item.id, .decision(decision.id))
            }
            entry.toolTip = decision.kind == .allowSession && item.grant != nil ? Self.alwaysAllowHelp(item) : decision.consequence
            menu.addItem(entry)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreDecisions.isFlipped ? moreDecisions.bounds.maxY + 4 : -4), in: moreDecisions)
    }

    /// A request's text with what it asks for, how far an allowance reaches and who asked.
    static func requestText(_ item: AgentChatItem) -> String {
        guard let interaction = item.interaction else { return item.text }
        var lines = [item.text]
        if let summary = interaction.summary, summary != item.text, !item.isComplete { lines.append(summary) }
        if let scope = interaction.scope { lines.append(scope) }
        lines += (interaction.requested ?? []).map { "• " + $0 }
        if let origin = interaction.origin, origin.isChild {
            lines.append("Asked by " + (origin.name.map { "agent " + $0 } ?? "a child agent") + (origin.agentID.map { " (\($0.prefix(40)))" } ?? ""))
        }
        return lines.joined(separator: "\n")
    }

    /// How a request ended, for its settled card.
    static func settledTitle(_ interaction: AgentApprovalRequest?) -> String {
        switch interaction?.outcome {
        case .expired?: "Expired"
        case .resolvedElsewhere?: "Resolved elsewhere"
        case .ended?: "Ended without an answer"
        case .automatic?: "Answered automatically"
        default: "Decision recorded"
        }
    }

    override func setTimestamp(_ date: Date?) {
        timestamp.isHidden = date == nil || (copy.isHidden && item?.kind != .user)
        guard timestampDate != date else { return }
        timestampDate = date
        updateTimestampText()
        updateAccessibility()
    }

    private func updateTimestampText() {
        guard let date = timestampDate else { return }
        let time = AgentTurnTime.moment(date)
        var text = item?.kind == .assistant ? duration.map { AgentTurnTime.duration($0) + " · " + time } ?? time : time
        if item?.kind == .assistant, usage?.stoppedAtLimit == true { text += " · Stopped at a limit" }
        let formatter = DateFormatter()
        formatter.dateStyle = .full
        formatter.timeStyle = .medium
        let tooltip = ([formatter.string(from: date)] + (item?.kind == .assistant ? Self.describe(usage) : [])).joined(separator: "\n")
        guard timestamp.stringValue != text || timestamp.toolTip != tooltip else { return }
        timestamp.stringValue = text
        timestamp.toolTip = tooltip
        needsLayout = true
    }

    /// A turn's usage, a line each: model, tokens, cost and why it stopped.
    static func describe(_ usage: AgentTurnUsage?) -> [String] {
        guard let usage else { return [] }
        func tokens(_ count: Int) -> String { count >= 1000 ? String(format: "%.1fk", Double(count) / 1000) : "\(count)" }
        var lines: [String] = []
        if let model = usage.model { lines.append(model) }
        let counts = [usage.inputTokens.map { tokens($0) + " tokens in" }, usage.outputTokens.map { tokens($0) + " out" }].compactMap { $0 }
        if !counts.isEmpty { lines.append(counts.joined(separator: " · ")) }
        if let cost = usage.costUSD, cost > 0 { lines.append(String(format: "$%.4f", cost)) }
        if let reason = usage.stopReason {
            lines.append("Stopped: " + (usage.stoppedAtLimit ? "reached a limit (\(reason))" : reason.replacingOccurrences(of: "_", with: " ")))
        }
        return lines
    }

    override func themeDidChange() {
        bubble.theme = theme
        changes.theme = theme
        changes.themeDidChange()
        renderText()
    }

    override var findTextViews: [AgentRichTextView] {
        guard item?.kind == .user || item?.kind == .assistant else { return [] }
        return response.textViews
    }

    /// Also expands a collapsed long user message when the match is below its fold.
    override func revealFindText(_ view: AgentRichTextView, range: NSRange) -> Bool {
        let opened = super.revealFindText(view, range: range)
        guard item?.kind == .user, !expandMessage.isHidden, !messageExpanded,
              !isShownWhileCollapsed(range, in: view) else { return opened }
        messageExpanded = true
        renderText()
        onDisclosure?()
        return true
    }

    /// True when `range` lies above the fade of the collapsed message.
    private func isShownWhileCollapsed(_ range: NSRange, in view: AgentRichTextView) -> Bool {
        guard !view.isHiddenOrHasHiddenAncestor, let manager = view.layoutManager, let container = view.textContainer else { return false }
        manager.ensureLayout(for: container)
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = manager.boundingRect(forGlyphRange: glyphs, in: container)
        rect.origin.y += view.textContainerOrigin.y
        return response.convert(rect, from: view).maxY <= Self.collapsedMessageHeight - Self.collapsedMessageFade
    }

    override func captureState() -> AgentTimelineRowState {
        AgentTimelineRowState(expanded: messageExpanded, responseState: response.captureState(), wrappedCodeSections: response.wrappedCodeSections, children: ["changes": changes.captureState()])
    }

    override func restoreState(_ state: AgentTimelineRowState) {
        if messageExpanded != state.expanded {
            messageExpanded = state.expanded
            renderText()
        }
        if let state = state.responseState { response.restoreState(state) }
        else if let wrapped = state.wrappedCodeSections { response.wrappedCodeSections = wrapped }
        changes.restoreState(state.children["changes"] ?? AgentTimelineRowState())
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        let destination = (link as? URL)?.absoluteString ?? (link as? String) ?? ""
        guard let target = AgentResponseLink.parse(destination) else { return true }
        switch target {
        case .fragment(let id): _ = response.openFragment(id); return true
        case .file(let path, let line): onOpenFile?(path, line); return true
        case .external: return false
        }
    }
}

/// Tool entries expose their own disclosure directly, without a second group toggle.
@MainActor
final class AgentActivityRow: AgentTimelineRow {
    private let tool = AgentToolDisclosure(frame: .zero)
    private var item: AgentChatItem?
    var grouped = false { didSet { tool.grouped = grouped } }
    private var expanded = false
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityRoleDescription("tool call")
        addSubview(tool)
        tool.onHeightChanged = { [weak self] in self?.onDisclosure?() }
        tool.onOpenToolDiff = { [weak self] id, activity in self?.onOpenToolDiff?(id, activity) }
        tool.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        tool.onDisclosure = { [weak self] in
            guard let self else { return }
            self.expanded.toggle()
            self.refresh()
            self.onDisclosure?()
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func subagentHandlerDidChange() { tool.onOpenSubagent = onOpenSubagent }
    override func revealForFind() -> Bool {
        guard item?.tool != nil else { return false }
        if !expanded {
            expanded = true
            refresh()
            onDisclosure?()
        }
        return true
    }
    override func update(_ items: [AgentChatItem]) {
        item = items.first
        refresh()
    }
    private func refresh() {
        tool.workspaceRoot = workspaceRoot
        tool.onShowFullOutput = onShowFullOutput
        tool.onRunShellCommand = onRunShellCommand
        tool.fetchAttachment = fetchAttachment
        tool.onPreviewAttachments = onPreviewAttachments
        tool.onHTMLDocument = onHTMLDocument
        if let item {
            tool.update(item, expanded: expanded, theme: theme)
            setAccessibilityLabel(tool.accessibilitySummary)
        }
    }
    override func preferredHeight(for width: CGFloat) -> CGFloat { tool.height(for: width) }
    override func layoutRow(width: CGFloat) { tool.frame = bounds; tool.layoutSubtreeIfNeeded() }
    override func themeDidChange() { tool.refresh(theme: theme) }
    override func captureState() -> AgentTimelineRowState {
        AgentTimelineRowState(toolExpandedIDs: expanded ? Set(item.map { [$0.id] } ?? []) : [],
                              argumentScrollOffset: tool.argumentScrollPosition, scrollOffset: tool.outputScrollPosition)
    }
    override func restoreState(_ state: AgentTimelineRowState) {
        expanded = item.map { state.toolExpandedIDs.contains($0.id) } ?? false
        tool.restoreOutputScrollPosition(state.scrollOffset)
        tool.restoreArgumentScrollPosition(state.argumentScrollOffset)
        refresh()
    }
}

/// How the conversation writes a turn's times.
enum AgentTurnTime {
    /// A running turn, in whole seconds: `40s`, `3m 05s`, `1h 03m 05s`.
    static func seconds(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded(.down))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return String(format: "%dm %02ds", total / 60, total % 60) }
        return String(format: "%dh %02dm %02ds", total / 3600, total % 3600 / 60, total % 60)
    }

    /// A finished turn: `2s`, `3m`, `3m 5s`, `1h`, `1h 3m`. A zero second or minute part
    /// is left out rather than spelled `0s`.
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds).rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return total % 60 == 0 ? "\(total / 60)m" : "\(total / 60)m \(total % 60)s" }
        let minutes = total % 3600 / 60
        return minutes == 0 ? "\(total / 3600)h" : "\(total / 3600)h \(minutes)m"
    }

    /// When a turn ended: the time today, the weekday and time this week, else the date.
    static func moment(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        let time = formatter.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day,
           days > 0, days < 7 {
            formatter.timeStyle = .none
            formatter.setLocalizedDateFormatFromTemplate("EEE")
            return formatter.string(from: date) + " " + time
        }
        formatter.timeStyle = .none
        formatter.dateStyle = .short
        return formatter.string(from: date) + " " + time
    }
}

/// An answer to an approval beyond a plain Allow or Deny.
enum AgentApprovalChoice: Equatable {
    /// One of the decisions the provider offered, by its token.
    case decision(String)
    /// Allow it, and the same tool for the rest of the conversation.
    case allowAlways
    /// Deny it and tell the agent why.
    case denyWithReason
}
