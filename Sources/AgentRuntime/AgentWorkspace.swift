import Foundation
import AgentCore

/// Owns local CLI conversations for one working directory. Keep this object alive
/// while conversations run and call `shutdown()` before the host exits.
public final class AgentWorkspace: @unchecked Sendable {
    /// The project the workspace's conversations belong to.
    public let project: ProjectId
    /// The folder providers work in.
    public let workingDirectory: URL
    /// Where the workspace keeps its conversations, drafts and choices.
    public let storageDirectory: URL
    /// The instructions conversations run with unless `configure` gave them their own.
    public let instructions: String?
    /// The app's tools conversations run with unless `configure` gave them their own.
    public let tools: AgentToolConfiguration?
    private let applicationToolsOnly: Bool
    private let files: AgentLocalFiles
    private let ownership: FileLock
    private let lifecycle = NSLock()
    private var didShutdown = false
    private struct Identity: Codable, Equatable { var project: ProjectId; var directory: String }
    /// Internal so tests can see what conversations launch with.
    let runtime: AgentRuntimeService
    /// Instructions single conversations were given in place of the workspace's, by conversation.
    private let conversationInstructions = AgentLocked<[SessionId: String?]>([:])
    private let stallLimitsValue = AgentLocked(AgentStallLimits())
    private let inheritsCredentials = AgentLocked(false)

