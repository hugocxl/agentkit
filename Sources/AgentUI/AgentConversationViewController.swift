import AppKit
import AgentCore

/// A native conversation and composer, backed by a local runtime or a host transport.
/// Retain the controller while work runs. Removing its view does not stop the agent;
/// call `closeConversation()` for an explicit close and `dispose()` to release the UI.
///
/// In SwiftUI, show one with `AgentConversationView`, which can also own it for you.
///
/// ```swift
/// let conversation = AgentConversationViewController(connection: connection)
/// conversation.onTitleChange = { window.title = $0 }
/// splitView.addArrangedSubview(conversation.view)
/// ```
@MainActor
public final class AgentConversationViewController: NSViewController {
    let controller: AgentPaneController
    private var observation: Task<Void, Never>?
    /// The connection the conversation was made with.
    public let connection: AgentConnection

    /// The conversation's title, provider and activity, for a toolbar, tab or sidebar of the
    /// host's own. It is `@Observable` and changes only when a value does, so SwiftUI views
    /// reading it redraw on real changes, not on every streamed word.
    ///
    /// ```swift
    /// Text(conversation.state.title)
    ///     .badge(conversation.state.needsAttention ? "!" : nil)
    /// ```
    public let state = AgentConversationState()
    private var presentation: Presentation?
    private var pendingFocus = false
    private(set) var isDisposed = false
    /// Called with the state after it changed, for the SwiftUI layer.
    var stateDidChange: ((AgentConversationState) -> Void)?

    /// What `onChange` reports; a revision that changes none of it calls nobody.
    private struct Presentation: Equatable {
        var summary: AgentConversationState.Summary
        var preferences: AgentComposerPreferences
    }

    /// Whether keyboard focus is in the composer rather than the transcript.
    public var composerHasFocus: Bool { controller.view.window?.firstResponder === controller.surface.composer }
    /// The conversation as last read, nil before the first read.
    public var snapshot: AgentChatSnapshot? { controller.snapshot }
    /// The kind of agent the next message goes to.
    public var selectedProvider: AgentChatProvider { controller.selection.provider }
    /// The configured provider the next message goes to, such as `claude-work`.
    public var selectedProviderID: String { controller.selection.providerKey }
    /// The conversation's title, as `state.title`.
    public var conversationTitle: String { controller.title }
    /// The selected provider's icon, for a tab or toolbar.
    public var conversationIcon: NSImage? { controller.icon }
    /// The colors and style it draws with; assigning one redraws at once.
    public var theme: AgentTheme {
        get { controller.surface.theme }
        set { controller.surface.theme = newValue; controller.surface.themeDidChange(); controller.conversationThemeChanged() }
    }
    /// Whether the conversation paints its pane background. Disable this to use
    /// the embedding application's background; the composer keeps its styling.
    public var drawsBackground: Bool {
        get { controller.surface.drawsBackground }
        set { controller.surface.drawsBackground = newValue }
    }
    /// Called when the title, provider, model, effort or activity changes: once per change,
    /// not once per streamed revision.
    ///
    /// AgentKit 1.17 and earlier called it after every revision the conversation applied,
    /// about a dozen times a second while the agent streams. That made hosts that mirror it
    /// into SwiftUI or `@Observable` state redraw continuously, so it now reports changes
    /// only. A host that refreshed something else from it, such as a queue count or context
    /// usage read from `snapshot`, moves that to `onSnapshotChange`.
    public var onChange: (() -> Void)?
    /// Called after every revision of the conversation is applied, including each streamed
    /// word, as AgentKit 1.17 called `onChange`. Read `snapshot` in it; keep the work cheap.
    public var onSnapshotChange: (() -> Void)?
    /// Called with the new title when it changes.
    public var onTitleChange: ((String) -> Void)?
    /// Called when the person picks another provider in the composer.
    public var onProviderChange: (() -> Void)? {
        get { controller.onProviderChange }
        set { controller.onProviderChange = newValue }
    }
    /// Called when the person asks for a new conversation with `/new` or the New Conversation button; nil hides them. Show a controller with one on a new session.
    public var onNewConversation: (() -> Void)? {
        get { controller.onNewConversation }
        set { controller.onNewConversation = newValue }
    }
    /// Called with another conversation to show, as after the person continues one from history that this one can't take over.
    public var onShowConversation: ((AgentChatSnapshot) -> Void)? {
        get { controller.showConversation }
        set { controller.showConversation = newValue }
    }
    /// Asked before closing a conversation that is working or has queued messages; true lets it close. Nil closes without asking.
    public var confirmClose: (() async -> Bool)? {
        get { controller.confirmClose }
        set { controller.confirmClose = newValue }
    }
    /// A warning to show once per connection, such as that the backend is older than the app.
    public var connectionNotice: (() -> String?)? {
        get { controller.connectionNotice }
        set { controller.connectionNotice = newValue }
    }
    /// The keys of a shortcut, such as "⌘F", for tooltips; returning nil leaves a shortcut unnamed.
    public var shortcutDisplay: ((AgentShortcut) -> String?)? {
        get { controller.keyDisplay }
        set { controller.keyDisplay = newValue }
    }

