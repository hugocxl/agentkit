import AgentCore
import AppKit

/// A quiet, readable conversation above a bottom-anchored native composer.
@MainActor
final class AgentPaneView: ThemedView {
    let model = AgentTextPopUp(label: "Model")
    let effort = AgentReasoningPopUp(label: "Reasoning effort")
    let plan = AgentPlanButton(frame: .zero)
    let composer = AgentComposerTextView()
    let promptQueue = AgentQueueView(frame: .zero)
    let subagents = AgentSubagentsView(frame: .zero)
    /// The agent's task list: how much is done and the step it is on; pressing it shows the list.
    let taskProgressLine = AgentPanelLine(accessibilityLabel: "Task progress")
    private var taskProgress = AgentTaskProgress()
    let panelScroll = NSScrollView()
    private let panelDocument = AgentPanelDocument()
    var outlinePicker: AgentSearchPicker?
    var outlineSource: [AgentChatItem]?
    var navigationPromptID: String?
    let questions = AgentQuestionView(frame: .zero)
    var citationEnvironmentId: String?
    var citationThreadId: String?
    /// Send, Stop and Dictate share one slot, and only one shows: see `updatePrimaryAction`.
    let send = AgentRoundButton(kind: .send)
    let stop = AgentRoundButton(kind: .stop)
    let contextIndicator = AgentContextIndicator(frame: .zero)
    let microphone = AgentRoundButton(kind: .dictate)
    let attach = AgentIconButton(icon: .plus, label: "Attach files", iconSize: 18)
    /// The model and reasoning effort, chosen together; `model` and `effort` hold the menus.
    private(set) lazy var modelPicker = AgentModelPicker(model: model, effort: effort)
    /// Dictation is authorizing or listening.
    var dictating = false {
        didSet {
            guard dictating != oldValue else { return }
            microphone.active = dictating
            updatePrimaryAction()
        }
    }
    let attachmentStrip = AgentAttachmentStrip(frame: .zero)
    let suggestions = AgentComposerSuggestionsView(frame: .zero)
    let retry = PillButton("Refresh", style: .plain)
    /// Closes a composer notice; errors offer Refresh instead.
    let dismissNotice = AgentIconButton(icon: .close, label: "Dismiss message", iconSize: 12)
    let feedback = NSTextField(wrappingLabelWithString: "")
    /// How the notice card reads: its icon and how strongly its text shows.
    enum NoticeTone: Equatable { case info, progress, warning, danger }
    var noticeTone: NoticeTone = .info { didSet { if noticeTone != oldValue { applyNoticeTone() } } }
    private let noticeIcon = NoticeIcon()
    let transcriptScroll = NSScrollView()
    let composerScroll = NSScrollView()
    let transcript = AgentTranscriptDocument()
    /// The find bar, created the first time Find opens; hidden while closed.
    var findBar: AgentConversationFindBar?
    /// Find's matches while the bar is open; nil when closed, so the transcript does no Find work.
    var findModel: AgentConversationFindModel?
    /// Find's search of archived items not loaded yet.
    var archiveFind = AgentArchiveFindState.idle
    /// The query after each change, empty once Find closes, for the archive search.
    var onFindQuery: ((String) -> Void)?
    /// Loads an archived match's item and selects its first or last occurrence.
    var onRevealArchived: ((AgentArchiveFindHit, Bool) -> Void)?
    /// Stops the archive search where it is.
    var onStopArchiveSearch: (() -> Void)?
    let findHighlighter = AgentConversationFindHighlighter()
    /// Off-screen renders of unmounted messages, so Find counts what the transcript shows.
    let findTexts = AgentConversationFindTextCache()
    /// Cite and Copy, floating above a finished selection in an assistant message.
    let selectionToolbar = AgentSelectionToolbar(frame: .zero)
    /// The quotation currently highlighted after following a citation.
    var citationHighlight: [(view: AgentRichTextView, range: NSRange)] = []
    var citationHighlightGeneration: UInt64 = 0
    /// Reports a failed conversation action, such as an unavailable citation or HTML document.
    var onActionError: ((String) -> Void)?
    /// The conversation as last rendered.
    private(set) var snapshot: AgentChatSnapshot?
    /// The typed services the conversation body and its controls call.
    let actions = AgentConversationActions()
    private var noticeStack: NoticeStack?
    /// The conversation's own notices, for a host and window that show none; made on first use.
    func ownNotices() -> NoticeStack {
        if let noticeStack { return noticeStack }
        let stack = NoticeStack(frame: bounds)
        stack.theme = theme
        stack.autoresizingMask = [.width, .height]
        addSubview(stack)
        noticeStack = stack
        return stack
    }
    /// Pull-request previews, file metadata and template actions of assistant links.
    let linkServices = AgentConversationLinkServices()
    /// Images, video and audio of assistant Markdown, cached for this conversation.
    let mediaLoader = AgentMediaLoader()

    private let composerCard = AgentSurfaceCard(.composer)
    /// Errors and status notes, in a glass card just above the composer.
    private let notice = AgentSurfaceCard(.panel)
    private let emptyTitle = makeLabel("What can I help with?", font: AppFont.system(21, weight: .medium))
    private let emptyDetail = makeLabel("Ask a question or make something new.", font: AppFont.body)
    /// Why a new conversation has no provider to start with: none added in the agent settings, or every one turned off.
    enum ProviderGap: Equatable { case noneAdded, allOff }
    /// Shown, with its button, in place of the composer of a new conversation that has no provider to start with.
    var providerGap: ProviderGap? { didSet { if providerGap != oldValue { needsLayout = true } } }
    let configureProviders = PillButton("Add Provider…", style: .primary)
    /// What the agent waits for; pressing it scrolls to the request.
    private let activity = AgentPanelLine(accessibilityLabel: "Agent activity")
    private var busy = false
    private var activityStatus: AgentChatStatus = .idle
    private var submitting = false
    private var renderedItems: [AgentChatItem] = []
    private var renderedTurns: [AgentChatTurn] = []
    private var renderedOmitted = 0
    private var renderedVisibility = AgentToolCallVisibility.all
    /// How much of the agent's work shows; follows `AgentToolCallVisibility.current` unless a host sets it.
    var toolCallVisibility = AgentToolCallVisibility.current {
        didSet { if toolCallVisibility != oldValue { showItemsAgain() } }
    }

