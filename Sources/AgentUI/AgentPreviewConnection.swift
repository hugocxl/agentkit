import AgentCore
import Foundation

extension AgentConnection {
    /// An offline conversation for SwiftUI previews, UI tests and demos: no CLI, account,
    /// network request or model. It opens on `transcript` and answers every message by
    /// streaming `reply` word by word, so the composer, Stop and streaming all work.
    ///
    /// ```swift
    /// #Preview {
    ///     AgentConversationView(connection: .preview())
    ///         .frame(width: 340, height: 600)
    /// }
    /// ```
    ///
    /// Each place in the source that calls it keeps one conversation, so written inline in a
    /// `body` that SwiftUI evaluates again it goes on with the same conversation rather than
    /// starting over. Different arguments at the same place start a new one.
    public static func preview(
        transcript: [AgentChatItem] = AgentPreviewConversation.sampleTranscript,
        reply: String = AgentPreviewConversation.sampleReply,
        provider: AgentChatProvider = .claude,
        fileID: String = #fileID, line: Int = #line, column: Int = #column
    ) -> AgentConnection {
        let conversation = AgentPreviewConversations.shared.conversation(
            at: "\(fileID):\(line):\(column)", transcript: transcript, reply: reply, provider: provider)
        var connection = AgentConnection(session: conversation.session, project: conversation.project, provider: provider,
                                         request: { try await conversation.handle($0) },
                                         observe: { conversation.observations.stream(session: conversation.session) })
        connection.capabilities = []
        return connection
    }
}

/// The preview conversation of each call site, so a view's body evaluated again keeps it.
final class AgentPreviewConversations: @unchecked Sendable {
    static let shared = AgentPreviewConversations()
    private let lock = NSLock()
    private var conversations: [String: (arguments: Int, conversation: AgentPreviewConversation)] = [:]

    func conversation(at site: String, transcript: [AgentChatItem], reply: String,
                      provider: AgentChatProvider) -> AgentPreviewConversation {
        var hasher = Hasher()
        hasher.combine(transcript); hasher.combine(reply); hasher.combine(provider)
        let arguments = hasher.finalize()
        return lock.withLock {
            if let kept = conversations[site], kept.arguments == arguments { return kept.conversation }
            let conversation = AgentPreviewConversation(transcript: transcript, reply: reply, provider: provider)
            conversations[site] = (arguments, conversation)
            return conversation
        }
    }
}

/// The scripted conversation behind `AgentConnection.preview(transcript:reply:provider:)`.
public actor AgentPreviewConversation {
    /// A short exchange showing headings, code and a table.
    public static let sampleTranscript: [AgentChatItem] = [
        .init(kind: .user, text: "What can you do in this app?"),
        .init(kind: .assistant, text: """
        ## A conversation in your app
        This is **AgentKit's offline preview**. The transcript, composer, code blocks and tables are native AppKit views.

        ```swift
        AgentChatView(folder: projectFolder)
        ```

        | Module | Responsibility |
        | --- | --- |
        | AgentCore | Shared models and transport |
        | AgentRuntime | Local CLI conversations |
        | AgentUI | Native conversation interface |

        Type a message below to watch a reply stream in.
        """),
    ]
    /// What the preview answers every message with.
    public static let sampleReply = "Your message arrived through the connection interface. A real provider streams into this same native view. No model was called in this preview."

    nonisolated let session = SessionId()
    nonisolated let project = ProjectId()
    nonisolated let observations = AgentChangeBroadcaster()
    private var snapshot: AgentChatSnapshot
    private let reply: String
    private var generation = UUID()

    init(transcript: [AgentChatItem], reply: String, provider: AgentChatProvider) {
        self.reply = reply
        snapshot = AgentChatSnapshot(session: session, project: project, provider: provider, revision: 1, items: transcript)
    }

    func handle(_ request: AgentChatRequest) throws -> AgentChatSnapshot {
        switch request {
        case .create, .read: return snapshot
        case .submit(_, let prompt): start(prompt.text)
        case .send(_, let text, _, _, _, _, _): start(text)
        case .interrupt: finish()
        case .setPlan(_, let enabled): snapshot.planMode = enabled; publish()
        case .setAccess(_, let access): snapshot.accessMode = access; publish()
        case .close: generation = UUID(); snapshot.status = .closed; publish()
        default: throw ModelError("This preview conversation is offline. Connect a provider to use this.")
        }
        return snapshot
    }

    private func start(_ text: String) {
        generation = UUID()
        let current = generation
        snapshot.items.append(.init(kind: .user, text: text))
        let id = UUID().uuidString
        snapshot.items.append(.init(id: id, kind: .assistant, text: "", isComplete: false))
        snapshot.status = .working
        publish()
        let words = reply.split(separator: " ")
        Task {
            for word in words {
                try? await Task.sleep(for: .milliseconds(45))
                guard append(String(word) + " ", to: id, generation: current) else { return }
            }
            if current == generation { finish() }
        }
    }

    private func append(_ text: String, to id: String, generation current: UUID) -> Bool {
        guard current == generation, let index = snapshot.items.firstIndex(where: { $0.id == id }) else { return false }
        snapshot.items[index].text += text
        publish()
        return true
    }

    /// Ends the reply in progress, as a finished or interrupted turn does.
    private func finish() {
        generation = UUID()
        for index in snapshot.items.indices where !snapshot.items[index].isComplete { snapshot.items[index].isComplete = true }
        snapshot.status = .idle
        publish()
    }

    private func publish() {
        snapshot.revision += 1
        observations.publish(.init(session: session, revision: snapshot.revision))
    }
}
