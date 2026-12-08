import AppKit
import Observation
import os

/// An agent for a folder: its local workspace, the conversation shown in it, and what a
/// host shows about it. `AgentChatView(folder:)` makes one for you; keep your own when the
/// app needs the title, activity or controls outside the conversation.
///
/// ```swift
/// struct EditorWindow: View {
///     @State private var agent = AgentChat(folder: projectFolder)
///     @State private var showsAgent = true
///
///     var body: some View {
///         Editor()
///             .inspector(isPresented: $showsAgent) { AgentChatView(agent) }
///             .toolbar {
///                 Button("New Conversation", systemImage: "square.and.pencil") { agent.startNewConversation() }
///                 if agent.isWorking { ProgressView().controlSize(.small) }
///             }
///             .navigationSubtitle(agent.title)
///     }
/// }
/// ```
///
/// Creating one does no work: the workspace opens off the main actor when the view first
/// appears, or when `open()` is awaited, and resumes the conversation shown last. Hiding the
/// view leaves the agent working, and showing it again continues the same conversation.
///
/// Chats for one folder share its workspace, which stays open while any of them is open:
/// one chat's `shutdown()` never stops another's agents. Each chat's instructions and tools
/// apply to its own conversations, so two document windows in one folder each act on their
/// own document; give each a `key` to keep a conversation of its own as well. When the app
/// quits, drafts are saved and workspaces shut down; call `shutdown()` to do that earlier.
///
/// An app whose agent works on no folder, such as an app-wide assistant acting only through
/// the app's tools, uses `init(projectNamed:)`. `AgentChatConfiguration` keeps an app's
/// existing storage, wrapper executables and saved conversation; `onEvent` tells the app
/// as conversations start, show, close and run turns.
@MainActor
@Observable
public final class AgentChat {
    /// Whether the chat is ready to show its conversation.
    public enum Phase: Equatable, Sendable {
        /// The workspace is opening, or has not been asked to yet.
        case opening
        /// `conversation` is the one to show.
        case ready
        /// The workspace couldn't open, for the reason given; `open()` tries again.
        case failed(String)
        /// `shutdown()` closed it; `open()` opens it again.
        case closed
    }

    /// The folder the agent works in; nil for a chat made with `init(projectNamed:)`.
    public let folder: URL?
    /// The key of the conversation this chat keeps within its folder; nil for the folder's.
    public let key: String?
    /// Where conversations are kept and how agents start; see `AgentChatConfiguration`.
    public let configuration: AgentChatConfiguration
    /// Whether the chat is ready to show its conversation.
    public private(set) var phase = Phase.opening
    /// The workspace once open, for its providers, usage limits and lower-level control.
    public private(set) var workspace: AgentWorkspace?
    /// The conversation shown, once open. A new conversation replaces it.
    public private(set) var conversation: AgentConversationViewController?
    /// Whether the conversation shown has messages, such as to enable a New Conversation
    /// button only when there is something to replace.
    public private(set) var hasMessages = false

    /// The title the agent gave the conversation, else its first prompt, or "Agent" before
    /// there is one.
    public var title: String { conversation?.state.title ?? "Agent" }
    /// Whether the agent is idle, working, waiting on an approval, failed, or closed.
    public var status: AgentChatStatus { conversation?.state.status ?? .idle }
    /// Whether the agent's turn is running, including while it waits on an approval.
    public var isWorking: Bool { conversation?.state.isWorking ?? false }
    /// Whether the conversation wants the person: an approval or question waits, or a turn
    /// finished or failed while it was out of sight. Badge a collapsed inspector with it:
    /// `.badge(agent.needsAttention && !showsAgent ? "•" : nil)`. Showing the conversation
    /// with its end in view clears a finished or failed turn's.
    public var needsAttention: Bool { conversation?.state.needsAttention ?? false }
    /// Why it wants attention, such as `.failed`; see `AgentAttention`.
    public var attention: AgentAttention? { conversation?.state.attention }
    /// The provider's own permission mode the shown conversation's next message runs in,
    /// such as Claude Code's Accept edits; nil for its default. The person chooses it under
    /// Permissions in the composer's model menu; see `setNativePermissionMode(_:)`.
    public var nativePermissionMode: AgentNativePermissionMode? { conversation?.state.nativePermissionMode }