    /// Renders the last conversation again after what it shows changed, such as Find opening.
    func showItemsAgain() {
        if let snapshot { render(snapshot) }
    }
    private var lastViewportWidth: CGFloat = 0
    /// The view follows one of three ways: the live end (`followingEnd`), a prompt just sent
    /// held near the top while its answer grows below it (`anchoredPromptID`), or wherever
    /// the reader scrolled.
    private var followingEnd = true
    /// The user message of the turn just sent, held `promptAnchorInset` below the top of the
    /// view until the reader scrolls, so an answer reads from its start, not its newest line.
    private(set) var anchoredPromptID: String?
    /// The document height the end space pads to, so the answer grows into the blank room
    /// below the anchored prompt instead of moving it; nil once the content reaches it.
    private var paddedHeight: CGFloat?
    static let promptAnchorInset: CGFloat = 24
    /// When a conversation was first shown, so the end button doesn't flash while it settles.
    private var sessionShownAt = Date.distantPast
    private var pendingEndButton: DispatchWorkItem?
    private var scrollMutationDepth = 0
    private var boundsObserver: NSObjectProtocol?
    private let endButton = AgentEndButton()
    private var paneDropActive = false
    private var composerDropActive = false
    private(set) var isHighlightingAttachmentDrop = false
    var onDropHighlightChange: ((Bool) -> Void)?
    var onApproval: ((String, Bool) -> Void)?
    var onApprovalChoice: ((String, AgentApprovalChoice) -> Void)? {
        didSet { transcript.onApprovalChoice = { [weak self] id, choice in self?.onApprovalChoice?(id, choice) } }
    }
    var onRunShellCommand: ((String) -> Void)? { didSet { transcript.onRunShellCommand = onRunShellCommand } }
    var onOpenAttachment: ((String, AgentChatAttachmentDescriptor, Bool) -> Void)? { didSet { transcript.onOpenAttachment = onOpenAttachment } }
    var fetchAttachment: AgentAttachmentCache.Fetch? { didSet { transcript.fetchAttachment = fetchAttachment } }
    var onPreviewAttachments: ((String, [AgentChatAttachmentDescriptor], Int) -> Void)? { didSet { transcript.onPreviewAttachments = onPreviewAttachments } }
    var onOpenFile: ((String, Int?) -> Void)?
    /// Loads archived items above the oldest shown; nil hides the button.
    var onLoadEarlier: (() -> Void)? {
        didSet { transcript.onEarlier = onLoadEarlier == nil ? nil : { [weak self] in self?.onLoadEarlier?() } }
    }
    /// Where a new conversation works, such as “Tab on main”, for the empty state.
    var workspaceDescription: (() -> String?)?
    var workspaceRoot: String? {
        didSet {
            transcript.workspaceRoot = workspaceRoot
            linkServices.workspaceRoot = workspaceRoot
        }
    }
    var onOpenToolDiff: ((String, AgentToolActivity) -> Void)?
    var onOpenCheckpoint: ((String, String?) -> Void)?
    /// Opens the steps of the agent a transcript's Agent tool row started.
    var onOpenSubagent: ((String) -> Void)? { didSet { transcript.onOpenSubagent = onOpenSubagent } }
    /// Puts a user message's text in the composer as a new prompt.
    var onEditPrompt: ((AgentChatItem) -> Void)? { didSet { transcript.onEditPrompt = onEditPrompt } }
    /// Opens a conversation forked from before a user message.
    var onForkPrompt: ((AgentChatItem) -> Void)? { didSet { transcript.onForkPrompt = onForkPrompt } }
    /// Reverts a turn's changed files, all or some.
    var onRevert: ((AgentTurnCheckpoint, [String]?) -> Void)? { didSet { transcript.onRevert = onRevert } }
    /// Records a turn's file changes again after recording them failed.
    var onRetryCheckpoint: ((String) -> Void)? { didSet { transcript.onRetryCheckpoint = onRetryCheckpoint } }
    var onShowFullOutput: ((String) -> Void)? { didSet { transcript.onShowFullOutput = onShowFullOutput } }
    /// Copies the whole conversation as Markdown.
    var onCopyConversation: (() -> Void)?
    /// Opens a new conversation in place of one that ended.
    let newConversation = PillButton("New Conversation", style: .plain)
    /// Submits the failed or stopped turn's prompt again as a new prompt.
    let retryTurn = PillButton("Retry", style: .plain)
    /// Asks the owning backend to send a usage-limited turn's prompt again at the reset time, or cancels that.
    let resumeAtReset = PillButton("Resume at Reset", style: .plain)
    static var readableWidth: CGFloat { AgentStyle.current.spacing.readableWidth }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        actions.surface = self
        transcript.onReplyResponse = { [weak self] item in _ = self?.replyToResponse(item) }
        transcript.conversationMenu = { [weak self] in self?.conversationMenuItems() ?? [] }
        configureLinkServices()
        transcriptScroll.drawsBackground = false
        transcriptScroll.hasVerticalScroller = true
        transcriptScroll.autohidesScrollers = true
        transcriptScroll.scrollerStyle = .overlay
        transcriptScroll.documentView = transcript
        transcriptScroll.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: transcriptScroll.contentView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.didScroll() }
        }
        transcript.onOpenToolDiff = { [weak self] id, activity in self?.onOpenToolDiff?(id, activity) }
        transcript.onOpenCheckpoint = { [weak self] id, path in self?.onOpenCheckpoint?(id, path) }
        transcript.onApproval = { [weak self] id, allow in self?.onApproval?(id, allow) }
        transcript.onOpenFile = { [weak self] path, line in self?.onOpenFile?(path, line) }
        transcript.onHTMLDocument = { [weak self] action, reference in self?.performHTMLDocument(action, reference) }
        transcript.writeProjectFile = { [weak self] path, contents, cwd in
            guard let self else { throw ModelError("The conversation was closed.") }
            return try await self.actions.writeProjectFile(path, contents: contents, cwd: cwd)
        }
        transcript.onOpenCitation = { [weak self] citation in self?.openCitation(citation) }
        transcript.onDisclosure = { [weak self] in
            guard let self else { return }
            // A disclosure is deliberate navigation, not a reason to jump to the end.
            self.followingEnd = false
            self.preserveScroll {
                self.transcript.reflow(viewportWidth: self.transcriptScroll.contentSize.width)
            }
        }

        composer.isRichText = false
        composer.importsGraphics = false
        composer.allowsUndo = true
        composer.font = AppFont.system(14, weight: .light)
        composer.drawsBackground = false
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.isAutomaticDashSubstitutionEnabled = false
        composer.isAutomaticTextReplacementEnabled = false
        composer.isVerticallyResizable = true
        composer.isHorizontallyResizable = false
        composer.autoresizingMask = [.width]
        composer.textContainer?.widthTracksTextView = true
        composer.textContainer?.lineFragmentPadding = 0
        composer.textContainerInset = NSSize(width: 4, height: 6)
        composer.minSize = .zero
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        composer.setAccessibilityLabel("Message to agent")
        composer.setAccessibilityHelp("Ask anything. Return sends; Shift-Return adds a new line; Shift-Tab toggles plan mode.")
        composer.onEdit = { [weak self] in self?.refreshComposer() }
        composer.onOpenCitation = { [weak self] citation in self?.openCitation(citation) }
        composer.onPasteContext = { [weak self] pasteboard in self?.pasteContextFragment(from: pasteboard) ?? false }
        composer.onAttachmentDropHighlightChange = { [weak self] active in
            guard let self else { return }
            self.composerDropActive = active
            self.updateAttachmentDropHighlight()
        }
        composerScroll.documentView = composer
        composerScroll.drawsBackground = false
        composerScroll.hasVerticalScroller = true
        composerScroll.autohidesScrollers = true
        composerScroll.scrollerStyle = .overlay
        plan.isHidden = true
        plan.setAccessibilityLabel("Disable plan mode")
        plan.toolTip = "Plan mode · Shift-Tab to toggle"
        attach.toolTip = "Attach files or drop them anywhere in the pane"
        // The pop-ups keep the menus and selection; the combined picker presents them.
        model.isHidden = true
        effort.isHidden = true
        attach.filled = true
        for child in [composerScroll, attachmentStrip, attach, plan, model, effort, modelPicker, contextIndicator, microphone, send, stop] {
            composerCard.addSubview(child)
            // This surface uses measured frames: controls must not bring their own size constraints.
            child.translatesAutoresizingMaskIntoConstraints = true
        }
        stop.isHidden = true
        model.toolTip = "Choose the provider and model for the next message"
        effort.toolTip = "Choose the reasoning effort for the next message"
        activity.onPress = { [weak self] in self?.revealPendingRequest() }
        NotificationCenter.default.addObserver(self, selector: #selector(textScaleDidChange), name: .agentTextScaleDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(toolCallVisibilityDidChange), name: .agentToolCallVisibilityDidChange, object: nil)
        feedback.font = AppFont.body
        feedback.isSelectable = true
        // Wraps, then truncates its last line; the tooltip keeps the whole message.
        feedback.maximumNumberOfLines = Self.noticeMaximumLines
        feedback.lineBreakMode = .byWordWrapping
        feedback.cell?.truncatesLastVisibleLine = true
        noticeIcon.glyphSize = AgentPanelMetrics.glyphSize
        for child in [noticeIcon, feedback, retry, retryTurn, resumeAtReset, newConversation, dismissNotice] as [NSView] {
            notice.addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = true
        }
        notice.isHidden = true
        for label in [emptyTitle, emptyDetail] {
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = true
        }
        emptyDetail.maximumNumberOfLines = 3
        emptyDetail.lineBreakMode = .byWordWrapping
        emptyDetail.cell?.wraps = true
        configureProviders.translatesAutoresizingMaskIntoConstraints = true
        configureProviders.isHidden = true
        // Suggestions sit behind the composer card so their lower edge tucks under it.
        // The transcript scrolls under everything that floats over its lower edge.
        for child in [transcriptScroll, emptyTitle, emptyDetail, configureProviders, endButton, suggestions, composerCard, notice, panelScroll, activity] {
            addSubview(child)
        }
        panelScroll.documentView = panelDocument
        panelScroll.drawsBackground = false
        panelScroll.hasVerticalScroller = true
        panelScroll.autohidesScrollers = true
        panelScroll.scrollerStyle = .overlay
        for panel in [subagents, promptQueue, questions, taskProgressLine] as [NSView] {
            panel.translatesAutoresizingMaskIntoConstraints = true
            panelDocument.addSubview(panel)
        }
        questions.onResize = { [weak self] duration in self?.resizePanels(duration: duration) }
        taskProgressLine.onPress = { [weak self] in
            guard let self, let id = self.taskProgress.target else { return }
            self.reveal(.item(id))
        }
        retry.isHidden = true
        retryTurn.isHidden = true
        resumeAtReset.isHidden = true
        newConversation.isHidden = true
        dismissNotice.isHidden = true
        suggestions.isHidden = true
        selectionToolbar.isHidden = true
        selectionToolbar.onCite = { [weak self] in self?.citeSelection() }
        selectionToolbar.onCopy = { [weak self] in self?.copySelection() }
        addSubview(selectionToolbar)
        registerForDraggedTypes(AgentAttachmentPasteboard.types)
        endButton.onPress = { [weak self] in self?.scrollToEnd() }
        endButton.isHidden = true
        retry.translatesAutoresizingMaskIntoConstraints = true
        themeDidChange()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

    override func layout() {
        if lastViewportWidth != bounds.width { hideSelectionToolbar() }
        let anchor = captureScrollAnchor()
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        let width = max(0, min(Self.readableWidth, bounds.width - 32))
        let left = floor((bounds.width - width) / 2)
        updatePrimaryAction()
        let editorX: CGFloat = 14
        let editorWidth = max(1, width - editorX * 2)
        composerScroll.frame.size.width = editorWidth
        composer.frame.size.width = editorWidth
        if let container = composer.textContainer { composer.layoutManager?.ensureLayout(for: container) }
        let usedHeight = composer.layoutManager.flatMap { manager in
            composer.textContainer.map { manager.usedRect(for: $0).height }
        } ?? 0
        let editorHeight = min(questions.isHidden ? 164 : 80, max(44, ceil(usedHeight) + 12))
        let attachmentHeight: CGFloat = attachmentStrip.hasAttachments ? 76 : 0
        let editorTop: CGFloat = attachmentHeight > 0 ? 10 + attachmentHeight : 10
        let controlsTop = editorTop + editorHeight + 2
        layoutComposerControls(width: width, top: controlsTop)
        let cardHeight = controlsTop + Self.controlSize + AgentComposerMetrics.padding
        let empty = isEmptyConversation
        let showNoProviders = empty && providerGap != nil
        let cardY = empty ? floor((bounds.height - cardHeight) / 2) + 40 : bounds.height - 12 - cardHeight
        let restingChanged = laidOutEmpty.map { $0 != empty } ?? false
        laidOutEmpty = empty
        let previousCard = composerCard.frame
        composerCard.isHidden = showNoProviders
        composerCard.frame = NSRect(x: left, y: max(0, cardY), width: width, height: cardHeight)
        if restingChanged { animateRestingChange(toEmpty: empty, from: previousCard) }
        attachmentStrip.frame = NSRect(x: editorX, y: 8, width: editorWidth, height: attachmentHeight)
        attachmentStrip.isHidden = attachmentHeight == 0
        composerScroll.frame = NSRect(x: editorX, y: editorTop, width: editorWidth, height: editorHeight)
        composer.frame.size.height = max(editorHeight, ceil(usedHeight) + 12)
        emptyTitle.isHidden = !empty
        emptyDetail.isHidden = !empty
        configureProviders.isHidden = !showNoProviders
        if showNoProviders {
            let none = providerGap == .noneAdded
            let title = none ? "Add a coding agent to get started" : "Every provider is off"
            let detail = none ? "Connect Claude Code, Codex or another agent, with as many accounts as you need."
                : "Turn one on in Agent Settings to start a conversation."
            let action = none ? "Add Provider…" : "Open Agent Settings…"
            if configureProviders.title != action { configureProviders.title = action }
            if emptyTitle.stringValue != title { emptyTitle.stringValue = title }
            if emptyDetail.stringValue != detail { emptyDetail.stringValue = detail }
            emptyDetail.toolTip = nil
            let buttonSize = configureProviders.fittingSize
            let detailHeight = min(60, max(20, ceil(emptyDetail.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 60)).height ?? 20)))
            let blockHeight: CGFloat = 28 + 8 + detailHeight + 18 + buttonSize.height
            let blockTop = floor((bounds.height - blockHeight) / 2)
            emptyTitle.frame = NSRect(x: left, y: blockTop, width: width, height: 28)
            emptyDetail.frame = NSRect(x: left, y: blockTop + 36, width: width, height: detailHeight)
            configureProviders.frame = NSRect(x: floor((bounds.width - buttonSize.width) / 2),
                                              y: emptyDetail.frame.maxY + 18, width: buttonSize.width, height: buttonSize.height)
        } else {
            if empty {
                let title = "What can I help with?"
                if emptyTitle.stringValue != title { emptyTitle.stringValue = title }
                let place = workspaceDescription?() ?? ""
                let detail = place.isEmpty ? "Ask a question or make something new." : "Ask a question or make something new in \(place)."
                if emptyDetail.stringValue != detail { emptyDetail.stringValue = detail }
                emptyDetail.toolTip = "Type / for commands, @ for files, or /resume to continue a past conversation."
            }
            let detailHeight = min(60, max(20, ceil(emptyDetail.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 60)).height ?? 20)))
            emptyDetail.frame = NSRect(x: left, y: composerCard.frame.minY - 28 - detailHeight, width: width, height: detailHeight)
            emptyTitle.frame = NSRect(x: left, y: emptyDetail.frame.minY - 34, width: width, height: 28)
        }

        // Glass cards stack above the composer, each the composer's width: a notice,
        // then questions, then the queue, then running agents, then task progress, then
        // what the agent waits for.
        let gap = AgentPanelMetrics.gap
        var top = composerCard.frame.minY
        let noticeText = feedback.stringValue
        notice.isHidden = noticeText.isEmpty && retry.isHidden && retryTurn.isHidden && newConversation.isHidden
        if !notice.isHidden {
            top -= gap + layoutNotice(text: noticeText, width: width)
            notice.frame.origin = NSPoint(x: left, y: top)
        }
        let activityHeight: CGFloat = activity.isHidden ? 0 : AgentPanelMetrics.compactHeight
        let panelBudget = max(0, top - activityHeight - 64)
        let otherPanels: [(NSView, CGFloat)] = [
            (taskProgressLine, taskProgressLine.isHidden ? 0 : AgentPanelMetrics.compactHeight),
            (subagents, subagents.isHidden ? 0 : subagents.preferredHeight),
            (promptQueue, promptQueue.isHidden ? 0 : promptQueue.preferredHeight)
        ]
        // The questions take the room the cards above them leave, so their footer with
        // Submit and Cancel stays on screen and the questions scroll inside their card.
        let otherHeight = otherPanels.reduce(CGFloat(0)) { $1.1 > 0 ? $0 + $1.1 + gap : $0 }
        let questionHeight = questions.isHidden ? 0 : min(questions.preferredHeight(for: width), max(160, panelBudget - otherHeight))
        let panels = otherPanels + [(questions as NSView, questionHeight)]
        var panelY: CGFloat = 0
        for (panel, height) in panels {
            guard height > 0 else { panel.frame = .zero; continue }
            if panelY > 0 { panelY += gap }
            panel.frame = NSRect(x: 0, y: panelY, width: width, height: height)
            panelY += height
        }
        let panelHeight = min(panelY, panelBudget)
        panelScroll.isHidden = panelHeight == 0
        if panelHeight > 0 { top -= gap + panelHeight }
        panelScroll.frame = NSRect(x: left, y: top, width: width, height: panelHeight)
        panelDocument.frame = NSRect(x: 0, y: 0, width: width, height: panelY)
        if activityHeight > 0 {
            top -= gap + activityHeight
            activity.frame = NSRect(x: left, y: top, width: width, height: activityHeight)
        }
        // The conversation runs under the floating cards and ends where the composer does;
        // its last row can scroll clear of the topmost card.
        let transcriptHeight = empty ? bounds.height : composerCard.frame.maxY
        transcriptScroll.frame = NSRect(x: 0, y: 0, width: bounds.width, height: transcriptHeight)
        transcript.bottomInset = empty ? 0 : max(0, transcriptHeight - top + 12)
        transcript.reflow(viewportWidth: transcriptScroll.contentSize.width)
        if followingEnd || lastViewportWidth == 0 { scrollToEnd() }
        else if !holdAnchoredPrompt() {
            consumeEndSpace()
            restoreScrollAnchor(anchor)
        }
        // The find bar overlays the transcript's top edge, so opening it never moves the text.
        findBar?.frame = NSRect(x: 0, y: 0, width: bounds.width, height: AgentConversationFindBar.height)
        endButton.frame = NSRect(x: floor((bounds.width - 126) / 2), y: max(0, top - 40), width: 126, height: 28)
        updateEndButton()
        let suggestionTop = max(0, composerCard.frame.minY + AgentComposerSuggestionsView.tuck - suggestions.preferredHeight)
        let suggestionWidth = floor(width * 0.9)
        suggestions.frame = NSRect(x: left + floor((width - suggestionWidth) / 2), y: suggestionTop,
                                   width: suggestionWidth, height: composerCard.frame.minY + AgentComposerSuggestionsView.tuck - suggestionTop)
        lastViewportWidth = bounds.width
        restorePendingPosition()
        super.layout()
    }

    /// Whether the last layout drew the empty conversation, to tell when the composer moves
    /// between its centered place under the greeting and its resting place at the bottom.
    private var laidOutEmpty: Bool?

    /// The composer glides between the greeting and the bottom edge as the first prompt is
    /// sent, and the greeting fades, rather than both jumping. Only a change the person
    /// caused moves: opening or switching conversations lands in place.
    private func animateRestingChange(toEmpty: Bool, from previous: NSRect) {
        let style = theme.interface.animationStyle
        guard window != nil, previous.width > 0, !isSettlingSession else { return }
        InterfaceMotion.animate(composerCard, from: previous, style: style)
        for label in [emptyTitle, emptyDetail] {
            if toEmpty { InterfaceMotion.animate(label, from: nil, style: style) }
            else {
                // The labels hide in this layout; a snapshot of them fades in their place.
                label.isHidden = false
                InterfaceMotion.dismiss(label, style: style)
            }
        }
    }

    /// Lays the pane out again after the questions changed height. With a duration, only
    /// the floating cards move from their old frames to their new ones, so the transcript
    /// never animates.
    private func resizePanels(duration: TimeInterval) {
        let cards: [NSView] = [panelScroll, panelDocument, subagents, promptQueue, questions, taskProgressLine, activity, endButton]
        let before = cards.map(\.frame)
        needsLayout = true
        layoutSubtreeIfNeeded()
        let after = cards.map(\.frame)
        // Panels of a conversation that just opened land in place; only changes in it move.
        guard duration > 0, window != nil, before != after, !isSettlingSession else { return }
        for (card, frame) in zip(cards, before) { card.frame = frame }
        questions.needsLayout = true
        questions.layoutSubtreeIfNeeded()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
            context.allowsImplicitAnimation = true
            for (card, frame) in zip(cards, after) { card.frame = frame }
            questions.needsLayout = true
            questions.layoutSubtreeIfNeeded()
        }
    }

    private static let controlSize = AgentComposerMetrics.controlHeight
    /// The notice wraps to this many lines before truncating; its tooltip keeps the rest.
    private static let noticeMaximumLines = 3
    private static let noticeMinimumHeight = AgentPanelMetrics.compactHeight
    private static let noticeIconSide = AgentPanelMetrics.iconSide
    /// The notice's icon sits in the other panels' icon column.
    private static let noticeInset = AgentPanelMetrics.inset + AgentPanelMetrics.iconX
    private static let noticeControlHeight: CGFloat = 24
    /// The height of one line of the notice's text, as its label lays it out.
    private static let noticeLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: AppFont.body))

    /// Lays out the notice card's contents for `width`, sizes the card and returns its height.
    /// The icon sits on the first line; the buttons stay centered however many lines wrap.
    private func layoutNotice(text: String, width: CGFloat) -> CGFloat {
        // One action at a time: Refresh for errors, else Retry for a failed turn, else New Conversation.
        let action = !retry.isHidden ? retry : !retryTurn.isHidden ? retryTurn : newConversation
        let resumes = action === retryTurn && !action.isHidden && !resumeAtReset.isHidden
        let controlGap: CGFloat = 6
        var controls: [(view: NSView, width: CGFloat)] = []
        if !dismissNotice.isHidden { controls.append((dismissNotice, Self.noticeControlHeight)) }
        if !action.isHidden { controls.append((action, ceil(action.fittingSize.width))) }
        // Resume at Reset is the one optional button: it goes when it would push past the card.
        let resumeWidth = resumes ? ceil(resumeAtReset.fittingSize.width) : 0
        let required = controls.reduce(8 + Self.noticeInset) { $0 + $1.width + controlGap }
        if resumes, required + resumeWidth + controlGap <= width { controls.append((resumeAtReset, resumeWidth)) }
        else { resumeAtReset.frame = .zero }
        // Buttons line up from the trailing edge; text keeps a wider gap from them than
        // they keep from each other, and the card's own inset when nothing follows it.
        var trailing = width - 8
        for control in controls {
            trailing -= control.width
            control.view.frame = NSRect(x: trailing, y: 0, width: control.width, height: Self.noticeControlHeight)
            trailing -= controlGap
        }
        let textRight = controls.isEmpty ? width - Self.noticeInset : trailing + controlGap - 12
        let font = AppFont.body
        let lineHeight = Self.noticeLineHeight
        let textX = AgentPanelMetrics.inset + AgentPanelMetrics.textX
        let textWidth = max(0, textRight - textX)
        var lines = 0
        if !text.isEmpty, textWidth >= 24 {
            let measured = (text as NSString).boundingRect(
                with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font]).height
            lines = min(Self.noticeMaximumLines, max(1, Int((measured / lineHeight).rounded())))
        }
        // Too narrow for any text, the card keeps its buttons and the tooltip keeps the message.
        feedback.isHidden = lines == 0
        noticeIcon.isHidden = lines == 0
        let textHeight = CGFloat(max(lines, 1)) * lineHeight
        let height = max(Self.noticeMinimumHeight, textHeight + 24)
        notice.frame.size = NSSize(width: width, height: height)
        let textY = floor((height - textHeight) / 2)
        // A label's cell insets its text by 2 points on each side, as the other panels'
        // labels do, so the text lines up with theirs; the frame keeps the measured width.
        feedback.frame = NSRect(x: textX, y: textY, width: textWidth + 4, height: textHeight)
        // The card is flipped, so the first line is the top one.
        let firstLineMid = textY + lineHeight / 2
        noticeIcon.frame = NSRect(x: Self.noticeInset, y: round(firstLineMid - Self.noticeIconSide / 2),
                                  width: Self.noticeIconSide, height: Self.noticeIconSide)
        // On one line the buttons center with the icon; once the text wraps, on the card.
        let controlMid = lines > 1 ? height / 2 : firstLineMid
        for control in controls {
            control.view.frame.origin.y = round(controlMid - Self.noticeControlHeight / 2)
        }
        return height
    }

    /// The notice's icon and text color follow its tone: errors and warnings read at full strength.
    private func applyNoticeTone() {
        switch noticeTone {
        case .info:
            noticeIcon.icon = .icon(.info)
            noticeIcon.color = theme.fgDim
        case .progress:
            noticeIcon.icon = .spinner
            noticeIcon.color = theme.fgDim
        case .warning:
            noticeIcon.icon = .icon(.triangleAlert)
            noticeIcon.color = theme.warning
        case .danger:
            noticeIcon.icon = .icon(.circleAlert)
            noticeIcon.color = theme.danger
        }
        feedback.textColor = noticeTone == .warning || noticeTone == .danger ? theme.fg : theme.fgMuted
    }

    /// Nothing sent, queued or running yet: the composer sits centered under a greeting.
    private var isEmptyConversation: Bool {
        (snapshot?.items.isEmpty ?? true) && (snapshot?.queuedPrompts?.isEmpty ?? true) && !submitting && activityStatus == .idle
    }

    /// One action at a time: dictating offers only finishing it; a draft offers only Send
    /// (it queues while the agent works), so stopping first takes sending or clearing the
    /// draft; then Stop while the agent works, else Dictate.
    func updatePrimaryAction() {
        let hasDraft = !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachmentStrip.hasAttachments
        // While a submission is in flight its draft is still shown, but the slot offers Stop.
        let showSend = hasDraft && !dictating && !submitting
        let showStop = busy && !dictating && !showSend
        send.isHidden = !showSend
        stop.isHidden = !showStop
        microphone.isHidden = showSend || showStop
    }

    /// Lays out the composer's single control row at `top`: attach and the plan chip on
    /// the left; usage, the model picker and the primary action on the right.
    private func layoutComposerControls(width: CGFloat, top: CGFloat) {
        let padding = AgentComposerMetrics.padding, size = Self.controlSize, gap: CGFloat = 6
        let action = NSRect(x: width - padding - size, y: top, width: size, height: size)
        for button in [send, stop, microphone] { button.frame = action }
        var right = action.minX - gap
        // Usage stays out of the way until the context window is half full, then joins
        // the model picker as the trailing side of one split capsule.
        contextIndicator.isHidden = (contextIndicator.fractionUsed ?? 0) < 0.5
        modelPicker.segment = contextIndicator.isHidden ? .whole : .leading
        contextIndicator.segment = .trailing
        if !contextIndicator.isHidden {
            let usageWidth = size + 4
            right -= usageWidth
            contextIndicator.frame = NSRect(x: right, y: top, width: usageWidth, height: size)
        }
        var x = padding
        attach.frame = NSRect(x: x, y: top, width: size, height: size)
        if !attach.isHidden { x += size + gap }
        if !plan.isHidden {
            let planWidth = plan.intrinsicContentSize.width
            plan.frame = NSRect(x: x, y: top, width: planWidth, height: size)
            x += planWidth + gap
        }
        let pickerWidth = max(0, min(modelPicker.intrinsicContentSize.width, right - x))
        modelPicker.frame = NSRect(x: right - pickerWidth, y: top, width: pickerWidth, height: size)
    }

    /// Call after programmatic draft edits; user edits already call this through the text view.
    func refreshComposer() {
        composer.needsDisplay = true
        needsLayout = true
        modelPicker.refresh()
    }

    private func updateAttachmentDropHighlight() {
        let active = paneDropActive || composerDropActive
        guard active != isHighlightingAttachmentDrop else { return }
        isHighlightingAttachmentDrop = active
        onDropHighlightChange?(active)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Anywhere in the pane takes a drop, not just the composer.
        guard canAcceptDrop(sender) else {
            paneDropActive = false
            updateAttachmentDropHighlight()
            return []
        }
        paneDropActive = true
        updateAttachmentDropHighlight()
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        paneDropActive = false
        updateAttachmentDropHighlight()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        paneDropActive = false
        updateAttachmentDropHighlight()
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool { canAcceptDrop(sender) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer {
            paneDropActive = false
            updateAttachmentDropHighlight()
        }
        guard canAcceptDrop(sender) else { return false }
        return performDrop(sender)
    }

    /// The controller owns enabled states and actions; the surface presents honest activity.
    /// The conversation retains its working indicator through tool work and assistant streaming.
    func setActivity(status: AgentChatStatus, submitting: Bool) {
        let changed = activityStatus != status || self.submitting != submitting
        activityStatus = status
        self.submitting = submitting
        let busy = submitting || status == .working || status == .waiting || snapshot?.hasActiveQueue == true
        self.busy = busy
        updatePrimaryAction()
        // Only a wait on the user earns a card; sending and working show in the
        // conversation and the stop button, so a send never flashes one.
        let hidden = activity.isHidden
        let answering = snapshot?.items.contains { $0.questionnaire != nil && !$0.isComplete } == true
        activity.show(status != .waiting ? nil : answering ? "Waiting for your answers" : "Waiting for approval",
                      detail: status != .waiting ? nil : answering ? "The questions are below" : "Click to see the request",
                      icon: .icon(.hand), tone: .accent)
        guard changed || hidden != activity.isHidden else { return }
        needsLayout = true
    }

    /// Binds assistant link enrichments to this conversation's actions.
    private func configureLinkServices() {
        let actions = actions
        transcript.linkServices = linkServices
        linkServices.pullRequests.fetch = { raw in
            guard let url = URL(string: raw) else { throw ModelError("This is not a pull-request link.") }
            return try await actions.pullRequestPreview(url)
        }
        linkServices.fileMetadata.fetch = { path in try await actions.filesystemMetadata([path]).first ?? nil }
        linkServices.mediaLoader = mediaLoader
        mediaLoader.workspaceMedia = { path in try await actions.workspaceMedia(path) }
        linkServices.previewMedia = { gallery, index in
            do { try actions.previewMarkdownMedia(gallery, index: index) }
            catch { Log.app.error("Previewing assistant media failed: \(error.message, privacy: .public)") }
        }
        linkServices.playMedia = { [weak self] media in
            Task { @MainActor in
                do { try await actions.playMarkdownMedia(media) }
                catch { self?.onActionError?(error.localizedDescription) }
            }
        }
        linkServices.openLink = { [weak self] destination in
            Task { @MainActor in
                do { try await actions.openLink(destination) }
                catch {
                    Log.app.error("Opening a conversation link failed: \(error.message, privacy: .public)")
                    self?.reportActionError(error)
                }
            }
        }
        linkServices.copyText = { text in try actions.copy(text: text) }
        linkServices.useTemplate = { [weak self] template in
            do {
                let draft = try actions.composerPrompt()
                try actions.useArtifactTemplate(String(template.appending(to: draft).dropFirst(draft.count)), expectedPrompt: draft)
            } catch {
                Log.app.error("Using an artifact template failed: \(error.message, privacy: .public)")
                self?.reportActionError(error)
            }
        }
        linkServices.openFile = { [weak self] target in
            do { try actions.openEditor(target.editorTarget) }
            catch {
                Log.app.error("Opening a file link failed: \(error.message, privacy: .public)")
                self?.reportActionError(error)
            }
        }
        linkServices.isLocalProject = { actions.isLocalProject }
        linkServices.performLinkAction = { [weak self] item, target in self?.performLinkAction(item, target: target) }
        transcript.onOpenThread = { [weak self] link in self?.openThread(link) }
        linkServices.onPullRequestHostsChanged = { [weak self] in
            guard let self else { return }
            self.transcript.linkServicesDidChange()
            self.preserveScroll { self.transcript.reflow(viewportWidth: self.transcriptScroll.contentSize.width) }
        }
    }

    /// `itemsUnchanged` says the items are those last rendered, as an incremental read
    /// that changed no item reports, so the transcript skips comparing them, and
    /// `unchangedLead` says how many leading items are, so it compares only the rest.
    func render(_ snapshot: AgentChatSnapshot, itemsUnchanged: Bool = false, unchangedLead: Int = 0) {
        let sameSession = self.snapshot?.session == snapshot.session
        // Find searches everything, so hidden work shows while it is open.
        let visibility = findModel == nil ? toolCallVisibility : .all
        let shown = visibility.filter(snapshot.items, turns: snapshot.turns ?? [])
        if !sameSession {
            rememberPosition()
            pendingPosition = Self.positions.read(snapshot.session)
            // Another conversation opens at its end unless it was left elsewhere.
            followingEnd = true
            navigationPromptID = nil
            // Switching conversations in place settles before anything animates.
            if self.snapshot != nil { sessionShownAt = Date() }
            releasePromptAnchor()
        } else if followingEnd, !itemsUnchanged || visibility != renderedVisibility, let prompt = newlySentPrompt(in: shown) {
            // A turn sent while the live end was followed reads from its prompt down.
            anchoredPromptID = prompt
            followingEnd = false
        }
        self.snapshot = snapshot
        taskProgress.update(snapshot)
        let progressHidden = taskProgressLine.isHidden
        taskProgressLine.show(taskProgress.target == nil ? nil : taskProgress.title, detail: taskProgress.step,
                              icon: .progress(taskProgress.fraction), tone: taskProgress.paused ? .muted : .accent)
        if progressHidden != taskProgressLine.isHidden { needsLayout = true }
        updateOutline()
        rendering = true
        defer { rendering = false }
        preserveScroll {
            // Keep every retained entry as lightweight data. Native row views are
            // limited by the viewport, not by dropping older conversation items.
            let visible = shown
            let turns = snapshot.turns ?? []
            self.transcript.provider = snapshot.provider
            let omitted = snapshot.omittedItems ?? 0
            let activityChanged = self.transcript.providerActivity != snapshot.activity
            self.transcript.providerActivity = snapshot.activity
            // Filtering moves items, so the caller's count of unchanged ones holds only unfiltered.
            let lead = visibility == .all ? min(unchangedLead, visible.count, self.renderedItems.count) : 0
            let itemsChanged = visibility != self.renderedVisibility || !itemsUnchanged && (visible.count != self.renderedItems.count
                || visible[lead...] != self.renderedItems[lead...])
            self.renderedVisibility = visibility
            if itemsChanged || turns != self.renderedTurns || omitted != self.renderedOmitted || activityChanged {
                self.transcript.update(visible, omittedCount: omitted, turns: turns, unchangedLead: lead)
                self.renderedItems = visible
                self.renderedTurns = turns
                self.renderedOmitted = omitted
            }
            self.setActivity(status: snapshot.status, submitting: self.submitting)
            self.layoutSubtreeIfNeeded()
            self.transcript.reflow(viewportWidth: self.transcriptScroll.contentSize.width)
        }
        rendering = false
        restorePendingPosition()
        if findModel != nil { findTranscriptDidChange() }
        refreshComposer()
    }

    /// Where a conversation was left: the row at the top of the view and the disclosures open
    /// in it, or its end. Coming back, even in another pane or after closing it, lands there.
    struct RememberedPosition {
        var anchor: AgentTranscriptAnchor
        var atEnd: Bool
        var rowStates: [String: AgentTimelineRowState]
    }

    /// The last hundred conversations' positions, for this run of the app.
    struct RememberedPositions {
        private var positions: [SessionId: RememberedPosition] = [:]
        private var order: [SessionId] = []
        static let limit = 100
        func read(_ session: SessionId) -> RememberedPosition? { positions[session] }
        mutating func write(_ position: RememberedPosition, for session: SessionId) {
            order.removeAll { $0 == session }
            order.append(session)
            positions[session] = position
            while order.count > Self.limit { positions.removeValue(forKey: order.removeFirst()) }
        }
    }
    static var positions = RememberedPositions()
    private var pendingPosition: RememberedPosition?
    private var rendering = false

    /// Records where the conversation shown now was left; call before it goes away.
    func rememberPosition() {
        guard let session = snapshot?.session, !renderedItems.isEmpty else { return }
        Self.positions.write(RememberedPosition(anchor: captureScrollAnchor(), atEnd: followingEnd || isAtBottom,
                                                rowStates: transcript.rowStates), for: session)
    }

    /// Returns to a remembered position once the conversation's rows are there; one left at
    /// its end follows the end as any opened conversation does.
    private func restorePendingPosition() {
        // The first layout lands on the end; the position waits for it. A render restores it
        // once its rows are in, after keeping its own scroll position.
        guard let position = pendingPosition, !renderedItems.isEmpty, lastViewportWidth > 0, !rendering else { return }
        pendingPosition = nil
        guard !position.atEnd else { return }
        transcript.rowStates = position.rowStates
        guard position.anchor.rowID.map({ transcript.frameForEntry($0) != nil }) ?? false else {
            scrollToEnd()
            return
        }
        scroll(to: position.anchor)
    }

    /// The user message a render adds at the end, as when a prompt is sent; nil for a
    /// history load, which brings many items at once, or earlier items loaded above.
    private func newlySentPrompt(in items: [AgentChatItem]) -> String? {
        let added = items.count - renderedItems.count
        guard (1...3).contains(added), let prompt = items.suffix(added).last(where: { $0.kind == .user }),
              !renderedItems.contains(where: { $0.id == prompt.id }) else { return nil }
        return prompt.id
    }

    /// Lets go of a held prompt and the room below it.
    private func releasePromptAnchor() {
        anchoredPromptID = nil
        paddedHeight = nil
        transcript.endSpace = 0
    }

    /// Holds the anchored prompt `promptAnchorInset` below the top of the view, with enough
    /// room below the content to do so. False when there is no prompt to hold.
    private func holdAnchoredPrompt() -> Bool {
        guard let id = anchoredPromptID, let entry = transcript.entryID(showing: id),
              let frame = transcript.frameForEntry(entry) else {
            anchoredPromptID = nil
            return false
        }
        let top = max(0, frame.minY - Self.promptAnchorInset)
        let padded = top + transcriptScroll.contentSize.height
        let space = max(0, padded - transcript.contentHeight)
        paddedHeight = space > 0 ? padded : nil
        transcript.endSpace = space
        settleViewport(at: top)
        return true
    }

    /// Shrinks the room below the content as the answer grows into it, once nothing is held.
    private func consumeEndSpace() {
        guard let paddedHeight else { return }
        let space = max(0, paddedHeight - transcript.contentHeight)
        transcript.endSpace = space
        if space == 0 { self.paddedHeight = nil }
    }

    /// Shows a failed conversation action in the composer's error label.
    func reportActionError(_ error: Error) {
        guard !(error is CancellationError) else { return }
        onActionError?(error.message)
    }

    /// Runs a link context-menu item; its failure is shown in the composer.
    func performLinkAction(_ item: AgentLinkMenu.Item, target: AgentLinkMenu.Target) {
        let actions = actions, root = workspaceRoot
        Task { @MainActor [weak self] in
            do { try await AgentLinkMenu.perform(item, target: target, root: root, actions: actions.linkMenuActions) }
            catch {
                Log.app.error("A link action failed: \(error.message, privacy: .public)")
                self?.reportActionError(error)
            }
        }
    }

    /// Opens the conversation a thread link names; its failure is shown in the composer.
    func openThread(_ link: AgentThreadLink) {
        let actions = actions
        Task { @MainActor [weak self] in
            do { try await actions.openThread(link.session, project: link.project) }
            catch {
                Log.app.error("Opening a linked conversation failed: \(error.message, privacy: .public)")
                self?.reportActionError(error)
            }
        }
    }

    /// Runs a button of an HTML document card through the typed conversation actions.
    func performHTMLDocument(_ action: AgentHtmlDocumentCard.Action, _ reference: AgentHtmlDocumentReference) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                switch action {
                case .preview: try await self.actions.previewHTMLDocument(attachmentID: reference.attachmentID, title: nil)
                case .download: try self.actions.downloadAttachment(itemID: reference.itemID, attachmentID: reference.attachmentID)
                case .copySource: try await self.actions.copyHTMLDocument(attachmentID: reference.attachmentID)
                }
            } catch is CancellationError {
            } catch { self.onActionError?(error.localizedDescription) }
        }
    }

    var composerHasFocus: Bool { window?.firstResponder === composer }

    /// Scrolls to the next failed tool below the top of the view, wrapping to the first.
    @discardableResult
    func revealNextFailure() -> Bool {
        let failures = (snapshot?.items ?? []).filter { $0.kind == .tool && $0.tool?.status == .failed }.map(\.id)
        guard !failures.isEmpty else { return false }
        let top = transcriptScroll.contentView.bounds.minY + 1
        let below = failures.first { id in
            guard let entry = transcript.entryID(showing: id), let frame = transcript.frameForEntry(entry) else { return false }
            return frame.minY > top
        }
        return reveal(.item(below ?? failures[0]))
    }

    /// Page Up and Page Down from the composer page the conversation, not the draft.
    func scrollTranscriptPage(up: Bool) {
        let clip = transcriptScroll.contentView
        let page = max(40, clip.bounds.height - 40)
        let maxY = max(0, transcript.bounds.height - clip.bounds.height)
        let y = min(maxY, max(0, clip.bounds.minY + (up ? -page : page)))
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        transcriptScroll.reflectScrolledClipView(clip)
    }

    @objc private func toolCallVisibilityDidChange() { toolCallVisibility = AgentToolCallVisibility.current }

    @objc private func textScaleDidChange() {
        transcript.themeDidChange()
        needsLayout = true
    }

    /// Scrolls to the approval or question the agent waits on.
    @discardableResult
    func revealPendingRequest() -> Bool {
        guard let pending = snapshot?.items.first(where: { $0.kind == .approval && !$0.isComplete }) else { return false }
        return reveal(.item(pending.id))
    }

    /// Scrolls to a retained item or turn, expanding its work group if needed.
    @discardableResult
    func reveal(_ target: AgentTranscriptTarget, offset: CGFloat = 0) -> Bool {
        guard let anchor = transcript.anchor(revealing: target, offset: offset) else { return false }
        scroll(to: anchor)
        return true
    }

    /// Scrolls the transcript to a row anchor, as deliberate navigation away from the end.
    func scroll(to anchor: AgentTranscriptAnchor) {
        followingEnd = false
        anchoredPromptID = nil
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        transcript.reflow(viewportWidth: transcriptScroll.contentSize.width)
        restoreScrollAnchor(anchor)
        updateEndButton()
    }

    /// Escape with the keyboard in the transcript (outside a text view, which asks the
    /// selection host itself) hides the selection toolbar, else closes the find bar.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, transcriptDidPressEscape() { return }
        super.keyDown(with: event)
    }

    /// Whether the view shows the end of the content; the blank room below a held prompt
    /// isn't content, so a short answer under it reads as the end.
    var isAtBottom: Bool {
        let contentEnd = transcript.bounds.height - transcript.endSpace
        return contentEnd - transcriptScroll.contentView.bounds.maxY <= 36
    }

    func scrollToEnd() {
        followingEnd = true
        releasePromptAnchor()
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        settleViewport(at: max(0, transcript.bounds.height - transcriptScroll.contentSize.height))
        updateEndButton()
    }

    /// Hides at once; shows at once too, except just after a conversation opened, when
    /// the view may pass through positions off the end while it settles.
    private func updateEndButton() {
        let hidden = followingEnd || isAtBottom || transcript.bounds.height <= transcriptScroll.contentSize.height
        pendingEndButton?.cancel()
        pendingEndButton = nil
        guard !hidden, endButton.isHidden, isSettlingSession else {
            endButton.isHidden = hidden
            return
        }
        let reveal = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingEndButton = nil
            self.updateEndButton()
        }
        pendingEndButton = reveal
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.endButtonSettle, execute: reveal)
    }
    private static let endButtonSettle: TimeInterval = 0.3
    /// A conversation opened moments ago: it may still pass through intermediate layouts,
    /// which shouldn't animate or flash controls.
    private var isSettlingSession: Bool { Date().timeIntervalSince(sessionShownAt) < Self.endButtonSettle }

    private func didScroll() {
        if scrollMutationDepth == 0 { navigationPromptID = nil }
        hideSelectionToolbar()
        guard scrollMutationDepth == 0, !transcript.isUpdatingViewport else { return }
        // Scrolling lets go of a held prompt; the room below it stays until the answer fills
        // it, so letting go never moves the text under the pointer.
        anchoredPromptID = nil
        followingEnd = isAtBottom && paddedHeight == nil
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        settleViewport(at: transcriptScroll.contentView.bounds.minY)
        updateEndButton()
    }

    private func captureScrollAnchor() -> AgentTranscriptAnchor {
        transcript.captureAnchor(at: transcriptScroll.contentView.bounds.minY)
    }

    private func restoreScrollAnchor(_ anchor: AgentTranscriptAnchor) {
        transcript.restoreAnchor(anchor, viewport: transcriptScroll.contentView.bounds, followingEnd: followingEnd)
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: transcript.viewportOrigin))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
    }

    private func settleViewport(at y: CGFloat) {
        var rect = transcriptScroll.contentView.bounds
        rect.origin.y = y
        transcript.updateViewport(rect, followingEnd: followingEnd)
        transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: transcript.viewportOrigin))
        transcriptScroll.reflectScrolledClipView(transcriptScroll.contentView)
    }

    private func preserveScroll(_ changes: () -> Void) {
        let anchor = captureScrollAnchor()
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        changes()
        if followingEnd { scrollToEnd() }
        else if !holdAnchoredPrompt() {
            consumeEndSpace()
            restoreScrollAnchor(anchor)
        }
        updateEndButton()
    }

    func setApprovalsEnabled(_ enabled: Bool) {
        transcript.setApprovalsEnabled(enabled)
    }

    var drawsBackground = true {
        didSet { needsDisplay = true }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = drawsBackground ? theme.paneBackground.cgColor : NSColor.clear.cgColor
    }

    override func themeDidChange() {
        taskProgressLine.theme = theme
        appearance = theme.nsAppearance
        attach.chatTheme = theme
        modelPicker.chatTheme = theme
        microphone.chatTheme = theme
        retry.setTitleColor(theme.fg)
        retryTurn.setTitleColor(theme.fg)
        resumeAtReset.setTitleColor(theme.fg)
        newConversation.setTitleColor(theme.fg)
        dismissNotice.chatTheme = theme
        notice.theme = theme
        noticeStack?.theme = theme
        activity.theme = theme
        promptQueue.theme = theme
        subagents.theme = theme
        questions.theme = theme
        attachmentStrip.updateTheme(theme)
        suggestions.update(suggestions.items, theme: theme)
        needsDisplay = true
        composerCard.theme = theme
        composer.textColor = theme.fg
        composer.insertionPointColor = theme.accent
        composer.placeholderColor = theme.fgDim
        plan.chatTheme = theme
        composer.selectedTextAttributes = [.backgroundColor: theme.accent.withAlphaComponent(0.25)]
        emptyTitle.textColor = theme.fg
        emptyDetail.textColor = theme.fgDim
        noticeIcon.theme = theme
        applyNoticeTone()
        for control in [model, effort] { control.chatTheme = theme }
        contextIndicator.chatTheme = theme
        send.chatTheme = theme
        stop.chatTheme = theme
        endButton.chatTheme = theme
        transcript.theme = theme
        findBar?.theme = theme
        if findModel != nil { findHighlighter.setTheme(theme); paintFindMatches() }
        selectionToolbar.theme = theme
        selectionToolbar.themeDidChange()
        composer.needsDisplay = true
    }
}

@MainActor
extension AgentPaneView {
    var dropDraggedTypes: [NSPasteboard.PasteboardType] { AgentAttachmentPasteboard.types }

    func canAcceptDrop(_ sender: NSDraggingInfo) -> Bool {
        sender.draggingSourceOperationMask.contains(.copy)
            && AgentAttachmentPasteboard.canRead(sender.draggingPasteboard)
    }

    func performDrop(_ sender: NSDraggingInfo) -> Bool {
        AgentAttachmentPasteboard.receive(sender.draggingPasteboard, onFiles: composer.onAttachFiles,
                                          onImage: composer.onAttachImage)
    }
}

@MainActor
private final class AgentPanelDocument: NSView {
    override var isFlipped: Bool { true }
}

extension AgentPaneView: AgentRemoteImageScope {
    var remoteImagePolicy: RemoteImagePolicy { mediaLoader.remotePolicy() }

    /// This conversation's remote-image setting as it is whenever asked, for windows
    /// showing its content.
    var remoteImages: () -> RemoteImagePolicy { { [weak mediaLoader] in mediaLoader?.remotePolicy() ?? .never } }
}