    /// Builds the full conversation surface without launching a provider process.
    /// `host` supplies application-specific navigation and file services.
    public init(connection: AgentConnection, theme: AgentTheme? = nil, host: AgentHostServices? = nil) {
        self.connection = connection
        controller = AgentPaneController(session: connection.session, project: connection.project,
                                         provider: connection.provider, request: connection.request)
        super.init(nibName: nil, bundle: nil)
        var host = host ?? AgentHostServices(directory: { connection.workingDirectory?.path },
                                            isLocal: { connection.workingDirectory != nil })
        if host.readFile == nil, let read = connection.files { host.readFile = { try await read($0) } }
        if host.loadFiles == nil, let read = connection.files {
            host.loadFiles = {
                guard case .fileList(let list) = try await read(.init(project: connection.project, action: .searchFiles(limit: 10_000))) else { return [] }
                return list.paths
            }
        }
        // A backend that manages its providers gets AgentKit's own settings window.
        if host.openAgentSettings == nil, let management = connection.providerManagement {
            let run = host.runCommand
            let initialTheme = theme ?? AgentTheme.shared
            // The theme in use when the window opens, which the host may have changed since.
            host.openAgentSettings = { [weak self] in
                AgentSettingsWindowController.show(management, provider: $0, theme: self?.theme ?? initialTheme, runCommand: run)
            }
            if host.addAgentProvider == nil {
                host.addAgentProvider = { [weak self] in
                    AgentSettingsWindowController.show(management, addProvider: true, theme: self?.theme ?? initialTheme, runCommand: run)
                }
            }
        }
        controller.bind(connection, host: host, theme: theme ?? AgentTheme.shared)
        controller.titleDidChange = { [weak self] in self?.presentationMayHaveChanged() }
        // Subscribe before the initial read, so a fast backend cannot lose an update.
        let changes = connection.observe()
        observation = Task { [weak self] in
            for await change in changes {
                guard !Task.isCancelled, let self else { return }
                self.controller.sessionChanged(session: change.session, revision: change.revision)
            }
        }
    }

    public required init?(coder: NSCoder) { nil }
    deinit {
        observation?.cancel()
        // A controller a SwiftUI model dropped without disposing still closes its windows
        // and saves its draft.
        guard !isDisposed else { return }
        let pane = controller
        if Thread.isMainThread { MainActor.assumeIsolated { pane.dispose() } } else { Task { @MainActor in pane.dispose() } }
    }
    public override func loadView() { view = controller.view }
    public override func viewDidAppear() {
        super.viewDidAppear()
        applyPendingFocus()
        controller.didShow()
    }