    /// Added to the agent's instructions, such as what the app is for and what it shows now.
    ///
    /// Set it whenever what it says changes, or from `onEvent` on `.willStartConversation`.
    /// The shown conversation takes it at once, but the agent reads instructions only when it
    /// starts: with the conversation's first message, and with the first message after the
    /// app relaunched or the agent restarted. An agent already running keeps the ones it
    /// started with. In an app with tools, starting with other instructions begins a fresh
    /// agent thread, which reads the transcript kept so far.
    ///
    /// ```swift
    /// agent.instructions = "Edit the video in this window. " + skills.promptSection
    /// ```
    @ObservationIgnored public var instructions: String? {
        didSet {
            ownsConfiguration = true
            // Instructions alone never fail to apply; only tools of the wrong access do.
            try? configureShown()
        }
    }
    /// The app's own tools for this chat's conversations; change them with `setTools(_:)`.
    @ObservationIgnored public private(set) var tools: AgentToolConfiguration?
    /// Fresh per-turn ambient context (such as playhead, selection, or active day) prepended
    /// on the wire without altering the visible message or invalidating static system-prompt caches.
    @ObservationIgnored public var turnContext: (@Sendable () async -> String?)? {
        didSet {
            if let workspace, let session = conversation?.connection.session {
                workspace.setTurnContext(turnContext, for: session)
            }
        }
    }

    /// Told what happens to the chat's conversations, in order, on the main actor: a new one
    /// about to start, one shown or closed, the shown one's turns starting and ending, and the
    /// chat shutting down. See `AgentChatEvent`.
    ///
    /// Turn events follow the conversation as the chat shows it, a moment after the agent;
    /// a tool call may arrive just before `.turnDidStart`. `AgentToolCall.session` says which
    /// conversation a call is from.
    @ObservationIgnored public var onEvent: (@MainActor (AgentChatEvent) -> Void)?

    /// Where the workspace comes from.
    private enum Source {
        /// The folder's shared one.
        case folder(URL)
        /// The shared one of a project with no folder, by name.
        case project(String)
        /// One the app opened and owns.
        case workspace(AgentWorkspace)
    }
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let provider: AgentChatProvider
    @ObservationIgnored private let host: AgentHostServices?
    /// Whether this chat gives its conversations its instructions and tools: always for a
    /// shared workspace, and for an app's workspace once the app set them on the chat.
    @ObservationIgnored private var ownsConfiguration: Bool
    /// The chat's hold on the folder's shared workspace while open.
    @ObservationIgnored private var lease: AgentWorkspaceLease?
    /// The last `open()` or `shutdown()` asked for; each waits for the one before.
    @ObservationIgnored private var lifecycle: Task<Void, Never>?
    @ObservationIgnored private var pendingFocus = false
    /// Text and attachments `insert` was given before a conversation was shown.
    @ObservationIgnored private var pendingInserts: [(text: String, attachments: [AgentChatAttachment])] = []
    /// Whether the shown conversation's turn runs, as last reported by `onEvent`.
    @ObservationIgnored private var turnRunning = false
    /// The prompt that began the shown conversation's latest turn; nil until its first
    /// revision was seen, `.some(nil)` while it has had none.
    @ObservationIgnored private var followedTurn: String??
    /// When the shown conversation was shown, which tells its history from turns begun since.
    @ObservationIgnored private var shownAt = Date.distantFuture
    /// The conversation shown, read by the chat's tools from the agents' threads.
    @ObservationIgnored private let shownSession = OSAllocatedUnfairLock<SessionId?>(initialState: nil)
    /// Host services from the SwiftUI environment, for a chat created without any. A
    /// conversation shown before a view gave them, as by `submit` before the view appeared,
    /// keeps the default services; pass `host` to such a chat.
    @ObservationIgnored var environmentHost: AgentHostServices?
    /// Called when the shown conversation's turn ends, for `AgentFolderChats`.
    @ObservationIgnored var onTurnEnded: (@MainActor () -> Void)?

