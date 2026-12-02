import Foundation
import AgentCore

/// Owns local CLI conversations for one working directory. Keep this object alive
/// while conversations run and call `shutdown()` before the host exits.
public final class AgentWorkspace: @unchecked Sendable {
    public let project: ProjectId
    public let workingDirectory: URL
    public let storageDirectory: URL
    private let applicationToolsOnly: Bool
    private let files: AgentLocalFiles
    private let ownership: FileLock
    private let lifecycle = NSLock()
    private var didShutdown = false
    private struct Identity: Codable, Equatable { var project: ProjectId; var directory: String }
    private let runtime: AgentRuntimeService

    /// Creates an independent workspace. `storageDirectory` must be dedicated to
    /// this workspace; reuse it and `project` to restore saved conversations.
    /// Provider executables otherwise resolve from the user's CLI search path. Pass one
    /// `providers` store to every workspace so the person adds providers once for the app;
    /// without it each workspace keeps its own in `storageDirectory`.
    public init(workingDirectory: URL, storageDirectory: URL,
                project: ProjectId,
                executables: [AgentChatProvider: URL] = [:],
                environment: [String: String] = [:], instructions: String? = nil,
                tools: AgentToolConfiguration? = nil, retention: AgentConversationRetention = .keepClosed,
                providers: AgentProviderStore? = nil) throws {
        try tools?.validate()
        self.applicationToolsOnly = tools?.applicationOnly == true
        self.project = project
        self.workingDirectory = workingDirectory.standardizedFileURL
        self.storageDirectory = storageDirectory.standardizedFileURL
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
        let resolve: @Sendable (ProjectId) throws -> String = { id in
            guard id == project else { throw ServiceError(.unknownProject, "This conversation belongs to another workspace.") }
            return directory.path
        }
        runtime = try AgentRuntimeService(storageDirectory: storageDirectory.appendingPathComponent("conversations"),
            modelCacheDirectory: storageDirectory.appendingPathComponent("models"), executables: executables,
            environment: environment, tools: tools, retention: retention, providers: providers,
            projectDirectory: { URL(fileURLWithPath: try resolve($0)) },
            launchContext: { _, _ in .init(instructions: instructions) })
        // A deleted conversation's draft goes with it.
        let drafts = self.storageDirectory.appendingPathComponent("drafts", isDirectory: true)
        runtime.conversationDeleted = { session in
            try? FileManager.default.removeItem(at: drafts.appendingPathComponent("\(session).json"))
            // Its stashed drafts too; AgentUI keeps them beside the draft.
            try? FileManager.default.removeItem(at: drafts.appendingPathComponent("\(session).stash", isDirectory: true))
        }
    }

    /// Configured agent providers and their health checks for this workspace.
    public var providers: AgentProviderStore { runtime.providers }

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
        if applicationToolsOnly {
            connection.capabilities = [.modelSelection, .attachments, .promptQueue, .steering]
            // Provider history can contain unrestricted coding sessions with different tools.
            connection.history = nil; connection.importHistory = nil; connection.composerContext = nil
        }
        return connection
    }

    /// The conversation a host shows by default and the composer choices a new one starts
    /// with, kept in `storageDirectory` so the host needs no settings of its own.
    public struct Remembered: Codable, Equatable, Sendable {
        public var session: SessionId?
        public var preferences: AgentComposerPreferences?
        public init(session: SessionId? = nil, preferences: AgentComposerPreferences? = nil) {
            self.session = session; self.preferences = preferences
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
    public func remember(session: SessionId) {
        var record = remembered
        guard record.session != session else { return }
        record.session = session
        writeRemembered(record)
    }

    /// Opens the remembered conversation on its remembered provider, or starts one when
    /// there is none. `fallback` is the provider a first conversation starts with.
    public func resume(fallback: AgentChatProvider = .claude) -> AgentConnection {
        let record = remembered
        guard let session = record.session else { return startNew(fallback: fallback) }
        return connect(provider: record.preferences?.provider ?? fallback, providerID: record.preferences?.providerID, session: session)
    }

    /// Starts a new conversation with the remembered choices and remembers it as the one to resume.
    public func startNew(fallback: AgentChatProvider = .claude) -> AgentConnection {
        var record = remembered
        let session = SessionId()
        record.session = session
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
