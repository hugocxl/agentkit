import SwiftUI
import os

/// The whole agent in one view: a native conversation backed by the Claude Code, Codex or
/// other agent CLI installed on the Mac, working in a folder.
///
/// ```swift
/// import AgentKit
///
/// .inspector(isPresented: $showsAgent) {
///     AgentChatView(folder: projectFolder)
/// }
/// ```
///
/// It opens the folder's workspace off the main actor, resumes the conversation shown last,
/// remembers the person's provider and model, starts new conversations in place, and saves
/// drafts and stops agents when the app quits. It draws as the native app around it does and
/// fits a narrow inspector column. Configure it as `AgentConversationView`, with
/// `.agentTheme(_:)` (`.agentTheme(.glass)` for translucent panes over an inspector),
/// `.agentStyle(_:)` and `.agentHostServices(_:)`, and add `AgentConversationCommands` to
/// the app's `.commands` for an Agent menu.
///
/// Keep an `AgentChat` and pass it to `init(_:header:emptyState:)` when the app shows the
/// agent's title or activity, or controls it, from elsewhere. A `header` sits above the
/// conversation in every state, opening and failed included, and an `emptyState` replaces
/// the greeting above the composer while the conversation is empty:
///
/// ```swift
/// AgentChatView(agent) {
///     HStack { Spacer(); Button("New Conversation", systemImage: "square.and.pencil") { agent.startNewConversation() } }
///         .padding(8)
/// } emptyState: {
///     Button("Tighten the edit") { Task { try await agent.submit("Tighten the edit.") } }
/// }
/// ```
@MainActor
public struct AgentChatView<Header: View, EmptyState: View>: View {
    private enum Source {
        case chat(AgentChat)
        case folder(URL, key: String?, instructions: String?, tools: AgentToolConfiguration?, provider: AgentChatProvider,
                    configuration: AgentChatConfiguration)
    }
    private let source: Source
    private let header: Header
    private let emptyState: EmptyState

    /// An agent working in `folder`. See
    /// `AgentChat.init(folder:key:instructions:tools:provider:host:configuration:)` for the
    /// parameters; another folder or key shows that one's agent. `header` and `emptyState`
    /// are optional, as for `init(_:header:emptyState:)`.
    ///
    /// The agent outlives the view: hiding the inspector, switching tabs or closing the window
    /// leaves its turn running, and the next view of the same folder and key shows it again.
    /// Once no view shows it and its turn has ended, it shuts down after a few idle minutes,
    /// or as the app quits; showing it again then resumes the same conversation. Instructions
    /// and tools the view is given later apply to it, from the agent's next start as
    /// `AgentChat.instructions` explains; `provider` and `configuration` are the first view's.
    ///
    /// Each document window passes its own tools, and a key so it keeps a conversation of
    /// its own when other documents share the folder:
    ///
    /// ```swift
    /// AgentChatView(folder: document.folder, key: document.id.uuidString,
    ///               instructions: "Help edit this video using the app's tools.",
    ///               tools: videoTools)
    /// ```
    public init(folder: URL, key: String? = nil, instructions: String? = nil, tools: AgentToolConfiguration? = nil,
                provider: AgentChatProvider = .claude, configuration: AgentChatConfiguration = .init(),
                @ViewBuilder header: () -> Header = { EmptyView() },
                @ViewBuilder emptyState: () -> EmptyState = { EmptyView() }) {
        source = .folder(folder.standardizedFileURL, key: key, instructions: instructions, tools: tools, provider: provider,
                         configuration: configuration)
        self.header = header()
        self.emptyState = emptyState()
    }

    /// Shows `chat`, which the app keeps for its state and controls, with an optional
    /// `header` above the conversation and `emptyState` in place of its greeting.
    public init(_ chat: AgentChat, @ViewBuilder header: () -> Header = { EmptyView() },
                @ViewBuilder emptyState: () -> EmptyState = { EmptyView() }) {
        source = .chat(chat)
        self.header = header()
        self.emptyState = emptyState()
    }

    public var body: some View {
        switch source {
        case .chat(let chat):
            AgentChatContent(chat: chat, header: header, emptyState: emptyState)
        case .folder(let folder, let key, let instructions, let tools, let provider, let configuration):
            AgentFolderChat(folder: folder, key: key, instructions: instructions, tools: tools, provider: provider,
                            configuration: configuration, header: header, emptyState: emptyState)
                .id([folder.path, key ?? ""])
        }
    }
}

/// Shows the folder's chat, which `AgentFolderChats` keeps while the view comes and goes,
/// with the instructions and tools the view is given now.
private struct AgentFolderChat<Header: View, EmptyState: View>: View {
    @State private var chat: AgentChat
    let instructions: String?
    let tools: AgentToolConfiguration?
    let header: Header
    let emptyState: EmptyState

