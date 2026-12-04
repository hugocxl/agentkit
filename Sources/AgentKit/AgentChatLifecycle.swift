import AppKit
import os

/// The app's open shared workspaces, one per project's storage, shared by every chat for
/// the project so they share its storage lock and a hidden chat's agent keeps working.
///
/// Each chat holds the workspace while it is open. The workspace shuts down when the last
/// chat lets go of it, never while another chat still shows one of its conversations, and a
/// later open of the project waits for that shutdown, which holds the storage's lock.
@MainActor
enum AgentWorkspaces {
    /// What a shared workspace is for.
    enum Project: Sendable {
        /// A folder, by its stable ID.
        case folder(URL)
        /// A project with no folder, by name.
        case project(String)

        var id: ProjectId {
            switch self {
            case .folder(let folder): ProjectId(stableFor: folder)
            case .project(let name): ProjectId(named: name)
            }
        }
    }

    private final class Entry {
        let opening: Task<AgentWorkspace, Error>
        /// Set once it opened.
        var workspace: AgentWorkspace?
        /// The chats holding it, including those still waiting for it to open.
        var holders = 0
        /// What it was opened with, to tell a later chat asking for others that it gets these.
        let launch: AgentLaunchOptions
        init(_ opening: Task<AgentWorkspace, Error>, launch: AgentLaunchOptions) { self.opening = opening; self.launch = launch }
    }
    private static var entries: [String: Entry] = [:]
    /// Workspaces shutting down, by storage; the project opens again once its shutdown ends.
    private static var closing: [String: (workspace: AgentWorkspace, done: Task<Void, Never>)] = [:]
    /// Where workspaces are kept when a chat doesn't say; tests use a temporary folder.
    static var storageRoot: URL?

    /// The workspace's storage directory, which one workspace at a time may hold.
    static func key(_ workspace: AgentWorkspace) -> String { workspace.storageDirectory.standardizedFileURL.path }

    /// `storage`, or the tests' folder in place of the default.
    static func storage(_ storage: AgentStorage) -> AgentStorage {
        guard let storageRoot, storage == .applicationSupport else { return storage }
        return AgentStorage(root: storageRoot, layout: storage.layout)
    }

    /// The project's workspace, opened with `instructions`, `tools` and `configuration` if
    /// this is the first chat to ask, held until `release(_:)`.
    static func acquire(_ project: Project, instructions: String?, tools: AgentToolConfiguration?,
                        configuration: AgentChatConfiguration) async throws -> AgentWorkspace {
        let storage = storage(configuration.storage), launch = configuration.launch
        let key = storage.directory(for: project.id).standardizedFileURL.path
        let entry: Entry
        if let open = entries[key] {
            entry = open
            let ignored = ignoredLaunchOptions(launch, open: open.launch)
            if !ignored.isEmpty {
                Logger(subsystem: "AgentKit", category: "lifecycle").warning(
                    "agent_workspace_launch_options_ignored differing=\(ignored.joined(separator: ","), privacy: .public): the project's workspace is already open with others, which it keeps")
            }
        } else {
            let previous = closing[key]?.done
            entry = Entry(Task {
                await previous?.value
                // Opening reads and locks the storage: off the main actor.
                return try await Task.detached(priority: .userInitiated) {
                    let policy = configuration.permissionPolicy
                    let workspace = switch project {
                    case .folder(let folder):
                        try AgentWorkspace(folder: folder, instructions: instructions, tools: tools, storage: storage, launch: launch,
                                           permissionPolicy: policy)
                    case .project(let name):
                        try AgentWorkspace(projectNamed: name, instructions: instructions, tools: tools, storage: storage, launch: launch,
                                           permissionPolicy: policy)
                    }
                    workspace.stallLimits = configuration.stallLimits
                    workspace.keepsMacAwakeWhileWorking = configuration.keepsMacAwakeWhileWorking
                    if let recording = configuration.sessionRecording { workspace.sessionRecording = recording }
                    return workspace
                }.value
            }, launch: launch)
            entries[key] = entry
        }
        entry.holders += 1
        do {
            let workspace = try await entry.opening.value
            entry.workspace = workspace
            AgentChatLifecycle.observeTermination()
            return workspace
        } catch {
            entry.holders -= 1
            if entry.holders == 0, entries[key] === entry { entries[key] = nil }
            throw error
        }
    }

    /// The parts of `launch` that differ from `open`'s, by name only: the environment may
    /// hold secrets.
    static func ignoredLaunchOptions(_ launch: AgentLaunchOptions, open: AgentLaunchOptions) -> [String] {
        var differing: [String] = []
        if launch.executables != open.executables { differing.append("executables") }
        if launch.environment != open.environment { differing.append("environment") }
        if launch.providers != open.providers { differing.append("providers") }
        if launch.inheritsBillingCredentials != open.inheritsBillingCredentials { differing.append("inheritsBillingCredentials") }
        return differing
    }