    /// An agent working in `folder`, with the conversation it showed last.
    ///
    /// - Parameters:
    ///   - folder: The directory the agent reads and works in. Its conversations are kept
    ///     in the app's Application Support folder and come back on the next launch.
    ///   - key: Keeps a conversation of this chat's own in the folder, such as a document's
    ///     identifier, so two windows on one folder each come back to theirs. Nil, the
    ///     default, shows the folder's conversation, the same in every chat without a key.
    ///   - instructions: Added to the agent's instructions, such as what the app is for;
    ///     change them later with `instructions`.
    ///   - tools: The app's own tools, which the agent calls to act through the app.
    ///     With tools, the agent's built-in file and shell tools are off unless the
    ///     configuration asks for them. Chats open on one folder at once must agree on that
    ///     access; each chat's tools and instructions apply to its own conversations. A call
    ///     from a conversation the chat no longer shows fails without reaching the app.
    ///   - provider: The agent a first conversation starts with; later ones start with
    ///     the person's last choice.
    ///   - host: How the conversation opens files and links and shows notices; by default,
    ///     in the Mac's default apps.
    ///   - configuration: Storage, executables, environment, providers offered on first run
    ///     and a conversation the app saved itself; see `AgentChatConfiguration`.
    public init(folder: URL, key: String? = nil, instructions: String? = nil, tools: AgentToolConfiguration? = nil,
                provider: AgentChatProvider = .claude, host: AgentHostServices? = nil,
                configuration: AgentChatConfiguration = .init()) {
        self.folder = folder.standardizedFileURL
        self.key = key
        self.provider = provider
        self.host = host
        self.configuration = configuration
        self.instructions = instructions
        self.tools = tools
        ownsConfiguration = true
        source = .folder(folder.standardizedFileURL)
    }

    /// An agent for a project that is no folder, such as an app-wide assistant that acts
    /// only through the app's tools. `name` identifies the project, so the same name comes
    /// back to its conversations on every launch; the agent starts in an empty folder
    /// AgentKit keeps beside them. The other parameters are those of `init(folder:)`.
    ///
    /// ```swift
    /// let agent = AgentChat(projectNamed: "Assistant", instructions: Planner.instructions, tools: Planner.tools)
    /// ```
    public init(projectNamed name: String, key: String? = nil, instructions: String? = nil, tools: AgentToolConfiguration? = nil,
                provider: AgentChatProvider = .claude, host: AgentHostServices? = nil,
                configuration: AgentChatConfiguration = .init()) {
        folder = nil
        self.key = key
        self.provider = provider
        self.host = host
        self.configuration = configuration
        self.instructions = instructions
        self.tools = tools
        ownsConfiguration = true
        source = .project(name)
    }

    /// A chat in a workspace the app opened and owns itself, including its `shutdown()`.
    /// The workspace's own instructions and tools apply until the app sets the chat's.
    public init(workspace: AgentWorkspace, key: String? = nil, provider: AgentChatProvider = .claude, host: AgentHostServices? = nil) {
        folder = workspace.workingDirectory
        self.key = key
        self.provider = provider
        self.host = host
        configuration = AgentChatConfiguration()
        // Starts from the workspace's, so setting only one of them keeps the other.
        instructions = workspace.instructions
        tools = workspace.tools
        ownsConfiguration = false
        source = .workspace(workspace)
    }

    /// Opens the workspace and the conversation shown last, if not open yet. The view
    /// calls it when it appears; await it to work with `conversation` before that. It waits
    /// for a `shutdown()` asked for earlier to finish first.
    public func open() async {
        if phase == .ready, lifecycle == nil { return }
        await serially { await self.performOpen() }
    }

    /// Saves the draft, releases the conversation and lets go of the folder's workspace,
    /// which shuts down, stopping its agents, once no other chat holds it; a workspace the
    /// app gave the chat stays the app's to shut down. An `open()` under way finishes first,
    /// and a later one opens again. Call it from an app delegate's
    /// `applicationShouldTerminate` to finish before quitting; otherwise AgentKit does the
    /// same as the app terminates.
    public func shutdown() async {
        await serially { await self.performShutdown() }
    }

    /// Whether an `open()` or `shutdown()` is under way.
    var isChangingPhase: Bool { lifecycle != nil }

    /// Runs `body` after every `open()` and `shutdown()` asked for before it.
    private func serially(_ body: @escaping @MainActor () async -> Void) async {
        let previous = lifecycle
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        lifecycle = task
        await task.value
        if lifecycle == task { lifecycle = nil }
    }

