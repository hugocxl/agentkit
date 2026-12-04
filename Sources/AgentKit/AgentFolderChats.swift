import Foundation

/// The chats `AgentChatView(folder:)` shows, one per folder and key, kept apart from the
/// views so a conversation and its running turn outlive them: closing an inspector, switching
/// tabs or closing a window and opening it again shows the same chat, still working.
///
/// A chat stays while a view shows it. Once none does, it stays while its turn runs or waits
/// on the person, then for `idleGrace` more, and is then shut down, saving its draft and
/// letting go of its workspace; the next view opens it again, on the same conversation.
/// `shutdown()` on it, or the app terminating, ends it at once.
@MainActor
enum AgentFolderChats {
    private struct Key: Hashable {
        let folder: String
        let key: String?
    }

    private final class Entry {
        let chat: AgentChat
        /// The views showing it.
        var views = 0
        /// The shutdown waiting out `idleGrace` once no view shows it.
        var release: Task<Void, Never>?
        init(_ chat: AgentChat) { self.chat = chat }
    }

    private static var entries: [Key: Entry] = [:]
    /// How long a chat no view shows, and whose turn ended, stays open: long enough that
    /// hiding and showing it again doesn't restart its agent.
    static var idleGrace: Duration = .seconds(300)

    private static func key(_ folder: URL, _ key: String?) -> Key { Key(folder: folder.standardizedFileURL.path, key: key) }

    /// The folder's chat for `key`, made with the rest the first time; later views' instructions
    /// and tools are applied by the view, while `provider` and `configuration` are the first's.
    static func chat(folder: URL, key: String?, instructions: String?, tools: AgentToolConfiguration?, provider: AgentChatProvider,
                     configuration: AgentChatConfiguration) -> AgentChat {
        if let entry = entries[Self.key(folder, key)] { return entry.chat }
        let chat = AgentChat(folder: folder, key: key, instructions: instructions, tools: tools, provider: provider,
                             configuration: configuration)
        entries[Self.key(folder, key)] = Entry(chat)
        return chat
    }

    /// The chat kept for `folder` and `key`, if any.
    static func existing(folder: URL, key: String?) -> AgentChat? { entries[Self.key(folder, key)]?.chat }

    /// A view shows `chat`.
    static func attach(_ chat: AgentChat) {
        guard let folder = chat.folder else { return }
        let key = Self.key(folder, chat.key)
        // A view SwiftUI kept while its chat was let go of brings the chat back.
        if entries[key] == nil { entries[key] = Entry(chat) }
        guard let entry = entries[key], entry.chat === chat else { return }
        entry.views += 1
        entry.release?.cancel()
        entry.release = nil
        chat.onTurnEnded = nil
    }

    /// A view stopped showing `chat`.
    static func detach(_ chat: AgentChat) {
        guard let folder = chat.folder, let entry = entries[Self.key(folder, chat.key)], entry.chat === chat else { return }
        entry.views = max(0, entry.views - 1)
        if entry.views == 0 { scheduleRelease(entry) }
    }

    /// Forgets `chat`, as its `shutdown()` began.
    static func forget(_ chat: AgentChat) {
        guard let folder = chat.folder else { return }
        let key = Self.key(folder, chat.key)
        guard let entry = entries[key], entry.chat === chat else { return }
        entry.release?.cancel()
        chat.onTurnEnded = nil
        entries[key] = nil
    }

    /// Shuts `entry`'s chat down after `idleGrace`, or once its turn ends and the grace passed.
    private static func scheduleRelease(_ entry: Entry) {
        entry.release?.cancel()
        entry.chat.onTurnEnded = nil
        guard !entry.chat.isWorking else {
            // Wait for the turn, then give it the grace from then.
            entry.chat.onTurnEnded = { [weak entry] in
                guard let entry, entry.views == 0 else { return }
                scheduleRelease(entry)
            }
            return
        }
        let grace = idleGrace
        entry.release = Task { [weak entry] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let entry, entry.views == 0 else { return }
            guard !entry.chat.isWorking else { return scheduleRelease(entry) }
            await entry.chat.shutdown()
        }
    }
}
