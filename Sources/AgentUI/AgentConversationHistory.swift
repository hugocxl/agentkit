import AgentCore
import Foundation

/// Past conversations a new one can continue, without their views: the ones kept in the
/// library (archived or cleared), then the ones a provider's CLI saved for the folder.
/// AgentKit's history picker draws one, and a host draws its own the same way: call
/// `load()`, show `entries`, and `continue` the chosen one.
@MainActor
public final class AgentConversationHistory: ObservableObject {
    /// A past conversation.
    public struct Entry: Identifiable, Hashable, Sendable {
        public enum Source: Hashable, Sendable {
            /// Kept in the library: reopens under its own identity.
            case kept(AgentSavedConversation)
            /// Saved by a provider's CLI: continues in a conversation of its own.
            case provider(AgentHistoryEntry)
        }

        public var id: String
        public var title: String
        /// Where it comes from and when, such as "Claude Code · Work · 2 hr. ago".
        public var detail: String
        public var provider: AgentChatProvider
        /// When it last changed or was closed.
        public var date: Date?
        public var source: Source

        /// Whether it can be deleted for good, as only kept conversations can.
        public var canDelete: Bool {
            if case .kept = source { return true }
            return false
        }
    }

    /// The newest first, kept ones before the provider's.
    @Published public private(set) var entries: [Entry] = []
    /// What the list holds, such as that older conversations were left out.
    @Published public private(set) var note: String?
    @Published public private(set) var isLoading = false
    /// Why the last load, continue or delete failed.
    @Published public private(set) var error: String?

    private let project: ProjectId
    private let excluding: SessionId?
    private let providers: () -> [AgentProviderConfig]
    private let history: (() async throws -> AgentHistoryReply)?
    private let importHistory: ((AgentHistoryEntry, SessionId) async throws -> AgentChatSnapshot)?
    private let library: ((AgentConversationLibraryRequest) async throws -> AgentConversationLibraryReply)?

    /// The history of `connection`'s project, leaving out `excluding`, such as the
    /// conversation that shows it. `providers` names the accounts that saved them.
    public init(connection: AgentConnection, excluding: SessionId? = nil,
                providers: @escaping () -> [AgentProviderConfig] = { [] }) {
        project = connection.project
        self.excluding = excluding
        self.providers = providers
        history = connection.history
        importHistory = connection.importHistory
        library = connection.library
    }

    init(project: ProjectId, excluding: SessionId?, providers: @escaping () -> [AgentProviderConfig],
         history: (() async throws -> AgentHistoryReply)?,
         importHistory: ((AgentHistoryEntry, SessionId) async throws -> AgentChatSnapshot)?,
         library: ((AgentConversationLibraryRequest) async throws -> AgentConversationLibraryReply)?) {
        self.project = project
        self.excluding = excluding
        self.providers = providers
        self.history = history
        self.importHistory = importHistory
        self.library = library
    }

    /// Whether the backend keeps any history to show.
    public var isAvailable: Bool { history != nil || library != nil }

    /// Lists the past conversations again.
    public func load() async throws {
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            var kept: [AgentSavedConversation] = []
            if let library, case .list(let list) = try await library(.list(project: project)) { kept = list }
            let reply = try await history?() ?? AgentHistoryReply(entries: [])
            try Task.checkCancellation()
            show(kept: kept.filter { $0.session != excluding }, reply: reply)
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
            throw error
        }
    }

    private func show(kept: [AgentSavedConversation], reply: AgentHistoryReply) {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        let now = Date()
        let keptEntries = kept.map { conversation in
            let closed = conversation.closedAt.map { " · closed " + formatter.localizedString(for: $0, relativeTo: now) } ?? ""
            let expires = conversation.expiresAt.map { " · deleted " + formatter.localizedString(for: $0, relativeTo: now) } ?? ""
            return Entry(id: "kept:" + conversation.session.description, title: conversation.title,
                         detail: (conversation.origin == .cleared ? "Cleared" : "Archived") + " · " + conversation.provider.name + closed + expires,
                         provider: conversation.provider, date: conversation.closedAt, source: .kept(conversation))
        }
        let configs = providers()
        let saved = reply.entries.map { entry in
            Entry(id: entry.id, title: entry.title,
                  detail: Self.source(entry, providers: configs) + " · " + formatter.localizedString(for: entry.updatedAt, relativeTo: now),
                  provider: entry.provider, date: entry.updatedAt, source: .provider(entry))
        }
        entries = keptEntries + saved
        note = reply.truncated ? "Showing the newest \(AgentHistoryReply.maxEntries) conversations. Older results were omitted by the server."
            : entries.isEmpty ? "No other saved conversations in this folder."
            : keptEntries.isEmpty ? "Conversations saved for this folder" : "Archived conversations first, then provider sessions for this folder"
    }

    /// Who saved a past conversation: its provider's name, with the account's when it has one of its own.
    static func source(_ entry: AgentHistoryEntry, providers: [AgentProviderConfig]) -> String {
        guard let config = providers.first(where: { $0.id == entry.providerID }), config.title != entry.provider.name else {
            return entry.provider.name
        }
        return "\(entry.provider.name) · \(config.title)"
    }

    /// The entries whose title, provider or detail hold every word of `query`.
    public func search(_ query: String) -> [Entry] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return entries }
        return entries.filter { entry in
            let text = (entry.title + " " + entry.detail + " " + entry.provider.name).lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }

    /// Continues `entry`: a kept conversation reopens under its own identity; a
    /// provider's continues in `session`, which may be an unused conversation that takes
    /// it over. The reply is the conversation to show, which may be another one that
    /// already continues it.
    public func `continue`(_ entry: Entry, in session: SessionId = SessionId()) async throws -> AgentChatSnapshot {
        error = nil
        do {
            switch entry.source {
            case .kept(let conversation):
                guard let library else { throw ModelError("This backend can't reopen conversations.") }
                guard case .snapshot(let snapshot) = try await library(.reopen(session: conversation.session)) else {
                    throw ModelError("The backend didn't reopen the conversation.")
                }
                entries.removeAll { $0.id == entry.id }
                return snapshot
            case .provider(let saved):
                guard let importHistory else { throw ModelError("This backend can't continue saved conversations.") }
                return try await importHistory(saved, session)
            }
        } catch {
            if !(error is CancellationError) { self.error = error.localizedDescription }
            throw error
        }
    }

    /// Deletes a kept conversation for good: its transcript, checkpoints and attachments.
    /// Ask first; it can't be undone.
    public func delete(_ entry: Entry) async throws {
        guard case .kept(let conversation) = entry.source, let library else {
            throw ModelError("Only archived conversations can be deleted.")
        }
        error = nil
        do {
            _ = try await library(.delete(session: conversation.session,
                                          confirmation: AgentConversationLibraryRequest.deleteConfirmation(for: conversation.session)))
            entries.removeAll { $0.id == entry.id }
        } catch {
            self.error = error.localizedDescription
            throw error
        }
    }
}