    private func performOpen() async {
        guard phase != .ready else { return }
        phase = .opening
        do {
            let workspace: AgentWorkspace, lease: AgentWorkspaceLease?
            switch source {
            case .workspace(let given):
                (workspace, lease) = (given, nil)
            case .folder(let folder):
                workspace = try await AgentWorkspaces.acquire(.folder(folder), instructions: instructions, tools: tools,
                                                              configuration: configuration)
                lease = AgentWorkspaceLease(workspace)
            case .project(let name):
                workspace = try await AgentWorkspaces.acquire(.project(name), instructions: instructions, tools: tools,
                                                              configuration: configuration)
                lease = AgentWorkspaceLease(workspace)
            }
            adoptSavedConversation(in: workspace)
            let connection = workspace.resume(fallback: provider, key: key)
            do {
                try configure(connection.session, in: workspace)
            } catch {
                await lease?.release()
                throw error
            }
            self.lease = lease
            self.workspace = workspace
            AgentChatLifecycle.register(self)
            present(connection)
            phase = .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    /// Makes the app's own saved conversation the one to resume, while the workspace
    /// remembers none for this chat's key.
    private func adoptSavedConversation(in workspace: AgentWorkspace) {
        guard let saved = configuration.savedSession, workspace.remembered.session(for: key) == nil else { return }
        if workspace.remembered.preferences == nil {
            workspace.remember(AgentComposerPreferences(provider: saved.provider, providerID: saved.providerID,
                                                        model: nil, effort: nil, access: nil))
        }
        workspace.remember(session: saved.session, key: key)
    }

    private func performShutdown() async {
        AgentFolderChats.forget(self)
        let conversation = conversation
        self.conversation = nil
        if phase != .closed { phase = .closed }
        AgentChatLifecycle.unregister(self)
        if let conversation { closed(conversation) }
        try? await conversation?.flushDraft()
        conversation?.dispose()
        if let workspace, let session = conversation?.connection.session { unconfigure(session, in: workspace) }
        workspace = nil
        if let lease {
            self.lease = nil
            await lease.release()
        }
        onEvent?(.didShutDown)
    }

    /// Saves the draft and lets go of everything synchronously, as the app terminates and
    /// shuts the workspaces down itself.
    func closeForTermination() {
        AgentFolderChats.forget(self)
        let conversation = conversation
        self.conversation = nil
        phase = .closed
        if let conversation { closed(conversation) }
        try? conversation?.saveDraftNow()
        conversation?.dispose()
        workspace = nil
        lease?.forget()
        lease = nil
        onEvent?(.didShutDown)
    }

    /// Starts a new conversation with the provider, model and effort of the current one,
    /// and shows it in place of the current one, which is kept in the history. `onEvent`
    /// hears `.willStartConversation` first.
    public func startNewConversation() {
        guard let workspace else { return }
        onEvent?(.willStartConversation)
        let preferences = conversation?.newConversationPreferences
        if let preferences { workspace.remember(preferences) }
        show(workspace.startNew(fallback: provider, key: key), in: workspace, preferences: preferences)
    }

    /// Shows another conversation of this folder in place of the current one, such as one
    /// chosen from the history.
    public func show(_ snapshot: AgentChatSnapshot) {
        guard let workspace, snapshot.session != conversation?.connection.session else { return }
        workspace.remember(session: snapshot.session, key: key)
        show(workspace.connect(provider: snapshot.provider, providerID: snapshot.providerID, session: snapshot.session), in: workspace)
    }

    /// Gives this chat's conversations `tools` in place of the current ones, from the next
    /// time the agent starts, as `instructions` explains. Throws when their access differs
    /// from the workspace's, as `AgentWorkspace.configure` does, keeping the current ones.
    ///
    /// ```swift
    /// try agent.setTools(EditorTools.configuration(for: document))
    /// ```
    public func setTools(_ tools: AgentToolConfiguration?) throws {
        if let workspace, let session = conversation?.connection.session {
            try workspace.configure(session, instructions: instructions, tools: guarded(tools, for: session))
        }
        self.tools = tools
        ownsConfiguration = true
    }

    /// Sends `text`, with `attachments`, as the person's next message in the shown
    /// conversation, opening the chat first when it isn't open. The draft stays as it is,
    /// and while a turn runs the message is queued after it. Opened this way before its view
    /// appears, the conversation opens files and links with the chat's `host`, not the view's
    /// `.agentHostServices(_:)`.
    ///
    /// ```swift
    /// try await agent.submit("Tighten the cut at the playhead.", attachments: [frame])
    /// ```
    public func submit(_ text: String, attachments: [AgentChatAttachment] = []) async throws {
        if conversation == nil { await open() }
        guard let conversation else {
            if case .failed(let reason) = phase { throw ModelError(reason) }
            throw ModelError("The agent isn't open.")
        }
        // Before the chat has seen the conversation, its first revision could already hold
        // this turn, finished, and read as history: the turn's events would never come.
        // What the conversation held before sending is the history instead.
        if followedTurn == nil, let current = try? await conversation.connection.request(.read(session: conversation.connection.session)),
           followedTurn == nil, self.conversation === conversation {
            followTurn(in: current)
        }
        try await conversation.submit(text, attachments: attachments)
    }

    /// Puts `text` at the composer's insertion point and adds `attachments` to the draft,
    /// for the person to finish and send, such as a dictated request with a marked-up
    /// frame. Before a conversation is shown, it goes into the first one shown.
    ///
    /// ```swift
    /// agent.insert(text: "At \(timecode): ", attachments: [markup])
    /// agent.focus()
    /// ```
    public func insert(text: String, attachments: [AgentChatAttachment] = []) {
        guard let conversation else { pendingInserts.append((text, attachments)); return }
        conversation.insert(text: text, attachments: attachments)
    }

    /// Puts the keyboard in the composer, now or as soon as the conversation is shown.
    public func focus() {
        guard let conversation else { pendingFocus = true; return }
        conversation.focusComposer()
    }

    /// Stops the agent's turn and cancels its queued prompts.
    public func stop() { conversation?.stop() }

    /// Sets the shown conversation's native permission mode, such as `.acceptEdits`, from
    /// its next message; nil returns to the provider's default. Throws when the provider
    /// has none, or refuses it, as Auto is while `configuration.permissionPolicy` is set.
    public func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        if conversation == nil { await open() }
        guard let conversation else { throw ModelError("The agent isn't open.") }
        try await conversation.setNativePermissionMode(mode)
    }

    /// Lists the folder's past conversations to continue one.
    public func showHistory() { conversation?.showHistory() }

    /// Opens AgentKit's agent settings, where providers are added, signed in and updated.
    public func showSettings() {
        guard let workspace else { return }
        AgentSettingsWindowController.show(workspace.providerManagement)
    }

    /// Shows `connection`, with this chat's tools and instructions for it.
    private func show(_ connection: AgentConnection, in workspace: AgentWorkspace, preferences: AgentComposerPreferences? = nil) {
        // The workspace took these tools when the chat opened, so this doesn't fail; if it
        // did, the conversation would run without them, so the current one stays instead.
        guard (try? configure(connection.session, in: workspace)) != nil else { return }
        present(connection, preferences: preferences)
    }

    /// Gives `session` this chat's tools and instructions, unless an app's workspace keeps its own.
    private func configure(_ session: SessionId, in workspace: AgentWorkspace) throws {
        guard ownsConfiguration else {
            if let turnContext { workspace.setTurnContext(turnContext, for: session) }
            return
        }
        try workspace.configure(session, instructions: instructions, tools: guarded(tools, for: session))
        workspace.setTurnContext(turnContext, for: session)
    }

    /// The shown conversation configured again, after its instructions changed.
    private func configureShown() throws {
        guard let workspace, let session = conversation?.connection.session else { return }
        try configure(session, in: workspace)
    }

    /// `tools` refusing calls from `session` once this chat no longer shows it, as when a
    /// new conversation replaced it mid-turn: the app's tools act on what is shown now.
    private func guarded(_ tools: AgentToolConfiguration?, for session: SessionId) -> AgentToolConfiguration? {
        guard var tools else { return nil }
        let handle = tools.handle, shown = shownSession
        tools.handle = { call in
            guard shown.withLock({ $0 }) == session else { return .failure("The conversation was closed.") }
            return await handle(call)
        }
        return tools
    }

    /// Drops what this chat gave `session` once it no longer shows it, unless another chat
    /// still shows it, whose own it then takes.
    private func unconfigure(_ session: SessionId, in workspace: AgentWorkspace) {
        guard ownsConfiguration else { return }
        let other = AgentChatLifecycle.live.first {
            $0 !== self && $0.workspace === workspace && $0.conversation?.connection.session == session
        }
        if let other {
            try? other.configure(session, in: workspace)
        } else {
            workspace.removeConfiguration(for: session)
        }
    }

    private func present(_ connection: AgentConnection, preferences: AgentComposerPreferences? = nil) {
        let next = AgentConversationViewController(connection: connection, host: services())
        if let preferences { next.restorePreferences(defaults: nil, draft: preferences) { _ in } }
        let workspace = workspace
        next.onChange = { [weak next] in
            if let next { workspace?.remember(next.newConversationPreferences) }
        }
        next.onSnapshotChange = { [weak self, weak next] in
            guard let self, let next, self.conversation === next, let snapshot = next.snapshot else { return }
            let hasMessages = !snapshot.items.isEmpty
            if self.hasMessages != hasMessages { self.hasMessages = hasMessages }
            self.followTurn(in: snapshot)
        }
        next.onNewConversation = { [weak self] in self?.startNewConversation() }
        next.onShowConversation = { [weak self] in self?.show($0) }
        let previous = conversation
        // The person was typing or reading in the conversation it replaces, as after New
        // Conversation or choosing one from the history: the keyboard stays with them.
        if let previous, let responder = previous.view.window?.firstResponder as? NSView, responder.isDescendant(of: previous.view) {
            pendingFocus = true
        }
        if let previous { closed(previous) }
        conversation = next
        hasMessages = false
        followedTurn = nil
        shownAt = Date()
        shownSession.withLock { $0 = connection.session }
        onEvent?(.didShowConversation(connection.session))
        if pendingFocus { pendingFocus = false; next.focusComposer() }
        for insert in pendingInserts { next.insert(text: insert.text, attachments: insert.attachments) }
        pendingInserts = []
        if let previous {
            if let workspace, previous.connection.session != connection.session {
                unconfigure(previous.connection.session, in: workspace)
            }
            Task { try? await previous.flushDraft(); previous.dispose() }
        }
    }

    /// Reports that the shown conversation closed. A turn it was running may go on, so no
    /// `.turnDidEnd` is reported for it: `.didCloseConversation` ends following it.
    private func closed(_ conversation: AgentConversationViewController) {
        let session = conversation.connection.session
        shownSession.withLock { if $0 == session { $0 = nil } }
        turnRunning = false
        onEvent?(.didCloseConversation(session))
    }

    /// Reports the shown conversation's turns starting and ending. Turns are told apart by
    /// the prompt that began them, so one that started and finished between two revisions
    /// the chat saw is still reported, as a start and an end.
    private func followTurn(in snapshot: AgentChatSnapshot) {
        let session = snapshot.session
        let busy = snapshot.status == .working || snapshot.status == .waiting
        let latest = snapshot.turns?.last
        guard let followed = followedTurn else {
            // The first revision shown: earlier turns are history; one under way starts now,
            // and so does one that began since the chat showed the conversation, such as a
            // prompt `submit` sent that finished before the conversation was first read.
            followedTurn = .some(latest?.userItemID)
            let begunSinceShown = latest.map { $0.startedAt >= shownAt } ?? false
            if busy || begunSinceShown { turnRunning = true; onEvent?(.turnDidStart(session)) }
            if begunSinceShown, !busy {
                turnRunning = false
                onEvent?(.turnDidEnd(session, failed: snapshot.status == .failed || latest?.outcome == .failed))
            }
            return
        }
        if let id = latest?.userItemID, id != followed {
            if turnRunning { onEvent?(.turnDidEnd(session, failed: false)) }
            followedTurn = .some(id)
            turnRunning = true
            onEvent?(.turnDidStart(session))
        } else if busy, !turnRunning {
            turnRunning = true
            onEvent?(.turnDidStart(session))
        }
        if turnRunning, !busy {
            turnRunning = false
            onEvent?(.turnDidEnd(session, failed: snapshot.status == .failed || latest?.outcome == .failed))
            onTurnEnded?()
        }
    }

    /// The host's services, with the working folder as the directory and links and files
    /// opening in the Mac's default apps unless the host opens them.
    private func services() -> AgentHostServices {
        let directory = folder ?? workspace?.workingDirectory
        var services = host ?? environmentHost ?? AgentHostServices()
        services.directory = { directory?.path }
        services.isLocal = { true }
        if services.openBrowser == nil {
            services.openBrowser = { NSWorkspace.shared.open($0) }
        }
        if services.openFile == nil, let directory {
            services.openFile = { path, _, _ in
                let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : directory.appendingPathComponent(path)
                NSWorkspace.shared.open(url)
            }
        }
        return services
    }
}