    /// Updates `state` and calls the change handlers, only for what changed.
    private func presentationMayHaveChanged() {
        onSnapshotChange?()
        let approval = controller.shortcutApproval
        let snapshot = controller.snapshot
        let summary = AgentConversationState.Summary(
            title: controller.title, status: snapshot?.status ?? .idle,
            provider: controller.selection.provider, providerID: controller.selection.providerKey,
            attention: snapshot?.attention, nativePermissionMode: snapshot?.nativePermissionMode,
            pendingApprovalID: approval?.id,
            pendingApprovalAllows: approval.map { AgentPaneController.shortcutDecides($0, allow: true) } ?? false,
            pendingApprovalDenies: approval.map { AgentPaneController.shortcutDecides($0, allow: false) } ?? false,
            canTogglePlan: controller.capabilities.contains(.planMode) && snapshot != nil && snapshot?.status != .closed)
        let next = Presentation(summary: summary, preferences: controller.composerPreferences)
        guard next != presentation else { return }
        let titleChanged = next.summary.title != presentation?.summary.title
        presentation = next
        state.update(summary)
        stateDidChange?(state)
        onChange?()
        if titleChanged { onTitleChange?(summary.title) }
    }

    /// Focuses the composer now that the view is in a window, when it was asked to earlier.
    func applyPendingFocus() {
        guard pendingFocus, view.window != nil else { return }
        focusComposer()
    }
    public override func viewDidDisappear() { super.viewDidDisappear(); controller.didHide() }

