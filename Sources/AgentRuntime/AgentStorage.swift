import Foundation
import AgentCore

/// Where an app keeps its agents: one folder of conversations, drafts and choices per
/// project, and one `agent-providers.json` with the providers the person added, shared by
/// every project so they add and sign in to an agent once for the app.
///
/// The default keeps everything in the app's Application Support folder. An app that kept
/// its own `AgentWorkspace` storage before names that folder and its layout, so its saved
/// conversations and providers carry on:
///
/// ```swift
/// // Conversations were in .../Planner/Agents/<project>, providers in .../Planner/Agents/agent-providers.json.
/// let storage = AgentStorage(root: .applicationSupportDirectory.appending(path: "Planner/Agents"), layout: .flat)
/// let agent = AgentChat(folder: projectFolder, configuration: .init(storage: storage))
/// ```
public struct AgentStorage: Sendable, Hashable {
    /// How the projects' folders sit in `root`.
    public enum Layout: Sendable, Hashable {
        /// `<root>/Workspaces/<project>`; a project without a folder works in its own empty
        /// `<root>/Folders/<project>`.
        case standard
        /// `<root>/<project>`, beside `agent-providers.json`; a project without a folder
        /// works in its own `<root>/Folders/<project>`, or, if it already worked in the
        /// `<root>/Workspace` such projects once shared, there still. This is the layout
        /// apps that built their own workspaces on AgentKit 1.x used.
        case flat
    }

    /// The folder holding the providers file and every project's folder.
    public var root: URL
    /// How the projects' folders sit in `root`.
    public var layout: Layout

    /// Storage in `root`, laid out as `layout`.
    public init(root: URL, layout: Layout = .standard) {
        self.root = root.standardizedFileURL
        self.layout = layout
    }

    /// `AgentKit` in the app's Application Support folder, inside the container for a
    /// sandboxed app; see `AgentWorkspace.applicationSupportDirectory`.
    public static var applicationSupport: AgentStorage { AgentStorage(root: AgentWorkspace.applicationSupportDirectory) }

    /// The app's providers, as `AgentProviderStore.shared(url:)` keeps them.
    public var providersFile: URL { root.appendingPathComponent("agent-providers.json") }

    /// Where `project` keeps its conversations, drafts and choices.
    public func directory(for project: ProjectId) -> URL {
        switch layout {
        case .standard: root.appendingPathComponent("Workspaces/\(project)", isDirectory: true)
        case .flat: root.appendingPathComponent(project.description, isDirectory: true)
        }
    }

    /// The folder agents of `project`, which has no folder of its own, start in. Agents
    /// resume their own sessions by this folder, so it never moves.
    public func workingDirectory(forProjectWithoutFolder project: ProjectId) -> URL {
        let own = root.appendingPathComponent("Folders/\(project)", isDirectory: true)
        guard layout == .flat else { return own }
        // A shared folder lets one project's agent read what another's wrote, so only a
        // project that already worked there, before it had a folder of its own, stays.
        let shared = root.appendingPathComponent("Workspace", isDirectory: true)
        let manager = FileManager.default
        if !manager.fileExists(atPath: own.path), manager.fileExists(atPath: directory(for: project).path),
           manager.fileExists(atPath: shared.path) {
            return shared
        }
        return own
    }
}

/// How a workspace starts agents, beyond the conversation: which executables, with what
/// environment, and which agents an app offers before the person added any.
///
/// ```swift
/// var launch = AgentLaunchOptions()
/// launch.executables[.codex] = Bundle.main.url(forResource: "codex-wrapper", withExtension: "sh")
/// launch.environment["MY_APP_SOCKET"] = socketPath
/// launch.providers = [.claude, .codex]
/// ```
public struct AgentLaunchOptions: Sendable {
    /// Executables to run in place of the ones found on the person's search path, such as a
    /// wrapper script the app bundles for one agent.
    public var executables: [AgentChatProvider: URL]
    /// Variables added to every agent's environment, over what it inherits.
    public var environment: [String: String]
    /// The agents written to the app's empty provider list the first time it is opened, in
    /// the order the composer lists them, so the person can start without adding one. Once
    /// the list was saved, as when the person changes it, this is never applied again.
    /// Empty by default: the conversation then offers to add a provider.
    public var providers: [AgentChatProvider]
    /// Whether agents get the Anthropic API key or auth token the app inherited from its
    /// environment or the person's shell profile (`ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`,
    /// `CLAUDE_CODE_OAUTH_TOKEN`). Off by default, because with one of them Claude Code bills
    /// that API account per token instead of the Claude subscription the person signed in
    /// with, without saying so. Turn it on only for an app whose people are expected to pay
    /// through such a key. A key the person adds under Variables in Agent Settings is passed
    /// either way, and wins over the inherited one.
    public var inheritsBillingCredentials: Bool
    /// How long closed conversations are kept.
    public var retention: AgentConversationRetention

    /// Options with every part optional.
    public init(executables: [AgentChatProvider: URL] = [:], environment: [String: String] = [:],
                providers: [AgentChatProvider] = [], inheritsBillingCredentials: Bool = false,
                retention: AgentConversationRetention = .keepClosed) {
        self.executables = executables
        self.environment = environment
        self.providers = providers
        self.inheritsBillingCredentials = inheritsBillingCredentials
        self.retention = retention
    }
}