    init(folder: URL, key: String?, instructions: String?, tools: AgentToolConfiguration?, provider: AgentChatProvider,
         configuration: AgentChatConfiguration, header: Header, emptyState: EmptyState) {
        // The registry makes a chat only the first time, so SwiftUI dropping all but the
        // first value here wastes nothing.
        _chat = State(initialValue: AgentFolderChats.chat(folder: folder, key: key, instructions: instructions, tools: tools,
                                                          provider: provider, configuration: configuration))
        self.instructions = instructions
        self.tools = tools
        self.header = header
        self.emptyState = emptyState
    }

    var body: some View {
        AgentChatContent(chat: chat, header: header, emptyState: emptyState)
            .background(AgentFolderChatSync(chat: chat, instructions: instructions, tools: tools))
            .onAppear { AgentFolderChats.attach(chat) }
            .onDisappear { AgentFolderChats.detach(chat) }
    }
}

/// Gives the chat the instructions and tools the view has now, each time it updates: tools
/// carry closures SwiftUI can't compare, so it can't tell when they changed.
private struct AgentFolderChatSync: NSViewRepresentable {
    let chat: AgentChat
    let instructions: String?
    let tools: AgentToolConfiguration?

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        if chat.instructions != instructions { chat.instructions = instructions }
        guard tools != nil || chat.tools != nil else { return }
        do {
            try chat.setTools(tools)
        } catch {
            Logger(subsystem: "AgentKit", category: "chat").error("agent_chat_tools_refused reason=\(error.localizedDescription, privacy: .public)")
        }
    }
}

private struct AgentChatContent<Header: View, EmptyState: View>: View {
    let chat: AgentChat
    let header: Header
    let emptyState: EmptyState
    @Environment(\.agentHostServices) private var host

    var body: some View {
        VStack(spacing: 0) {
            header
            Group {
                switch chat.phase {
                case .ready:
                    if let conversation = chat.conversation {
                        AgentConversationView(controller: conversation)
                            .background(AgentEmptyStateHost(conversation: conversation, content: emptyState))
                    }
                case .opening:
                    AgentChatOpening()
                        .frame(minWidth: 260, idealWidth: 380, maxWidth: .infinity, minHeight: 240, idealHeight: 560, maxHeight: .infinity)
                case .failed(let reason):
                    ContentUnavailableView {
                        Label("The agent couldn’t open", systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(reason)
                    } actions: {
                        Button("Try Again") { Task { await chat.open() } }
                    }
                    .frame(minWidth: 260, idealWidth: 380, maxWidth: .infinity, minHeight: 240, idealHeight: 560, maxHeight: .infinity)
                case .closed:
                    ContentUnavailableView {
                        Label("The agent is closed", systemImage: "bubble")
                    } description: {
                        Text("Your conversations are kept. Reopen it to carry on where you left off.")
                    } actions: {
                        Button("Reopen") { Task { await chat.open() } }
                    }
                    .frame(minWidth: 260, idealWidth: 380, maxWidth: .infinity, minHeight: 240, idealHeight: 560, maxHeight: .infinity)
                }
            }
        }
        .task {
            if chat.environmentHost == nil { chat.environmentHost = host }
            await chat.open()
        }
    }
}

/// The workspace opening: nothing for a moment, so a fast open never flickers, then a
/// spinner that says what it waits for, and, when it takes long, that it still does.
private struct AgentChatOpening: View {
    @State private var shown = false
    @State private var slow = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(slow ? "Still opening the agent…" : "Opening the agent…")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 24)
        .opacity(shown ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: shown)
        .accessibilityElement(children: .combine)
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            shown = true
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            slow = true
        }
    }
}

/// Puts the app's empty state into the conversation, where AgentKit lays it out above the
/// composer, and keeps it current as the view updates. Without one, nothing changes.
private struct AgentEmptyStateHost<Content: View>: NSViewRepresentable {
    let conversation: AgentConversationViewController
    let content: Content

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        guard Content.self != EmptyView.self else { return }
        // Bottom-aligned, so it sits just above the composer as the greeting does. Its own
        // hosting view starts a new SwiftUI tree, so the app's environment is carried over
        // whole: tint, custom keys and `@Environment` objects. The color scheme is the
        // conversation's, which is the app's unless `.agentTheme` pins another.
        var environment = context.environment
        environment.colorScheme = conversation.theme.interfaceIsDark ? .dark : .light
        let root = AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .environment(\.self, environment))
        if let hosting = conversation.emptyStateView as? NSHostingView<AnyView> {
            hosting.rootView = root
        } else {
            let hosting = NSHostingView(rootView: root)
            hosting.sizingOptions = []
            conversation.emptyStateView = hosting
        }
    }
}