    /// Refreshes authoritative state. No polling timer is used.
    public func refresh() { controller.refresh() }
    /// Shows the host's current shortcuts in tooltips, after it changed what `shortcutDisplay` returns.
    public func shortcutsChanged() { controller.shortcutsChanged() }
    /// Reconnects to the backend after the host replaced its transport, keeping the transcript and draft shown until the new connection answers.
    public func connectionChanged() { controller.connectionChanged() }
    /// Tells the conversation that `session` reached `revision`, for a host that delivers changes itself rather than through `connection.observe`.
    public func sessionChanged(session: SessionId, revision: UInt64) { controller.sessionChanged(session: session, revision: revision) }
    /// Puts the keyboard in the composer. Called before the view is in a window, as from
    /// SwiftUI's `onAppear`, it focuses the composer once the view is shown.
    public func focusComposer() {
        guard view.window != nil else { pendingFocus = true; return }
        pendingFocus = false
        controller.focusContent()
    }
    /// Stops the agent's turn and cancels its queued prompts, as the Stop button does.
    /// Does nothing while the agent is not working.
    public func stop() { controller.stop() }
    /// Sets the provider's own permission mode, such as Claude Code's Accept edits, as the
    /// Permissions entry of the composer's model menu does; nil returns to the provider's
    /// default. It applies from the next message; `state.nativePermissionMode` follows it.
    /// Throws the backend's refusal, such as Auto while the app's permission policy is on,
    /// or for a provider without native modes. See `AgentNativePermissionMode`.
    public func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        try await controller.requestNativePermissionMode(mode)
    }
    /// Opens the agent settings, on `provider`'s page when one is named: the host's own
    /// through `AgentHostServices.openAgentSettings`, else AgentKit's window when the
    /// connection manages its providers. False when neither is available.
    @discardableResult
    public func showAgentSettings(provider: String? = nil) -> Bool {
        guard let open = controller.openAgentSettings else { return false }
        open(provider)
        return true
    }
    /// Lists past conversations to continue: the host's view through
    /// `AgentHostServices.presentHistory`, else AgentKit's picker. False when the
    /// connection keeps no history.
    @discardableResult
    public func showHistory() -> Bool {
        guard connection.history != nil || connection.library != nil else { return false }
        controller.showHistory()
        return true
    }
    /// The past conversations this one can continue, for a view of the host's own.
    public func makeHistory() -> AgentConversationHistory { controller.makeHistory() }
    /// Continues a past conversation as AgentKit's history picker does: a provider's takes
    /// this conversation over while it is unused, else opens through `onShowConversation`;
    /// an archived one asks whether to reopen or delete it.
    public func continueConversation(_ entry: AgentConversationHistory.Entry) { controller.continueConversation(entry) }
    /// The provider, model, effort and access a new conversation started from this one
    /// begins with, as `restorePreferences` takes them.
    public var newConversationPreferences: AgentComposerPreferences { controller.composerPreferences }
    /// Stops dictation, as hiding the conversation does.
    public func stopVoice() { controller.didHide() }
    /// Whether the conversation may close now, asking `confirmClose` when the agent is working or has queued messages.
    public func canClose() async -> Bool { await controller.willClose() }
    /// Stops the conversation and cancels queued prompts after the host has approved closing it.
    public func closeConversation() async -> Bool { await controller.commitClose() }
    /// Saves the draft, waiting until it is written.
    public func flushDraft() async throws { try await controller.flushDraft() }
    /// Saves the draft on the calling thread, without waiting for anything else: for an app
    /// that is terminating, where a task started now would never run. Prefer `flushDraft()`.
    public func saveDraftNow() throws { try controller.saveDraftNow() }
    /// Releases the conversation's UI: saves the draft and closes the windows it opened.
    /// The agent keeps working. Calling it again does nothing.
    public func dispose() {
        guard !isDisposed else { return }
        isDisposed = true
        observation?.cancel(); observation = nil; controller.dispose()
    }
    /// Runs a keyboard command, as its key would; false when it doesn't apply now, so the host lets the key go on.
    @discardableResult
    public func perform(_ command: AgentShortcut) -> Bool { controller.performConversationShortcut(command) }
    /// Allows or denies the approval `id`, as Allow Request and Deny Request do; false, doing
    /// nothing, when it is no longer the oldest one waiting or offers no single such choice.
    @discardableResult
    func answerApproval(_ id: String, allow: Bool) -> Bool { controller.performApprovalShortcut(allow: allow, approval: id) }
    /// Adds files to the draft as attachments, as dropping them on the composer does.
    public func attachFiles(_ urls: [URL]) { controller.attachFiles(urls) }

    /// Sends `text`, with `attachments`, as the person's next message, on the provider,
    /// model and effort the composer shows; the draft stays as it is. While a turn runs the
    /// message is queued after it. Throws when the backend refuses it, such as attachments
    /// over `AgentChatAttachment`'s limits.
    ///
    /// ```swift
    /// try await conversation.submit("Describe this frame.", attachments: [AgentChatAttachment(name: "Frame.jpg", mimeType: "image/jpeg", data: jpeg)])
    /// ```
    public func submit(_ text: String, attachments: [AgentChatAttachment] = []) async throws {
        try await controller.submitPrompt(text, attachments: attachments)
    }

    /// Inserts `text` at the composer's insertion point and adds `attachments` to the
    /// draft without sending it, as for dictation or a marked-up frame the person then
    /// finishes. Images get thumbnails; ones over the size limit offer an optimized copy.
    ///
    /// ```swift
    /// conversation.insert(text: "At 00:42 ", attachments: [markup])
    /// ```
    public func insert(text: String, attachments: [AgentChatAttachment] = []) {
        controller.insertIntoComposer(text, attachments: attachments)
    }

    /// A view shown in place of the greeting above the composer while the conversation is
    /// empty, such as the app's suggestions; nil shows AgentKit's greeting. It gets the
    /// room between the top of the conversation and the composer.
    public var emptyStateView: NSView? {
        get { controller.surface.emptyStateView }
        set { controller.surface.emptyStateView = newValue }
    }

    /// Adds text without submitting it. The expected prompt protects an edited draft.
    public func appendToDraft(_ text: String, expectedPrompt: String) throws {
        try AgentConversationTemplateAction.append(text, expectedPrompt: expectedPrompt, surface: controller.surface)
    }
    /// Sets the provider, model and effort the composer starts with: `draft` when the host saved one for this conversation, else `defaults`. `save` is called with each change, for the host to keep.
    public func restorePreferences(defaults: AgentComposerPreferences?, draft: AgentComposerPreferences?,
                                   save: @escaping (AgentComposerPreferences?) -> Void) {
        controller.restorePreferences(defaults: defaults, draft: draft, save: save)
    }
    /// Waits for the requested transcript before scrolling to the quoted text.
    public func revealCitation(_ citation: AgentAssistantCitation, snapshot: AgentChatSnapshot) async throws {
        try await AgentConversationSavedNavigation.awaitTranscript(controller, snapshot: snapshot)
        guard controller.surface.revealCitation(citation) else { throw ModelError("The quoted text could not be located.") }
    }
}
