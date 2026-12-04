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
    /// The notice's message, with `code` in backticks shown as code. A message longer than
    /// the card shows folds behind More, which opens it in full.
    var noticeMessage = "" {
        didSet {
            guard noticeMessage != oldValue else { return }
            noticeExpanded = false
            renderNotice()
            needsLayout = true
        }
    }
    /// Whether a long notice shows in full.
    private(set) var noticeExpanded = false
    /// Opens a long notice in full, or folds it again.
    let noticeMore = PillButton("More", style: .plain)
    /// How the notice card reads: its icon and how strongly its text shows.
    enum NoticeTone: Equatable { case info, progress, warning, danger }
    var noticeTone: NoticeTone = .info { didSet { if noticeTone != oldValue { applyNoticeTone() } } }
    private let noticeIcon = NoticeIcon()
    let transcriptScroll = AgentTranscriptScrollView()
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
    /// Whether the composer gives way to the empty conversation's provider guidance.
    var composerHidden: Bool { composerCard.isHidden }
    /// Whether the empty conversation's greeting is out of sight.
    var greetingHidden: Bool { emptyTitle.isHidden }
    /// Errors and status notes, in a glass card just above the composer.
    private let notice = AgentSurfaceCard(.panel)
    private let emptyTitle = makeLabel("What can I help with?", font: AppFont.system(21, weight: .medium))
    private let emptyDetail = makeLabel("Ask a question or make something new.", font: AppFont.body)
    /// The host's view in place of the greeting; see `AgentConversationViewController.emptyStateView`.
    var emptyStateView: NSView? {
        didSet {
            guard oldValue !== emptyStateView else { return }
            oldValue?.removeFromSuperview()
            if let emptyStateView { addSubview(emptyStateView) }
            needsLayout = true
        }
    }
    /// Why a new conversation has no provider to start with: none added in the agent settings, or every one turned off.
    enum ProviderGap: Equatable {
        case noneAdded, allOff
        /// Every enabled provider was checked and none can run: not installed, signed out
        /// or too old. The guidance names what to do and the button does it.
        case unusable(ProviderSetup)
        /// The agent settings just changed and the providers are being read again: what the
        /// gap said may no longer hold, so this says what is under way instead, with no button.
        case settingUp(String)
    }
    /// What a new conversation shows when no provider it has can run.
    struct ProviderSetup: Equatable {
        var title: String
        var detail: String
        var action: String
        /// The provider whose settings page the action opens.
        var provider: String?
    }
    /// Shown, with its button, in place of the composer of a new conversation that has no provider to start with.
    var providerGap: ProviderGap? { didSet { if providerGap != oldValue { needsLayout = true } } }
    /// Whether the empty conversation's own block says providers are being set up, so the
    /// notice above the composer needn't.
    var providerGapShowsProgress: Bool { if case .settingUp? = providerGap { true } else { false } }
    let configureProviders = PillButton("Add Provider…", style: .primary)
    /// Spins in the button's place while providers are being set up.
    private let providerProgress: NSProgressIndicator = {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = true
        spinner.setAccessibilityElement(false)
        return spinner
    }()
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
    /// Where the view was last scrolled to, so a move up shows the reader let go of the end.
    private var lastScrollOriginY: CGFloat = 0
    /// The reader began scrolling up (wheel, page key) and the view hasn't reported it yet.
    private var userScrollIntent = false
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
    /// The recovery a typed failure suggests, such as Sign In… or Compact and Retry; Retry
    /// follows it when there's room.
    let recover = PillButton("", style: .plain)
    /// Shows `title` on the recovery button, or hides it for nil.
    func setRecovery(_ title: String?, help: String? = nil) {
        recover.isHidden = title == nil
        guard let title else { return }
        if recover.title != title { recover.title = title }
        recover.setTitleColor(theme.fg)
        recover.toolTip = help
        recover.setAccessibilityHelp(help)
    }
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
        transcriptScroll.onUserScrollUp = { [weak self] in self?.userScrolledUp() }
        transcriptScroll.onScrollGestureEnded = { [weak self] in self?.scrollGestureEnded() }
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
        transcript.onAccessibilityReveal = { [weak self] in
            guard let self else { return }
            // VoiceOver moved the view to what it found: stay there, as a reader's scroll would.
            self.followingEnd = false
            self.releasePromptAnchor()
            self.lastScrollOriginY = self.transcriptScroll.contentView.bounds.minY
            self.updateEndButton()
        }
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
        composerScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(composerDidScroll), name: NSView.boundsDidChangeNotification, object: composerScroll.contentView)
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
        stop.onStoppingChange = { [weak self] stopping in self?.transcript.stopping = stopping }
        model.toolTip = "Choose the provider and model for the next message"
        effort.toolTip = "Choose the reasoning effort for the next message"
        activity.onPress = { [weak self] in self?.revealPendingRequest() }
        NotificationCenter.default.addObserver(self, selector: #selector(textScaleDidChange), name: .agentTextScaleDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(toolCallVisibilityDidChange), name: .agentToolCallVisibilityDidChange, object: nil)
        feedback.font = AppFont.body
        feedback.isSelectable = true
        // Wraps, then folds behind More; the tooltip keeps the whole message too.
        feedback.maximumNumberOfLines = Self.noticeMaximumLines
        feedback.lineBreakMode = .byWordWrapping
        feedback.cell?.truncatesLastVisibleLine = true
        noticeIcon.glyphSize = AgentPanelMetrics.glyphSize
        noticeMore.font = AppFont.footnote
        noticeMore.isHidden = true
        noticeMore.onPress = { [weak self] in self?.toggleNoticeExpanded() }
        for child in [noticeIcon, feedback, noticeMore, retry, recover, retryTurn, resumeAtReset, newConversation, dismissNotice] as [NSView] {
            notice.addSubview(child)
            child.translatesAutoresizingMaskIntoConstraints = true
        }
        notice.isHidden = true
        for label in [emptyTitle, emptyDetail] {
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = true
        }
        emptyTitle.maximumNumberOfLines = 2
        emptyTitle.lineBreakMode = .byWordWrapping
        emptyTitle.cell?.wraps = true
        emptyDetail.maximumNumberOfLines = 3
        emptyDetail.lineBreakMode = .byWordWrapping
        emptyDetail.cell?.wraps = true
        configureProviders.translatesAutoresizingMaskIntoConstraints = true
        configureProviders.isHidden = true
        // The transcript scrolls under everything that floats over its lower edge; the
        // suggestions popover, transient, floats over the panels too.
        for child in [transcriptScroll, emptyTitle, emptyDetail, configureProviders, providerProgress, endButton, composerCard, notice, panelScroll, activity, suggestions] {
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
        recover.isHidden = true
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
        let editorHeight = Self.editorHeight(used: usedHeight, paneHeight: bounds.height, questionsShown: !questions.isHidden,
                                             lineBottoms: composerLineBottoms())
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
        updateComposerFade()
        // Before the first read the conversation may well have messages: no greeting yet.
        emptyTitle.isHidden = !empty || snapshot == nil
        emptyDetail.isHidden = !empty || snapshot == nil
        let settingUp = providerGapShowsProgress
        configureProviders.isHidden = !showNoProviders || settingUp
        if showNoProviders && settingUp { providerProgress.startAnimation(nil) } else { providerProgress.stopAnimation(nil) }
        if showNoProviders {
            let (title, detail, action): (String, String, String) = switch providerGap {
            case .unusable(let setup)?: (setup.title, setup.detail, setup.action)
            case .settingUp(let status)?: (status, "Reading your providers and listing their models.", "")
            case .allOff?: ("Every provider is off", "Turn one on in Agent Settings to start a conversation.", "Open Agent Settings…")
            default: ("Add a coding agent to get started",
                      "Connect Claude Code, Codex or another agent, with as many accounts as you need.", "Add Provider…")
            }
            if configureProviders.title != action { configureProviders.title = action }
            if emptyTitle.stringValue != title { emptyTitle.stringValue = title }
            if emptyDetail.stringValue != detail { emptyDetail.stringValue = detail }
            emptyDetail.toolTip = nil
            let buttonSize = settingUp ? NSSize(width: 16, height: 16) : configureProviders.fittingSize
            let detailHeight = min(60, max(20, ceil(emptyDetail.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 60)).height ?? 20)))
            let titleHeight = emptyTitleHeight(width: width)
            let blockHeight: CGFloat = titleHeight + 8 + detailHeight + 18 + buttonSize.height
            let blockTop = floor((bounds.height - blockHeight) / 2)
            emptyTitle.frame = NSRect(x: left, y: blockTop, width: width, height: titleHeight)
            emptyDetail.frame = NSRect(x: left, y: emptyTitle.frame.maxY + 8, width: width, height: detailHeight)
            configureProviders.frame = NSRect(x: floor((bounds.width - buttonSize.width) / 2),
                                              y: emptyDetail.frame.maxY + 18, width: buttonSize.width, height: buttonSize.height)
            providerProgress.frame = configureProviders.frame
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
            let titleHeight = emptyTitleHeight(width: width)
            emptyTitle.frame = NSRect(x: left, y: emptyDetail.frame.minY - 6 - titleHeight, width: width, height: titleHeight)
        }
        if let emptyStateView {
            // The host's view takes the greeting's place and the room above the composer.
            let shows = empty && !showNoProviders && snapshot != nil
            emptyStateView.isHidden = !shows
            if shows {
                emptyTitle.isHidden = true
                emptyDetail.isHidden = true
                emptyStateView.frame = NSRect(x: left, y: 12, width: width, height: max(0, composerCard.frame.minY - 28))
            }
        }

        // Glass cards stack above the composer, each the composer's width: a notice,
        // then questions, then the queue, then running agents, then task progress, then
        // what the agent waits for.
        let gap = AgentPanelMetrics.gap
        var top = composerCard.frame.minY
        let noticeText = noticeMessage
        notice.isHidden = noticeText.isEmpty && retry.isHidden && retryTurn.isHidden && recover.isHidden && newConversation.isHidden
        if !notice.isHidden {
            top -= gap + layoutNotice(text: noticeText, width: width)
            notice.frame.origin = NSPoint(x: left, y: top)
        } else {
            feedback.isHidden = true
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
        // A notice or panel over an empty conversation's composer pushes the greeting up
        // rather than covering it.
        if empty, !showNoProviders, top < composerCard.frame.minY {
            let lift = composerCard.frame.minY - top
            emptyTitle.frame.origin.y -= lift
            emptyDetail.frame.origin.y -= lift
            if let emptyStateView, !emptyStateView.isHidden { emptyStateView.frame.size.height = max(0, top - 28) }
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
        // The popover floats just above the composer and shows only whole rows that fit
        // below the pane's top; in a narrow column it takes the composer's full width, so
        // nothing of the transcript peeks out beside it.
        let suggestionBottom = composerCard.frame.minY - AgentComposerSuggestionsView.gap
        let suggestionHeight = min(suggestions.preferredHeight, suggestions.height(fitting: suggestionBottom - 8))
        let suggestionWidth = width < AgentTranscriptDocument.narrowWidth ? width : floor(width * 0.9)
        suggestions.frame = NSRect(x: left + floor((width - suggestionWidth) / 2), y: max(0, suggestionBottom - suggestionHeight),
                                   width: suggestionWidth, height: suggestionHeight)
        lastViewportWidth = bounds.width
        restorePendingPosition()
        refreshWaitingLine()
        super.layout()
    }

    /// The greeting's height at `width`: one line, or two when it wraps in a narrow column.
    private func emptyTitleHeight(width: CGFloat) -> CGFloat {
        let measured = emptyTitle.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 80)).height ?? 28
        return min(64, max(28, ceil(measured)))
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
        for label in emptyStateView.map({ [$0] }) ?? [emptyTitle, emptyDetail] {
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

    /// The draft's height: its text, up to a cap of about a third of the pane (less while
    /// questions share the column), snapped to whole lines so a long draft never shows a
    /// line cut in half above the control row.
    static func editorHeight(used: CGFloat, paneHeight: CGFloat, questionsShown: Bool, lineBottoms: [CGFloat]) -> CGFloat {
        let inset: CGFloat = 12
        let natural = max(44, ceil(used) + inset)
        let cap = max(44, questionsShown ? 80 : min(164, floor(paneHeight * 0.3)))
        guard natural > cap else { return natural }
        // The lowest line that ends inside the cap sets the height; the rest scrolls.
        guard let bottom = lineBottoms.last(where: { $0 + inset <= cap }) else { return cap }
        return ceil(bottom) + inset
    }

    /// Where each of the draft's laid-out lines ends, from the top of its text.
    private func composerLineBottoms() -> [CGFloat] {
        guard let manager = composer.layoutManager, let container = composer.textContainer else { return [] }
        var bottoms: [CGFloat] = []
        let glyphs = manager.glyphRange(for: container)
        manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, stop in
            bottoms.append(rect.maxY)
            if bottoms.count > 400 { stop.pointee = true }
        }
        return bottoms
    }

    @objc private func composerDidScroll() { updateComposerFade() }

    /// Fades the draft's last visible line while more of it lies below, so the edge reads
    /// as one that scrolls.
    func updateComposerFade() {
        let clip = composerScroll.contentView
        let more = composer.frame.height > clip.bounds.height + 1 && clip.bounds.maxY < composer.frame.height - 1
        composerScroll.wantsLayer = true
        guard more, composerScroll.bounds.height > 40 else { composerScroll.layer?.mask = nil; return }
        let mask = (composerScroll.layer?.mask as? CAGradientLayer) ?? CAGradientLayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        mask.frame = composerScroll.bounds
        // The scroll view's layer is unflipped: the gradient starts at its bottom edge.
        mask.colors = [NSColor.black.withAlphaComponent(0.15).cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        mask.locations = [0, NSNumber(value: Double(14 / composerScroll.bounds.height)), 1]
        composerScroll.layer?.mask = mask
        CATransaction.commit()
    }

    private static let controlSize = AgentComposerMetrics.controlHeight
    /// Below this composer width the control row drops words it can show as icons.
    static let compactControlsWidth: CGFloat = 340
    /// The notice wraps to this many lines before it folds the rest behind More.
    static let noticeMaximumLines = 4
    /// The most lines an opened notice shows; its tooltip keeps anything past them.
    private static let noticeExpandedLines = 24
    private static let noticeMinimumHeight = AgentPanelMetrics.compactHeight
    private static let noticeIconSide = AgentPanelMetrics.iconSide
    /// The notice's icon sits in the other panels' icon column.
    private static let noticeInset = AgentPanelMetrics.inset + AgentPanelMetrics.iconX
    private static let noticeControlHeight: CGFloat = 24
    /// The least text width the notice keeps beside an optional second button.
    private static let noticeReadableText: CGFloat = 170
    /// The height of one line of the notice's text, as its label lays it out.
    private static let noticeLineHeight = ceil(NSLayoutManager().defaultLineHeight(for: AppFont.body))

    /// Lays out the notice card's contents for `width`, sizes the card and returns its height.
    /// The icon sits on the first line; the buttons stay centered however many lines wrap.
    private func layoutNotice(text: String, width: CGFloat) -> CGFloat {
        // One action leads: Refresh for errors, else a failure's recovery, else Retry for a
        // failed turn, else New Conversation.
        let action = !retry.isHidden ? retry : !recover.isHidden ? recover : !retryTurn.isHidden ? retryTurn : newConversation
        // One optional button may follow it: Retry after a recovery, or Resume at Reset after Retry.
        let optional: PillButton? = action === recover && !retryTurn.isHidden ? retryTurn
            : action === retryTurn && !action.isHidden && !resumeAtReset.isHidden ? resumeAtReset : nil
        let controlGap: CGFloat = 6
        var controls: [(view: NSView, width: CGFloat)] = []
        if !dismissNotice.isHidden { controls.append((dismissNotice, Self.noticeControlHeight)) }
        if !action.isHidden { controls.append((action, ceil(action.fittingSize.width))) }
        for button in [recover, retryTurn, resumeAtReset] where button !== action && button !== optional { button.frame = .zero }
        // The optional button goes when it would leave the text too little room.
        if let optional {
            let optionalWidth = ceil(optional.fittingSize.width)
            let required = controls.reduce(8 + Self.noticeInset) { $0 + $1.width + controlGap }
            if required + optionalWidth + controlGap + Self.noticeReadableText <= width { controls.append((optional, optionalWidth)) }
            else { optional.frame = .zero }
        }
        // Buttons line up from the trailing edge; text keeps a wider gap from them than
        // they keep from each other, and the card's own inset when nothing follows it.
        var trailing = width - 8
        for control in controls {
            trailing -= control.width
            control.view.frame = NSRect(x: trailing, y: 0, width: control.width, height: Self.noticeControlHeight)
            trailing -= controlGap
        }
        let textX = AgentPanelMetrics.inset + AgentPanelMetrics.textX
        // Buttons that would leave the text less than a readable width move to a row of
        // their own under it, so a long recovery such as Compact and Retry never squeezes
        // the message to a word per line.
        let stacked = !controls.isEmpty && !text.isEmpty && trailing + controlGap - 12 - textX < Self.noticeReadableText
        let textRight = controls.isEmpty || stacked ? width - Self.noticeInset : trailing + controlGap - 12
        let lineHeight = Self.noticeLineHeight
        let textWidth = max(0, textRight - textX)
        var lines = 0, folds = false
        if !text.isEmpty, textWidth >= 24 {
            let measured = feedback.attributedStringValue.boundingRect(
                with: NSSize(width: textWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading]).height
            let natural = max(1, Int((measured / lineHeight).rounded()))
            folds = natural > Self.noticeMaximumLines
            lines = min(noticeExpanded ? Self.noticeExpandedLines : Self.noticeMaximumLines, natural)
        }
        // Too narrow for any text, the card keeps its buttons and the tooltip keeps the message.
        feedback.isHidden = lines == 0
        noticeIcon.isHidden = lines == 0
        feedback.maximumNumberOfLines = lines
        noticeMore.isHidden = !folds
        noticeMore.title = noticeExpanded ? "Less" : "More"
        noticeMore.setAccessibilityLabel(noticeExpanded ? "Show less of the message" : "Show the whole message")
        noticeMore.setTitleColor(theme.accent)
        let moreSize = noticeMore.fittingSize
        let textHeight = CGFloat(max(lines, 1)) * lineHeight
        let buttonRow = stacked ? Self.noticeControlHeight + 6 : 0
        // More sits under the text, or, when the buttons have a row of their own, leads it.
        let moreRow = folds && !stacked ? Self.noticeControlHeight : 0
        let height = max(Self.noticeMinimumHeight, textHeight + 24 + buttonRow + moreRow)
        notice.frame.size = NSSize(width: width, height: height)
        let textY = floor((height - buttonRow - moreRow - textHeight) / 2)
        // A label's cell insets its text by 2 points on each side, as the other panels'
        // labels do, so the text lines up with theirs; the frame keeps the measured width.
        feedback.frame = NSRect(x: textX, y: textY, width: textWidth + 4, height: textHeight)
        // The card is flipped, so the first line is the top one.
        let firstLineMid = textY + lineHeight / 2
        noticeIcon.frame = NSRect(x: Self.noticeInset, y: round(firstLineMid - Self.noticeIconSide / 2),
                                  width: Self.noticeIconSide, height: Self.noticeIconSide)
        // On one line the buttons center with the icon; once the text wraps, on the card;
        // stacked, on their own row at the card's foot.
        let controlMid = stacked ? height - 10 - Self.noticeControlHeight / 2 : lines > 1 ? height / 2 : firstLineMid
        for control in controls {
            control.view.frame.origin.y = round(controlMid - Self.noticeControlHeight / 2)
        }
        if folds {
            // The plain button's title lines up with the text above it.
            let moreY = stacked ? round(controlMid - Self.noticeControlHeight / 2) : textY + textHeight
            noticeMore.frame = NSRect(x: textX - 6, y: moreY, width: ceil(moreSize.width), height: Self.noticeControlHeight)
        }
        return height
    }

    /// Opens a long notice in full, or folds it again.
    func toggleNoticeExpanded() {
        noticeExpanded.toggle()
        needsLayout = true
    }

    /// Sets the notice's text in its tone, with backticked spans as code, as Markdown would.
    private func renderNotice() {
        let color = noticeTone == .warning || noticeTone == .danger ? theme.fg : theme.fgMuted
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let base: [NSAttributedString.Key: Any] = [.font: AppFont.body, .foregroundColor: color, .paragraphStyle: paragraph]
        var code = base
        code[.font] = AppFont.mono(AppFont.body.pointSize - 1)
        code[.backgroundColor] = theme.fg(alpha: 0.07)
        let text = NSMutableAttributedString()
        for (index, span) in Self.noticeSpans(noticeMessage).enumerated() {
            text.append(NSAttributedString(string: span, attributes: index % 2 == 1 ? code : base))
        }
        feedback.attributedStringValue = text
    }

    /// `message` split at its backticks: prose, then code, alternately. A backtick without a
    /// partner stays as written.
    static func noticeSpans(_ message: String) -> [String] {
        var spans = message.components(separatedBy: "`")
        guard spans.count > 1 else { return spans }
        if spans.count % 2 == 0 {
            // An odd number of backticks: the last one has no partner and is kept.
            let last = spans.removeLast()
            spans[spans.count - 1] += "`" + last
        }
        return spans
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
        renderNotice()
    }

    /// Nothing sent, queued or running yet: the composer sits centered under a greeting.
    private var isEmptyConversation: Bool {
        (snapshot?.items.isEmpty ?? true) && (snapshot?.queuedPrompts?.isEmpty ?? true) && !submitting && activityStatus == .idle
    }

    /// One action at a time: dictating offers only finishing it; a draft offers only Send
    /// (it queues while the agent works), so stopping first takes sending or clearing the
    /// draft; then Stop while the agent works, else Dictate.
    private var shownPrimaryAction: AgentRoundButton.Kind?
    /// How long the control that just took the slot ignores presses: long enough to absorb
    /// a double-click's second click, short enough that a deliberate press soon after works.
    static let slotChangeClickGuard: TimeInterval = 0.4
    /// The time the slot's guard is measured from; tests set it instead of waiting.
    var clock: () -> Date = Date.init {
        didSet { for button in [send, stop, microphone] { button.clock = { [weak self] in self?.clock() ?? Date() } } }
    }
    func updatePrimaryAction() {
        let hasDraft = !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachmentStrip.hasAttachments
        // While a submission is in flight its draft is still shown, but the slot offers Stop.
        let showSend = hasDraft && !dictating && !submitting
        let showStop = busy && !dictating && !showSend
        let shown: AgentRoundButton.Kind = showSend ? .send : showStop ? .stop : .dictate
        // Whichever control newly takes the slot ignores presses briefly, so a repeat click
        // aimed at the one that was there can't reach it: a double-click on Send can't stop
        // the turn it just sent, and one on Stop can't send or dictate.
        if let previous = shownPrimaryAction, previous != shown {
            let button = shown == .send ? send : shown == .stop ? stop : microphone
            button.ignoresPressesUntil = clock().addingTimeInterval(Self.slotChangeClickGuard)
        }
        shownPrimaryAction = shown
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
        // In an inspector-narrow composer the plan chip gives its word to the model's name.
        plan.compact = width < Self.compactControlsWidth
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
        updateWaitingLine()
        guard changed || hidden != activity.isHidden else { return }
        needsLayout = true
    }

    /// What the agent waits for, as a line above the composer only while the request
    /// itself is out of sight: a question's form is docked right there, and an approval
    /// card on screen already asks, so a strip repeating it would only crowd the column.
    private func updateWaitingLine() {
        guard activityStatus == .waiting else {
            activity.show(nil, icon: .icon(.hand), tone: .accent)
            return
        }
        let answering = snapshot?.items.contains { $0.questionnaire != nil && !$0.isComplete } == true
        let pending = snapshot?.items.first { $0.kind == .approval && !$0.isComplete && $0.questionnaire == nil }
        if answering || pending.map(isRequestInView) == true {
            activity.show(nil, icon: .icon(.hand), tone: .accent)
            return
        }
        activity.show(answering ? "Waiting for your answers" : "Waiting for approval",
                      detail: pending == nil ? nil : "Show request", icon: .icon(.hand), tone: .accent)
    }

    /// Whether most of the request's card shows between the transcript's top and the
    /// floating cards over its lower edge.
    private func isRequestInView(_ item: AgentChatItem) -> Bool {
        guard let frame = transcript.frameForEntry(item.id), frame.height > 0 else { return false }
        var visible = transcriptScroll.contentView.bounds
        visible.size.height = max(0, visible.height - transcript.bottomInset)
        let shown = frame.intersection(visible)
        return !shown.isNull && shown.height >= min(frame.height, visible.height) * 0.5
    }

    /// Re-checks the waiting line after a scroll or layout moved the request, laying out
    /// again only when it appears or goes.
    private func refreshWaitingLine() {
        guard activityStatus == .waiting else { return }
        let hidden = activity.isHidden
        updateWaitingLine()
        if hidden != activity.isHidden { needsLayout = true }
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
        // Once the turn starts working (tools, thinking, a request), its live end matters more
        // than where the prompt sat: follow it.
        if let prompt = anchoredPromptID, hasWorkActivity(after: prompt, in: shown) {
            releasePromptAnchor()
            followingEnd = true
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
            self.transcript.reflow(viewportWidth: self.transcriptScroll.contentSize.width)
        }
        rendering = false
        restorePendingPosition()
        if findModel != nil { findTranscriptDidChange() }
        // A streamed update leaves the composer alone: only a switch between the empty
        // and the running layout, or another conversation, moves it.
        if !sameSession || laidOutEmpty != isEmptyConversation || laidOutEmpty == nil { refreshComposer() } else { composer.needsDisplay = true }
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

    /// Whether the turn that began at `promptID` has work to watch: a tool call, thinking or
    /// a request waiting for an answer. A prose answer alone keeps the prompt held.
    private func hasWorkActivity(after promptID: String, in items: [AgentChatItem]) -> Bool {
        guard let index = items.lastIndex(where: { $0.id == promptID }) else { return false }
        return items[(index + 1)...].contains { item in
            switch item.kind {
            case .tool: return AgentWorkPresentation.isToolCall(item) || item.workContext?.itemType == "reasoning"
            case .approval: return !item.isComplete
            default: return false
            }
        }
    }

    /// The reader scrolls up: stop following the end before the view moves, so streaming
    /// text can't pull it back. Scrolling back to the end follows again.
    func userScrolledUp() {
        guard transcript.bounds.height > transcriptScroll.contentSize.height else { return }
        userScrollIntent = true
        anchoredPromptID = nil
        followingEnd = false
        updateEndButton()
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
        if up { userScrolledUp() }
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
    /// Typing with the keyboard in the transcript, as after selecting text there, goes to
    /// the composer: it takes focus and the key as if it had been pressed there.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if redirectTypingToComposer(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    @discardableResult
    func redirectTypingToComposer(_ event: NSEvent) -> Bool {
        // A hidden composer, as while no provider is set up, takes no typing it wouldn't show.
        guard event.type == .keyDown, let window, composer.isEditable, composer.window === window,
              !composer.isHiddenOrHasHiddenAncestor,
              let responder = window.firstResponder as? NSView, responder !== composer,
              responder.isDescendant(of: transcriptScroll),
              !((responder as? NSTextView)?.isEditable ?? false), !(responder is NSTextField),
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let characters = event.characters, !characters.isEmpty, characters != " ",
              characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value) })
        else { return false }
        window.makeFirstResponder(composer)
        // AppKit switches input contexts on the next event; switch now so an input method
        // (Japanese, Chinese, Korean…) composes this first key too instead of passing it raw.
        composer.inputContext?.activate()
        composer.keyDown(with: event)
        return true
    }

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
    /// Whether the transcript's end is on screen: followed, scrolled to, or all of it fits.
    var showsEnd: Bool { followingEnd || isAtBottom || transcript.bounds.height <= transcriptScroll.contentSize.height }
    /// Called after the reader scrolls, for what depends on the end being in view.
    var onScroll: (() -> Void)?

    private func updateEndButton() {
        let hidden = showsEnd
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

    /// Input that moves the view while the pointer or keys are down: the reader's own scroll.
    /// Replaceable in tests, which can't post real wheel events.
    var isReaderScrollEvent: () -> Bool = {
        AgentPaneView.isReaderScroll(type: NSApp.currentEvent?.type, timestamp: NSApp.currentEvent?.timestamp ?? 0,
                                     now: ProcessInfo.processInfo.systemUptime)
    }

    /// Whether an event of `type` sent at `timestamp` is the reader moving the view now.
    /// `NSApp.currentEvent` keeps the last event after it is handled, so one that is not
    /// recent is stale: a rubber band settling or VoiceOver scrolling later on the run loop.
    nonisolated static func isReaderScroll(type: NSEvent.EventType?, timestamp: TimeInterval, now: TimeInterval) -> Bool {
        switch type {
        case .scrollWheel?, .leftMouseDown?, .leftMouseDragged?, .otherMouseDragged?, .keyDown?: return now - timestamp < 0.25
        default: return false
        }
    }

    /// Whether the view moved up from `last` to `origin`. Past the end, where an elastic
    /// fling overshoots, positions count as the end, so springing back isn't a move up.
    nonisolated static func movedUp(from last: CGFloat, to origin: CGFloat, maxY: CGFloat) -> Bool {
        min(origin, maxY) < min(last, maxY) - 0.5
    }

    /// The reader's scroll gesture or its momentum ended. Resting at the very end, or past
    /// it in a bounce, follows again; a reader who stopped a few points up keeps their place.
    func scrollGestureEnded() {
        guard scrollMutationDepth == 0, !followingEnd, paddedHeight == nil,
              transcript.bounds.height - transcript.endSpace - transcriptScroll.contentView.bounds.maxY <= 1 else { return }
        followingEnd = true
        updateEndButton()
    }

    var endButtonIsHidden: Bool { endButton.isHidden }

    private func didScroll() {
        let originY = transcriptScroll.contentView.bounds.minY
        let maxY = max(0, transcript.bounds.height - transcriptScroll.contentView.bounds.height)
        let movedUp = Self.movedUp(from: lastScrollOriginY, to: originY, maxY: maxY)
        lastScrollOriginY = originY
        if scrollMutationDepth == 0 { navigationPromptID = nil }
        hideSelectionToolbar()
        refreshWaitingLine()
        guard scrollMutationDepth == 0, !transcript.isUpdatingViewport else { return }
        // Scrolling lets go of a held prompt; the room below it stays until the answer fills
        // it, so letting go never moves the text under the pointer.
        anchoredPromptID = nil
        if movedUp && (userScrollIntent || isReaderScrollEvent()) {
            // Intent, not position: a slow scroll up stays within the end band.
            followingEnd = false
        } else {
            followingEnd = isAtBottom && paddedHeight == nil
        }
        userScrollIntent = false
        scrollMutationDepth += 1
        defer { scrollMutationDepth -= 1 }
        settleViewport(at: transcriptScroll.contentView.bounds.minY)
        updateEndButton()
        onScroll?()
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

    func preserveScroll(_ changes: () -> Void) {
        userScrollIntent = false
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
        appearance = theme.followsHostAppearance ? nil : theme.nsAppearance
        attach.chatTheme = theme
        modelPicker.chatTheme = theme
        microphone.chatTheme = theme
        retry.setTitleColor(theme.fg)
        retryTurn.setTitleColor(theme.fg)
        resumeAtReset.setTitleColor(theme.fg)
        if !recover.title.isEmpty { recover.setTitleColor(theme.fg) }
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

/// The transcript's scroll view; reports an upward wheel scroll before the view moves.
final class AgentTranscriptScrollView: NSScrollView {
    var onUserScrollUp: (() -> Void)?
    /// A gesture's last event: its fingers lifted with no momentum, or its momentum stopped.
    var onScrollGestureEnded: (() -> Void)?

    override func scrollWheel(with event: NSEvent) {
        // Momentum carries on what the gesture began; only a live gesture says "up".
        if event.momentumPhase.isEmpty, event.scrollingDeltaY > 0, abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) { onUserScrollUp?() }
        super.scrollWheel(with: event)
        if Self.endsGesture(phase: event.phase, momentumPhase: event.momentumPhase) { onScrollGestureEnded?() }
    }

    /// Whether an event with these phases is the last of a scroll.
    nonisolated static func endsGesture(phase: NSEvent.Phase, momentumPhase: NSEvent.Phase) -> Bool {
        !momentumPhase.intersection([.ended, .cancelled]).isEmpty
            || (momentumPhase.isEmpty && !phase.intersection([.ended, .cancelled]).isEmpty)
    }
}