    /// The key `workspace` was opened under. Found by identity, not worked out again from its
    /// folder: a link on the way may lead elsewhere by now, or the folder be gone, and the
    /// workspace must still be let go of.
    private static func openKey(of workspace: AgentWorkspace) -> String? {
        entries.first { $0.value.workspace === workspace }?.key
    }

    /// Lets go of `workspace`, shutting it down off the main actor when no other chat holds it.
    static func release(_ workspace: AgentWorkspace) async {
        guard let key = openKey(of: workspace), let entry = entries[key] else { return }
        entry.holders -= 1
        guard entry.holders <= 0 else { return }
        entries[key] = nil
        let done = Task { await shutDown(workspace) }
        closing[key] = (workspace, done)
        await done.value
        if closing[key]?.done == done { closing[key] = nil }
    }

    /// Whether `workspace` is open and held by more than one chat.
    static func holders(of workspace: AgentWorkspace) -> Int {
        guard let key = openKey(of: workspace), let entry = entries[key] else { return 0 }
        return entry.holders
    }

    /// Every workspace open or shutting down, forgotten, for the app's termination.
    static func takeAll() -> [AgentWorkspace] {
        let all = entries.values.compactMap(\.workspace) + closing.values.map(\.workspace)
        entries = [:]
        closing = [:]
        return all
    }

    /// `workspace.shutdown()` on a dispatch worker, which it may block for seconds, never a
    /// Swift cooperative thread.
    private static func shutDown(_ workspace: AgentWorkspace) async {
        await withCheckedContinuation { finished in
            DispatchQueue.global(qos: .userInitiated).async {
                workspace.shutdown()
                finished.resume()
            }
        }
    }
}

/// A chat's hold on its folder's shared workspace. Dropping a chat without `shutdown()` lets
/// go of it too, so the workspace shuts down once no chat shows the folder.
final class AgentWorkspaceLease: @unchecked Sendable {
    /// Confined to the main actor; nil once let go.
    private var workspace: AgentWorkspace?

    init(_ workspace: AgentWorkspace) { self.workspace = workspace }

    /// Lets go of the workspace.
    @MainActor func release() async {
        guard let workspace else { return }
        self.workspace = nil
        await AgentWorkspaces.release(workspace)
    }

    /// Lets go without releasing, as the app's termination shuts every workspace down itself.
    @MainActor func forget() { workspace = nil }

    deinit {
        guard let workspace else { return }
        Task { @MainActor in await AgentWorkspaces.release(workspace) }
    }
}

/// Saves drafts and shuts workspaces down as the app terminates, so a SwiftUI app needs no
/// app delegate for it.
@MainActor
enum AgentChatLifecycle {
    private final class Weak { weak var chat: AgentChat?; init(_ chat: AgentChat) { self.chat = chat } }
    private static var chats: [Weak] = []
    private static var observer: NSObjectProtocol?
    /// How long termination waits for workspaces to shut down.
    static var terminationTimeout: TimeInterval = 5

    /// The chats open now.
    static var live: [AgentChat] { chats.compactMap(\.chat) }

    /// Tracks `chat` until it shuts down, and makes sure the app's termination is observed.
    static func register(_ chat: AgentChat) {
        chats.removeAll { $0.chat == nil || $0.chat === chat }
        chats.append(Weak(chat))
        observeTermination()
    }

    static func unregister(_ chat: AgentChat) {
        chats.removeAll { $0.chat == nil || $0.chat === chat }
    }

    static func observeTermination() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { terminate() }
        }
    }

    /// The app is quitting and no task will run again, so this works synchronously: it saves
    /// every chat's draft on the main thread, then shuts every workspace down at once on
    /// dispatch workers and waits for them, at most `terminationTimeout`. It never waits on
    /// the main queue or a task, so it can't deadlock when the termination was started from
    /// a main-queue job, as `reply(toApplicationShouldTerminate:)` from a task is.
    static func terminate() {
        let live = live
        chats = []
        for chat in live { chat.closeForTermination() }
        let workspaces = AgentWorkspaces.takeAll()
        guard !workspaces.isEmpty else { return }
        let finished = DispatchGroup()
        finished.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            DispatchQueue.concurrentPerform(iterations: workspaces.count) { workspaces[$0].shutdown() }
            finished.leave()
        }
        if finished.wait(timeout: .now() + terminationTimeout) == .timedOut {
            Logger(subsystem: "AgentKit", category: "lifecycle").error("Agent workspaces were still shutting down as the app quit.")
        }
    }
}