    /// Creates an independent workspace. `storageDirectory` must be dedicated to
    /// this workspace; reuse it and `project` to restore saved conversations.
    /// Provider executables otherwise resolve from the user's CLI search path. Pass one
    /// `providers` store to every workspace so the person adds providers once for the app;
    /// without it each workspace keeps its own in `storageDirectory`. `permissionPolicy` is
    /// in place before the workspace resumes any conversation; see `permissionPolicy`.
    public init(workingDirectory: URL, storageDirectory: URL,
                project: ProjectId,
                executables: [AgentChatProvider: URL] = [:],
                environment: [String: String] = [:], instructions: String? = nil,
                tools: AgentToolConfiguration? = nil, retention: AgentConversationRetention = .keepClosed,
                providers: AgentProviderStore? = nil, permissionPolicy: AgentPermissionPolicy? = nil) throws {
        try tools?.validate()
        self.applicationToolsOnly = tools?.applicationOnly == true
        self.project = project
        self.workingDirectory = workingDirectory.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.instructions = instructions
        self.tools = tools
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workingDirectory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ModelError("The working directory does not exist.")
        }
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        ownership = try FileLock.tryLock(storageDirectory.appendingPathComponent("workspace.lock"))
        let identityURL = storageDirectory.appendingPathComponent("workspace.json")
        let identity = Identity(project: project, directory: workingDirectory.resolvingSymlinksInPath().standardizedFileURL.path)
        if FileManager.default.fileExists(atPath: identityURL.path) {
            let saved = try JSONDecoder().decode(Identity.self, from: Data(contentsOf: identityURL))
            guard saved == identity else { throw ModelError("This storage directory belongs to another workspace.") }
        } else {
            try AtomicFile.write(JSONEncoder().encode(identity), to: identityURL)
        }
        files = try AgentLocalFiles(directory: self.workingDirectory, project: project)
        let directory = self.workingDirectory
        let ownInstructions = conversationInstructions, stallLimits = stallLimitsValue, credentials = inheritsCredentials
        let resolve: @Sendable (ProjectId) throws -> String = { id in
            guard id == project else { throw ServiceError(.unknownProject, "This conversation belongs to another workspace.") }
            return directory.path
        }
        runtime = try AgentRuntimeService(storageDirectory: storageDirectory.appendingPathComponent("conversations"),
            modelCacheDirectory: storageDirectory.appendingPathComponent("models"), executables: executables,
            environment: environment, tools: tools, retention: retention, providers: providers,
            permissionPolicy: permissionPolicy, projectDirectory: { URL(fileURLWithPath: try resolve($0)) },
            launchContext: { session, _ in
                // Read at each launch: the login shell's variables may arrive after opening.
                let inherited = credentials.value
                    ? AgentLaunchEnvironment.billingCredentials(in: AgentLoginEnvironment.shared.inherited()) : [:]
                var context = AgentLaunchContext(instructions: ownInstructions.value[session] ?? instructions,
                                                 stallLimits: stallLimits.value)
                // Under the provider's own variables: a key the person set for it wins.
                context.inheritedEnvironment = inherited
                return context
            })
        // A deleted conversation's draft goes with it.
        let drafts = self.storageDirectory.appendingPathComponent("drafts", isDirectory: true)
        runtime.conversationDeleted = { session in
            try? FileManager.default.removeItem(at: drafts.appendingPathComponent("\(session).json"))
            // Its stashed drafts too; AgentUI keeps them beside the draft.
            try? FileManager.default.removeItem(at: drafts.appendingPathComponent("\(session).stash", isDirectory: true))
        }
    }

    /// A workspace for `folder` with everything else chosen for you: the folder's stable
    /// `ProjectId`, a storage directory of its own in `storage`, and the providers of
    /// `storage`, which every such workspace shares, so the person adds and signs in
    /// providers once for the whole app.
    /// Reopening the same folder on a later launch restores its conversations.
    ///
    /// ```swift
    /// let workspace = try AgentWorkspace(folder: projectFolder, tools: tools)
    /// let connection = workspace.resume()      // the conversation shown last, or a new one
    /// ```
    ///
    /// Opening reads and locks the storage, so call it off the main actor. It throws when
    /// `folder` is not a directory or another process has the same folder open. Pass
    /// `storage` to keep workspaces somewhere else, such as an app group container or where
    /// the app kept them before, and `launch` for the agents' executables and environment.
    public convenience init(folder: URL, instructions: String? = nil, tools: AgentToolConfiguration? = nil,
                            storage: AgentStorage = .applicationSupport, launch: AgentLaunchOptions = .init(),
                            permissionPolicy: AgentPermissionPolicy? = nil) throws {
        try self.init(workingDirectory: folder, project: ProjectId(stableFor: folder), instructions: instructions,
                      tools: tools, storage: storage, launch: launch, permissionPolicy: permissionPolicy)
    }

    /// A workspace for a project that is no folder, such as an app-wide assistant whose
    /// agent acts only through the app's tools. `name` gives it the stable
    /// `ProjectId(named:)`; its agents start in an empty folder AgentKit keeps in `storage`
    /// (see `AgentStorage.workingDirectory(forProjectWithoutFolder:)`).
    ///
    /// ```swift
    /// let workspace = try AgentWorkspace(projectNamed: "Assistant", instructions: "Plan the person's day.", tools: tools)
    /// ```
    ///
    /// Call it off the main actor, as `init(folder:)`.
    public convenience init(projectNamed name: String, instructions: String? = nil, tools: AgentToolConfiguration? = nil,
                            storage: AgentStorage = .applicationSupport, launch: AgentLaunchOptions = .init(),
                            permissionPolicy: AgentPermissionPolicy? = nil) throws {
        let project = ProjectId(named: name)
        let directory = storage.workingDirectory(forProjectWithoutFolder: project)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try self.init(workingDirectory: directory, project: project, instructions: instructions, tools: tools,
                      storage: storage, launch: launch, permissionPolicy: permissionPolicy)
    }

    private convenience init(workingDirectory: URL, project: ProjectId, instructions: String?, tools: AgentToolConfiguration?,
                             storage: AgentStorage, launch: AgentLaunchOptions,
                             permissionPolicy: AgentPermissionPolicy?) throws {
        let providers = AgentProviderStore.shared(url: storage.providersFile)
        Self.seed(providers, with: launch.providers)
        try self.init(workingDirectory: workingDirectory, storageDirectory: storage.directory(for: project), project: project,
                      executables: launch.executables, environment: launch.environment, instructions: instructions,
                      tools: tools, retention: launch.retention, providers: providers,
                      permissionPolicy: permissionPolicy)
        inheritsBillingCredentials = launch.inheritsBillingCredentials
    }

    /// Writes `kinds` to `store` when it was never saved, so a first run offers them.
    private static func seed(_ store: AgentProviderStore, with kinds: [AgentChatProvider]) {
        guard !kinds.isEmpty, store.settings.providers.isEmpty, !FileManager.default.fileExists(atPath: store.url.path) else { return }
        var unique: [AgentChatProvider] = []
        for kind in kinds where !unique.contains(kind) { unique.append(kind) }
        do {
            try FileManager.default.createDirectory(at: store.url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            _ = try store.write(AgentProviderSettings(providers: unique.map { .builtIn($0) }))
        } catch {
            AgentLog.error("Offering the app's agents failed: \(error.localizedDescription)")
        }
    }

    /// Whether agents started from now on get the Anthropic credentials the app inherited;
    /// off by default. See `AgentLaunchOptions.inheritsBillingCredentials` for what it costs.
    public var inheritsBillingCredentials: Bool {
        get { inheritsCredentials.value }
        set { inheritsCredentials.value = newValue }
    }

    /// Where `init(folder:)` keeps workspaces and the app's providers: `AgentKit` in the
    /// app's Application Support folder, named by its bundle ID (inside the container for a
    /// sandboxed app). An executable without a bundle ID uses its process name.
    public static var applicationSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let app = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        return base.appendingPathComponent(app, isDirectory: true).appendingPathComponent("AgentKit", isDirectory: true)
    }

    /// Configured agent providers and their health checks for this workspace.
    public var providers: AgentProviderStore { runtime.providers }

    /// How long an Agent Client Protocol agent may stay silent during a prompt before its
    /// conversation says so, and before AgentKit stops it. Applies to providers started from
    /// now on.
    public var stallLimits: AgentStallLimits {
        get { stallLimitsValue.value }
        set { stallLimitsValue.value = newValue }
    }

    /// The host's rules for tool approvals in this workspace's conversations, asked before
    /// their approvals, access mode or the person; nil, the default, changes nothing.
    ///
    /// ```swift
    /// // Reads inside the project run; the network is off limits; everything else is asked.
    /// let policy = AgentPermissionPolicy { request in
    ///     switch request.kind {
    ///     case .network: return .deny(reason: "This app keeps agents offline.")
    ///     case .read where request.pathsAreInside(): return .allow
    ///     default: return .ask
    ///     }
    /// }
    /// let workspace = try AgentWorkspace(folder: projectFolder, permissionPolicy: policy)
    /// ```
    ///
    /// A workspace resumes the conversations a quit or crash cut short as it opens, so give
    /// it the policy as it opens. Assigned later, it decides every approval asked from then
    /// on. A turn already running in a mode that asks about nothing goes on as follows:
    /// Claude Code leaves Accept edits or Auto at once, so its next tool call is asked about;
    /// Codex in Full access, and an ACP agent in its own full-access or auto mode, fix that
    /// mode as the turn starts, so the turn finishes unasked, the conversation says so, and
    /// the policy covers everything from the next message. Stop such a turn to hold it to the
    /// policy sooner. See `AgentPermissionPolicy` for what it sees.
    public var permissionPolicy: AgentPermissionPolicy? {
        get { runtime.permissionPolicy }
        set { runtime.permissionPolicy = newValue }
    }

    /// Where provider traffic is recorded, for reproducing a provider's behaviour offline;
    /// nil, the default unless `AGENTKIT_RECORD_SESSIONS` names a folder, records nothing.
    /// See `AgentSessionRecording` for what a recording holds.
    public var sessionRecording: AgentSessionRecording? {
        get { runtime.sessionRecording }
        set { runtime.sessionRecording = newValue }
    }

    /// Gives conversation `session` its own instructions and app tools in place of the
    /// workspace's, from the next time its provider starts: as when two windows show
    /// conversations in one folder, each acting on a document of its own. Nil gives it none.
    ///
    /// The tools' access must match the workspace's, as its checkpoints, history and access
    /// modes follow it: `.applicationOnly` tools in a workspace made with such tools, and any
    /// other kind in one made without. A conversation whose provider thread ran other tools
    /// starts a fresh thread, keeping its transcript.
    public func configure(_ session: SessionId, instructions: String?, tools: AgentToolConfiguration?) throws {
        try runtime.setTools(tools, for: session)
        conversationInstructions.withValue { $0[session] = .some(instructions) }
    }

    /// Gives conversation `session` the workspace's own instructions and tools again.
    public func removeConfiguration(for session: SessionId) {
        runtime.removeTools(for: session)
        runtime.removeTurnContext(for: session)
        conversationInstructions.withValue { $0[session] = nil }
    }

    /// Ambient live context prepended to each user prompt on the wire without mutating
    /// static system instructions (preserving provider prompt caches).
    public var turnContext: (@Sendable () async -> String?)? {
        get { runtime.turnContext }
        set { runtime.turnContext = newValue }
    }

    /// Sets a per-turn context provider for a single conversation in place of the workspace's default.
    public func setTurnContext(_ context: (@Sendable () async -> String?)?, for session: SessionId) {
        runtime.setTurnContext(context, for: session)
    }

    /// Removes any conversation-specific turn context provider for `session`.
    public func removeTurnContext(for session: SessionId) {
        runtime.removeTurnContext(for: session)
    }

    /// Whether the Mac stays awake, though its display may sleep, while any conversation
    /// works or runs agents. On by default.
    public var keepsMacAwakeWhileWorking: Bool {
        get { runtime.keepsMacAwakeWhileWorking }
        set { runtime.keepsMacAwakeWhileWorking = newValue }
    }

    /// Agent settings' access to the providers, with each one's models as this workspace
    /// lists them; pass it to `AgentSettingsWindowController.show(_:)`.
    public var providerManagement: AgentProviderManagement {
        let runtime = runtime, project = project
        return runtime.providers.management { config, refresh in
            try await runtime.modelCatalog(AgentModelCatalogRequest(project: project, provider: config.kind, forceRefresh: refresh,
                                                                    providerID: config.id, includeHidden: true)).models
        }
    }

    /// Reads subscription usage limits for signed-in providers.
    public func usageLimits(_ request: AgentUsageLimitsRequest = .init()) async -> AgentUsageLimitsReply {
        await runtime.usageLimits(request)
    }

    /// Creates a connection without starting a CLI. Sending the first prompt starts it.
    /// Reuse a session ID to reopen a saved conversation.
    public func connect(provider: AgentChatProvider, providerID: String? = nil, session: SessionId = SessionId()) -> AgentConnection {
        var connection = AgentConnection(session: session, project: project, provider: provider,
                                         request: { [runtime] in try await runtime.handle($0) },
                                         observe: { [runtime] in runtime.observe(session: session) })
        connection.providerID = providerID
        connection.workingDirectory = workingDirectory
        connection.draftURL = storageDirectory.appendingPathComponent("drafts/\(session).json")
        connection.conversation = { [runtime] in try await runtime.conversation($0) }
        connection.attachment = { [runtime] in try await runtime.attachment($0) }
        connection.library = { [runtime] in try await runtime.library($0) }
        if !applicationToolsOnly { connection.checkpoint = { [runtime] in try await runtime.checkpoint($0) } }
        connection.files = { [files] in try await files.handle($0) }
        connection.models = { [runtime, project] provider, refresh in
            try await runtime.modelCatalog(.init(project: project, provider: provider, forceRefresh: refresh)).models
        }
        connection.modelsForProvider = { [runtime, project] provider, providerID, refresh in
            try await runtime.modelCatalog(.init(project: project, provider: provider, forceRefresh: refresh, providerID: providerID)).models
        }
        connection.modelCatalog = { [runtime] request in try await runtime.modelCatalog(request) }
        connection.providers = { [runtime] in runtime.providers.refreshingState() }
        connection.providerManagement = providerManagement
        connection.usageLimits = { [runtime] in await runtime.usageLimits($0) }
        connection.history = { [runtime, project] in try await runtime.history(.init(project: project)) }
        connection.importHistory = { [runtime, project] entry, session in
            try await runtime.importHistory(.init(session: session, project: project, provider: entry.provider,
                                                 providerSession: entry.providerSession, providerID: entry.providerID))
        }
        connection.composerContext = { [runtime, project] provider in
            try await runtime.composerContext(.init(project: project, provider: provider, forceRefresh: true))
        }
        connection.capabilities.insert(.nativePermissionModes)
        connection.nativePermissionModeUnavailable = { [runtime] in runtime.nativePermissionModeRefusal($0) }
        if applicationToolsOnly {
            connection.capabilities = [.modelSelection, .attachments, .promptQueue, .steering]
            connection.nativePermissionModeUnavailable = nil
            // Provider history can contain unrestricted coding sessions with different tools.
            connection.history = nil; connection.importHistory = nil; connection.composerContext = nil
        }
        return connection
    }

    /// The conversation a host shows by default and the composer choices a new one starts
    /// with, kept in `storageDirectory` so the host needs no settings of its own.
    public struct Remembered: Codable, Equatable, Sendable {
        /// The conversation `resume()` opens.
        public var session: SessionId?
        /// The provider, model and effort a new conversation starts with.
        public var preferences: AgentComposerPreferences?
        /// The conversation each key opens, as for `resume(fallback:key:)`; absent from
        /// records saved before keys.
        public var keyed: [String: SessionId]?
        /// What to remember; everything is optional.
        public init(session: SessionId? = nil, preferences: AgentComposerPreferences? = nil, keyed: [String: SessionId]? = nil) {
            self.session = session; self.preferences = preferences; self.keyed = keyed
        }

        /// The conversation `key`'s view opens; the folder's own for nil.
        public func session(for key: String?) -> SessionId? {
            guard let key else { return session }
            return keyed?[key]
        }

        mutating func set(_ session: SessionId, for key: String?) {
            guard let key else { self.session = session; return }
            var keyed = self.keyed ?? [:]
            keyed[key] = session
            self.keyed = keyed
        }
    }

    private var rememberedURL: URL { storageDirectory.appendingPathComponent("remembered.json") }

    /// Read once, then kept in memory, so a host may call `remember` as often as its
    /// conversation changes without touching the disk unless the choices did.
    private let rememberedLock = NSLock()
    private var rememberedCache: Remembered?

    /// What was last remembered; empty when nothing was, or the record can't be read.
    public var remembered: Remembered {
        rememberedLock.lock()
        defer { rememberedLock.unlock() }
        if let rememberedCache { return rememberedCache }
        let record = (try? Data(contentsOf: rememberedURL)).flatMap { try? JSONDecoder().decode(Remembered.self, from: $0) } ?? Remembered()
        rememberedCache = record
        return record
    }

    /// Records the composer's provider, model and effort for the next conversation.
    public func remember(_ preferences: AgentComposerPreferences) {
        var record = remembered
        guard record.preferences != preferences else { return }
        record.preferences = preferences
        writeRemembered(record)
    }

    /// Makes `session` the conversation `resume` opens, such as one the host saved itself
    /// before it let the workspace remember: moving to `resume` keeps the person's conversation.
    /// With a `key`, it is the one `resume(fallback:key:)` opens for that key.
    public func remember(session: SessionId, key: String? = nil) {
        var record = remembered
        guard record.session(for: key) != session else { return }
        record.set(session, for: key)
        writeRemembered(record)
    }

    /// Opens the remembered conversation on its remembered provider, or starts one when
    /// there is none. `fallback` is the provider a first conversation starts with.
    ///
    /// `key` keeps a conversation of its own, such as a document's identifier, so two
    /// windows on one folder each come back to theirs; nil opens the folder's.
    public func resume(fallback: AgentChatProvider = .claude, key: String? = nil) -> AgentConnection {
        let record = remembered
        guard let session = record.session(for: key) else { return startNew(fallback: fallback, key: key) }
        return connect(provider: record.preferences?.provider ?? fallback, providerID: record.preferences?.providerID, session: session)
    }

    /// Starts a new conversation with the remembered choices and remembers it as the one to
    /// resume, for `key` when one is given.
    public func startNew(fallback: AgentChatProvider = .claude, key: String? = nil) -> AgentConnection {
        var record = remembered
        let session = SessionId()
        record.set(session, for: key)
        writeRemembered(record)
        return connect(provider: record.preferences?.provider ?? fallback, providerID: record.preferences?.providerID, session: session)
    }

    private func writeRemembered(_ record: Remembered) {
        rememberedLock.lock()
        rememberedCache = record
        rememberedLock.unlock()
        do { try AtomicFile.write(JSONEncoder().encode(record), to: rememberedURL) }
        catch { AgentLog.error("Remembering the conversation failed: \(error.localizedDescription)") }
    }

    /// Interrupts running work, durably saves conversations, and finishes observers.
    /// Run off the main thread: process shutdown and the persistence flush can block.
    public func shutdown() {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard !didShutdown else { return }
        didShutdown = true
        runtime.shutdown()
        ownership.unlock()
    }

    deinit { shutdown() }
}
