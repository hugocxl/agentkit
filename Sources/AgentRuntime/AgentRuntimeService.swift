import Foundation
import AgentCore
import os

/// Host-provided context for a provider process. Conversation and fork identities
/// are managed by the runtime and cannot be overridden by the host.
public struct AgentLaunchContext: Sendable {
    /// Variables added to the provider's environment, over the service's own.
    public var environment: [String: String]
    /// A folder searched first for the provider's executable and the tools it runs.
    public var executableDirectory: String?
    /// Instructions the provider follows in this conversation, beside its own.
    public var instructions: String?
    /// How long an Agent Client Protocol agent may stay silent during a prompt before the
    /// conversation says so, and before AgentKit stops it; the defaults when nil.
    public var stallLimits: AgentStallLimits?
    /// Rules for this conversation's tool approvals, asked before the service's own
    /// `permissionPolicy`; see `AgentPermissionPolicy`.
    public var permissionPolicy: AgentPermissionPolicy?
    /// Variables the provider inherits under its own configuration, unlike `environment`:
    /// a variable the person set for the provider in Agent Settings replaces one of these.
    var inheritedEnvironment: [String: String] = [:]

    /// A launch context; every part is optional.
    public init(environment: [String: String] = [:], executableDirectory: String? = nil, instructions: String? = nil,
                stallLimits: AgentStallLimits? = nil, permissionPolicy: AgentPermissionPolicy? = nil) {
        self.environment = environment; self.executableDirectory = executableDirectory; self.instructions = instructions
        self.stallLimits = stallLimits; self.permissionPolicy = permissionPolicy
    }
}

/// How long an Agent Client Protocol agent (OpenCode, Gemini, Antigravity and other ACP
/// agents) may go without a word while a prompt waits on it.
///
/// Some agents reason, compact or run tools of their own for a long time without reporting
/// anything, so silence alone doesn't mean the agent is stuck. After `noticeAfter` the
/// conversation says the agent hasn't responded for that long and that Stop ends the turn,
/// and keeps waiting. Only after `stopAfter`, when set, does AgentKit stop the agent itself
/// and fail the turn, which loses what it was doing. A question waiting on the person pauses
/// the count, and any word from the agent restarts it.
public struct AgentStallLimits: Sendable, Equatable {
    /// Silence after which the conversation shows a notice; 10 minutes by default.
    public var noticeAfter: TimeInterval
    /// The same while a tool the agent reported, or one of the app's tools, runs; an hour by default.
    public var noticeAfterWhileToolsRun: TimeInterval
    /// Silence after which AgentKit stops the agent and fails the turn; an hour by default.
    /// Nil never stops it: the person decides with Stop.
    public var stopAfter: TimeInterval?
    /// The same while a tool runs; nil by default, as a build or test run may take hours.
    public var stopAfterWhileToolsRun: TimeInterval?

    /// Limits in seconds; the defaults suit agents that report their progress.
    public init(noticeAfter: TimeInterval = 10 * 60, noticeAfterWhileToolsRun: TimeInterval = 60 * 60,
                stopAfter: TimeInterval? = 60 * 60, stopAfterWhileToolsRun: TimeInterval? = nil) {
        self.noticeAfter = noticeAfter
        self.noticeAfterWhileToolsRun = noticeAfterWhileToolsRun
        self.stopAfter = stopAfter
        self.stopAfterWhileToolsRun = stopAfterWhileToolsRun
    }
}

/// A durable, multi-project agent backend for applications and transport servers.
/// The host owns project identities, resolves their folders, and forwards the
/// change notifications over its transport. Storage uses the same conversation
/// layout as AgentWorkspace; existing records need no conversion.
public final class AgentRuntimeService: @unchecked Sendable {
    let sessions: AgentSessions
    /// The providers conversations can run, and their settings and health.
    public let providers: AgentProviderStore
    private let usageLimitsService: AgentUsageLimitsService
    private let composer: AgentComposerContextService
    let models: AgentModelCatalogService
    /// Provider history, where the provider's environment says it is: read at each use, as
    /// the login shell's variables may still be on their way when the service opens.
    private let historyStore: @Sendable () -> AgentHistory
    /// Reads provider history synchronously; replaced in tests to see where it runs.
    var listHistory: @Sendable (String, Set<String>) -> AgentHistoryReply
    private let titles: AgentTitles
    private let projectDirectory: @Sendable (ProjectId) throws -> URL
    private let observations = AgentChangeBroadcaster()
    private let ownership: FileLock?
    /// Model and command discovery providers, which no conversation owns.
    let discoveries = AgentProcessTracker()
    private let lifecycle = NSLock()
    private var didShutdown = false
    /// Left once the first shutdown has finished, for any other to wait on.
    private let shutDown = DispatchGroup()
    /// Tests learn here that a shutdown was admitted, before it stops anything.
    var shutdownAdmitted: (@Sendable () -> Void)?
    private let applicationToolsOnly: Bool
    /// The tools conversations run unless given their own.
    private let serviceTools: AgentToolConfiguration?
    /// Tools a host gave single conversations in place of the service's, with their signatures.
    private let conversationTools = AgentLocked<[SessionId: (tools: AgentToolConfiguration?, signature: String?)]>([:])
    /// Ambient per-turn context supplied to providers on each user turn without mutating static system instructions.
    private let defaultTurnContext = AgentLocked<(@Sendable () async -> String?)?>(nil)
    private let conversationTurnContexts = AgentLocked<[SessionId: @Sendable () async -> String?]>([:])
    /// Held while any conversation works, so the Mac doesn't idle-sleep mid-turn.
    let sleepAssertion = AgentSleepAssertion(reason: "Agents are working")
    private let keepAwake = OSAllocatedUnfairLock(initialState: true)
    private let working = OSAllocatedUnfairLock(initialState: false)
    private let recordingValue = AgentLocked<AgentSessionRecording?>(AgentRuntimeService.environmentRecording())
    private let policyValue = AgentLocked<AgentPermissionPolicy?>(nil)
    /// The provider process groups this launch runs, for the next one should it crash.
    let processLedger: AgentProcessLedger

    /// The recording `AGENTKIT_RECORD_SESSIONS` asks for, said in the log, as it records
    /// prompts and answers without the host having chosen it.
    private static func environmentRecording() -> AgentSessionRecording? {
        let recording = AgentSessionRecording.fromEnvironment()
        if let recording {
            AgentLog.logger.notice("session_recording_on source=environment folder=\(recording.directory.path, privacy: .private)")
        }
        return recording
    }

    /// Where provider traffic is recorded, for reproducing a provider's behaviour offline;
    /// nil, the default, records nothing. It starts as `AGENTKIT_RECORD_SESSIONS` asks, and
    /// applies to provider processes started from now on. See `AgentSessionRecording`.
    public var sessionRecording: AgentSessionRecording? {
        get { recordingValue.value }
        set { recordingValue.value = newValue }
    }

    /// The host's rules for tool approvals, asked before the conversation's approvals, its
    /// access mode or the person; nil, the default, leaves approvals as they are. It is read
    /// at each approval, so a change applies at once to every conversation, however long its
    /// provider has run. A turn running in a mode that asks about nothing when one is set:
    /// Claude Code leaves it at once; Codex and ACP agents finish the turn unasked, say so,
    /// and ask from the next message (see `AgentWorkspace.permissionPolicy`).
    ///
    /// The service resumes conversations a restart cut short as it opens. Pass the policy to
    /// `init` rather than assigning it afterwards so it covers those too from their very
    /// first call. See `AgentPermissionPolicy`.
    public var permissionPolicy: AgentPermissionPolicy? {
        get { policyValue.value }
        set {
            policyValue.value = newValue
            if newValue != nil { sessions.permissionPolicyChanged() }
        }
    }

    /// Whether the Mac stays awake, though its display may sleep, while any conversation
    /// works or runs agents. On by default; closing a laptop's lid still sleeps it.
    public var keepsMacAwakeWhileWorking: Bool {
        get { keepAwake.withLock { $0 } }
        set {
            keepAwake.withLock { $0 = newValue }
            sleepAssertion.hold(newValue && working.withLock { $0 })
        }
    }

    /// Told each conversation's state with the folder it runs in, whenever it changes.
    ///
    /// Callbacks may be set from any thread at any time; setting one is safe while the
    /// service runs. They run in order on a queue of their own, never the conversations', so
    /// one may call back into the service, even to shut it down; there `shutdown()` returns
    /// at once when another shutdown already runs, as that one waits for it. Called from
    /// elsewhere, `shutdown()` and `publishActivity()` return once the callbacks already
    /// queued have run.
    ///
    /// Setting it reports every conversation's current state to the new callback, so
    /// nothing that happened before it was set, such as a turn the service resumed as it
    /// opened, is missed.
    public var activityChanged: @Sendable (AgentChatSnapshot, String) -> Void {
        get { sessions.activityChanged }
        set {
            sessions.activityChanged = newValue
            sessions.republishActivity()
        }
    }
    /// Told a conversation's new revision whenever it changes, coalesced; read it with
    /// `.read` or `.readSince`. Setting it reports the current revision of every conversation
    /// that isn't closed, so changes made before it was set aren't missed.
    public var changed: @Sendable (SessionId, UInt64) -> Void {
        get { changedHandler.value }
        set {
            changedHandler.value = newValue
            sessions.republishRevisions()
        }
    }
    private let changedHandler = AgentLocked<@Sendable (SessionId, UInt64) -> Void>({ _, _ in })
    /// Told once a conversation was permanently deleted, by a confirmed delete or the
    /// retention rule, so the host can drop what it keeps for it, such as its draft.
    public var conversationDeleted: @Sendable (SessionId) -> Void {
        get { deletedHandler.value }
        set { deletedHandler.value = newValue }
    }
    private let deletedHandler = AgentLocked<@Sendable (SessionId) -> Void>({ _ in })
    /// Rejects new conversations in folders the host is removing or locking.
    public var checkDirectory: @Sendable (String) throws -> Void {
        get { sessions.checkDirectory }
        set { sessions.checkDirectory = newValue }
    }

    /// `storageDirectory` is exclusively locked until shutdown; another owner fails
    /// with `FileLock.Failure.held`, and any other lock failure is thrown. A host that
    /// already owns the store exclusively, as a server holding its own profile lock,
    /// passes `hostOwnsStore`: a lock it can't make, as in a read-only store, is then
    /// logged and the store served. Pass an existing
    /// conversation store directly to retain its transcripts, queues and resources.
    /// `retention` says how long closed conversations are kept; see `AgentConversationRetention`.
    /// `providers` shares one `AgentProviderStore` between runtimes, so an app adds its
    /// providers once; without it the runtime keeps its own beside its conversations.
    public convenience init(storageDirectory: URL, modelCacheDirectory: URL? = nil,
                            home: URL = FileManager.default.homeDirectoryForCurrentUser,
                            executables: [AgentChatProvider: URL] = [:], environment: [String: String] = [:],
                            tools: AgentToolConfiguration? = nil, hostOwnsStore: Bool = false,
                            retention: AgentConversationRetention = .keepClosed, providers: AgentProviderStore? = nil,
                            permissionPolicy: AgentPermissionPolicy? = nil,
                            projectDirectory: @escaping @Sendable (ProjectId) throws -> URL,
                            launchContext: @escaping @Sendable (SessionId, ProjectId) -> AgentLaunchContext = { _, _ in .init() }) throws {
        try self.init(storageDirectory: storageDirectory, modelCacheDirectory: modelCacheDirectory, home: home,
                      executables: executables, environment: environment, tools: tools, hostOwnsStore: hostOwnsStore,
                      retention: retention, providers: providers, checkpoints: AgentCheckpointStore(),
                      permissionPolicy: permissionPolicy, projectDirectory: projectDirectory, launchContext: launchContext)
    }

    /// `checkpoints` takes and removes the store's checkpoints; tests stand in another Git.
    init(storageDirectory: URL, modelCacheDirectory: URL? = nil,
         home: URL = FileManager.default.homeDirectoryForCurrentUser,
         executables: [AgentChatProvider: URL] = [:], environment: [String: String] = [:],
         tools: AgentToolConfiguration? = nil, hostOwnsStore: Bool = false,
         retention: AgentConversationRetention = .keepClosed, now: @escaping @Sendable () -> Date = { Date() },
         providers sharedProviders: AgentProviderStore? = nil, checkpoints: AgentCheckpointStore,
         permissionPolicy: AgentPermissionPolicy? = nil,
         projectDirectory: @escaping @Sendable (ProjectId) throws -> URL,
         launchContext: @escaping @Sendable (SessionId, ProjectId) -> AgentLaunchContext = { _, _ in .init() }) throws {
        try tools?.validate()
        self.applicationToolsOnly = tools?.applicationOnly == true
        serviceTools = tools
        self.projectDirectory = projectDirectory
        // Before anything resumes, so the first conversation a restart cut short is covered.
        policyValue.value = permissionPolicy
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        do {
            ownership = try FileLock.tryLock(storageDirectory.appendingPathComponent("runtime.lock"))
        } catch let failure as FileLock.Failure {
            throw failure
        } catch where hostOwnsStore {
            AgentLog.error("Conversations in \(storageDirectory.path) run without exclusive ownership: \(error.localizedDescription)")
            ownership = nil
        }
        // The login shell is asked now, in the background; nothing here waits for it. Every
        // service reads the environment when it needs it, so it gets the shell's variables
        // once they are known, and opening never stalls on a slow shell profile.
        AgentLoginEnvironment.shared.prepare()
        let providerEnvironment: @Sendable () -> [String: String] = {
            AgentProcess.environment().merging(environment) { _, value in value }
        }
        let providerStore = sharedProviders ?? AgentProviderStore(url: storageDirectory.appendingPathComponent("agent-providers.json"),
                                                                  environment: providerEnvironment)
        self.providers = providerStore
        // Hosts without provider settings keep reading the built-in Claude and Codex accounts.
        let usageLimitsService = AgentUsageLimitsService(providers: {
            let configured = providerStore.settings.providers
            return configured.isEmpty ? [.builtIn(.claude), .builtIn(.codex)] : configured
        })
        self.usageLimitsService = usageLimitsService
        let discoveries = discoveries
        composer = AgentComposerContextService(home: home, environment: providerEnvironment(),
            discoverProvider: { provider, directory in
                // Version managers add folders after launch; discovery searches them as a new run does.
                await AgentCommandDiscovery.discover(provider: provider, directory: directory,
                    environment: providerEnvironment(), executable: executables[provider], processes: discoveries)
            }, projectDirectory: projectDirectory)
        let modelService = AgentModelCatalogService(home: home, executables: executables, environment: providerEnvironment(),
            cacheDirectory: modelCacheDirectory ?? storageDirectory.appendingPathComponent("models"), processes: discoveries,
            providers: { providerStore.provider($0, kind: $1) },
            projectDirectory: projectDirectory)
        models = modelService
        providerStore.addChangeHandler { [weak modelService, weak usageLimitsService] in
            Task {
                await modelService?.invalidate()
                await usageLimitsService?.invalidate()
            }
        }
        let history: @Sendable () -> AgentHistory = { AgentHistory(home: home, environment: providerEnvironment()) }
        historyStore = history
        // Each added Claude Code and Codex provider's own folder, or each kind's default one.
        listHistory = { directory, excluding in
            let settings = providerStore.settings, store = history()
            return AgentHistory.sources(settings).isEmpty ? store.list(directory: directory, excluding: excluding)
                : store.list(settings, directory: directory, excluding: excluding)
        }
        titles = AgentTitles { id, kind in history().of(id, kind: kind, settings: providerStore.settings) }
        // Encoded before the store opens, which starts recovering its checkpoints: a failure
        // here must leave nothing running.
        let toolSignature = try Self.signature(of: tools)
        let factory = Self.factory(executables: executables, inheritedEnvironment: { AgentLoginEnvironment.shared.inherited() })
        sessions = try AgentSessions(root: storageDirectory, projectDirectory: { try projectDirectory($0).path },
            retention: retention, now: now, checkpoints: checkpoints, factory: factory(tools))
        sessions.providers = { providerStore.provider($0, kind: $1) }
        sessions.activeWorkChanged = { [sleepAssertion, keepAwake, working] active in
            working.withLock { $0 = active }
            sleepAssertion.hold(active && keepAwake.withLock { $0 })
        }
        titles.onChange = { [weak sessions] in sessions?.publishActivity() }
        sessions.providerTitleChanged = { [titles] snapshot, title in titles.record(title, for: snapshot) }
        if let toolSignature { sessions.applicationToolSignature = toolSignature }
        // Each conversation's provider gets tools that say which conversation called them, so
        // a host can refuse a late call from a conversation it closed.
        sessions.conversationTools = { [conversationTools] session in
            if let own = conversationTools.value[session] {
                return (factory: factory(own.tools?.calling(from: session)), signature: own.signature)
            }
            return tools.map { (factory: factory($0.calling(from: session)), signature: toolSignature) }
        }
        let defaultContext = defaultTurnContext, sessionContexts = conversationTurnContexts
        sessions.turnContext = { session in
            let provider = sessionContexts.value[session] ?? defaultContext.value
            return await provider?()
        }
        sessions.otherProvidersMayRun = { [discoveries] in discoveries.mayRun(in: $0) }
        sessions.otherProviderProcesses = { [discoveries] in discoveries.processIDs() }
        sessions.capturesCheckpoints = !applicationToolsOnly
        sessions.defaultAccess = applicationToolsOnly ? .ask : .fullAccess
        let ledger = AgentProcessLedger(directory: storageDirectory.appendingPathComponent("processes", isDirectory: true))
        processLedger = ledger
        // What a crashed earlier launch left running ends now, off the caller's thread; only
        // records of hosts that are gone are read, so this launch's own groups are never touched.
        DispatchQueue.global(qos: .utility).async { AgentProcessLedger.endOrphans(in: ledger.directory) }
        let recording = recordingValue, policy = policyValue
        sessions.launchContext = { session, project in
            let context = launchContext(session, project)
            var launch = AgentLaunch(environment: environment.merging(context.environment) { _, value in value },
                                     path: context.executableDirectory, instructions: context.instructions,
                                     stallLimits: context.stallLimits)
            launch.inheritedEnvironment = context.inheritedEnvironment
            launch.recording = recording.value
            launch.ledger = ledger
            // Read at each use, whether or not a policy is set yet, so one the host sets or
            // changes later reaches providers already running, not only those started after.
            let own = context.permissionPolicy
            launch.policySource = AgentPolicySource {
                switch (own, policy.value) {
                case (nil, nil): return nil
                case (let own?, nil): return own
                case (nil, let shared?): return shared
                case (let own?, let shared?): return .first(own, then: shared)
                }
            }
            return launch
        }
        let composer = self.composer
        sessions.composerCatalog = { try await composer.catalog($0) }
        sessions.conversationDeleted = { [weak self] session in self?.conversationDeleted(session) }
        sessions.changed = { [weak self] session, revision in
            guard let self else { return }
            self.observations.publish(.init(session: session, revision: revision))
            self.changed(session, revision)
        }
        sessions.resumeWorkEndedByRestart()
    }

    /// Gives conversation `session` its own app tools in place of the service's, as a host
    /// does when two windows on one folder each act on a document of their own. They take
    /// effect when its provider next starts; a provider thread that ran other tools then
    /// starts afresh, keeping the conversation. Nil gives it none.
    ///
    /// Their access must match the service's, since its checkpoints, history and access
    /// modes follow it: `.applicationOnly` tools need a service made with such tools, and
    /// any other a service made without.
    public func setTools(_ tools: AgentToolConfiguration?, for session: SessionId) throws {
        try tools?.validate()
        guard (tools?.applicationOnly == true) == applicationToolsOnly else {
            throw ModelError(applicationToolsOnly
                ? "This workspace runs the app's tools only, so each of its conversations needs app-only tools."
                : "This workspace runs the agent's own tools, so one of its conversations can't be limited to the app's.")
        }
        let signature = try Self.signature(of: tools)
        conversationTools.withValue { $0[session] = (tools, signature) }
    }

    /// Gives conversation `session` the service's tools again, from its provider's next start.
    public func removeTools(for session: SessionId) {
        conversationTools.withValue { $0[session] = nil }
    }

    /// Ambient live context prepended to each user prompt on the wire (keeping the visible message
    /// and static system instructions unchanged for prompt caching).
    public var turnContext: (@Sendable () async -> String?)? {
        get { defaultTurnContext.value }
        set { defaultTurnContext.value = newValue }
    }

    /// Sets a per-turn context provider for a single conversation in place of the service's default.
    public func setTurnContext(_ context: (@Sendable () async -> String?)?, for session: SessionId) {
        conversationTurnContexts.withValue { $0[session] = context }
    }

    /// Removes any conversation-specific turn context provider for `session`.
    public func removeTurnContext(for session: SessionId) {
        conversationTurnContexts.withValue { $0[session] = nil }
    }

    /// Whether `session` runs tools of its own rather than the service's.
    func hasOwnTools(_ session: SessionId) -> Bool {
        conversationTools.value[session] != nil
    }

    /// The tools `session`'s provider calls, as it calls them; tests call them directly.
    func tools(for session: SessionId) -> AgentToolConfiguration? {
        let own = conversationTools.value[session]
        return (own == nil ? serviceTools : own?.tools)?.calling(from: session)
    }

    /// What identifies `tools` to a provider thread, so one that ran others starts afresh.
    private static func signature(of tools: AgentToolConfiguration?) throws -> String? {
        try tools.map { tools in
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            return String(decoding: try encoder.encode(tools.definitions.sorted { $0.name < $1.name }), as: UTF8.self)
        }
    }

    /// Makes conversations' provider runtimes with the tools given. `inheritedEnvironment` is
    /// the host's before it is sanitized, to explain a sign-in failure a withheld key caused.
    static func factory(executables: [AgentChatProvider: URL],
                        inheritedEnvironment: @escaping @Sendable () -> [String: String])
        -> @Sendable (AgentToolConfiguration?) -> AgentSessions.Factory {
        { (tools: AgentToolConfiguration?) -> AgentSessions.Factory in
            { provider, directory, resume, callback -> any AgentSessionRuntime in
                // A failure to sign in says so when it may come of a key the user's shell sets.
                let explained: @Sendable (AgentRuntimeEvent) -> Void = { event in
                    // A typed failure keeps its kind and recovery; the advice joins its message.
                    func advised(_ failure: AgentTurnFailure) -> AgentTurnFailure? {
                        let said = failure.message + "\n" + (failure.detail ?? "")
                        guard failure.kind == .authenticationRequired
                                || AgentLaunchEnvironment.withheldCredentialAdvice(failure: said, inherited: inheritedEnvironment()) != nil,
                              let advice = AgentLaunchEnvironment.withheldCredentialAdvice(failure: "not signed in", inherited: inheritedEnvironment())
                        else { return nil }
                        return AgentTurnFailure(kind: failure.kind, message: failure.message + " " + advice,
                                                detail: failure.detail, recovery: failure.recovery, code: failure.code)
                    }
                    switch event {
                    case .failure(let message):
                        if let advice = AgentLaunchEnvironment.withheldCredentialAdvice(failure: message, inherited: inheritedEnvironment()) {
                            return callback(.failure(message + "\n\n" + advice))
                        }
                    case .turnFailed(let failure):
                        if let failure = advised(failure) { return callback(.turnFailed(failure)) }
                    case .runtimeFailed(let failure):
                        if let failure = advised(failure) { return callback(.runtimeFailed(failure)) }
                    default: break
                    }
                    callback(event)
                }
                let report = provider == .claude ? explained : callback
                return provider.spec.wire == .acp
                    ? AcpAgentRuntime(provider: provider, directory: directory, resumeSession: resume,
                                      executable: executables[provider], tools: tools, onEvent: report)
                    : AgentRuntime(provider: provider, directory: directory, resumeSession: resume,
                                   executable: executables[provider], tools: tools, onEvent: report)
            }
        }
    }

    /// Each observer receives independent, coalesced revision notifications.
    public func observe(session: SessionId) -> AsyncStream<AgentConversationChange> { observations.stream(session: session) }

    /// The conversation as it is now, then again each time it changes. Changes come
    /// coalesced: a consumer slower than the conversation gets its latest state, never a
    /// backlog. The stream ends when the service shuts down and throws when the
    /// conversation is unknown; cancelling the task that reads it stops it.
    public func snapshots(session: SessionId) -> AsyncThrowingStream<AgentChatSnapshot, Error> {
        // Observed before the first read, so no change falls between them.
        let changes = observe(session: session)
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let reading = Task { [weak self] in
                do {
                    guard let first = try await self?.handle(.read(session: session)) else { return continuation.finish() }
                    continuation.yield(first)
                    var revision = first.revision
                    for await change in changes where change.revision != revision {
                        guard let snapshot = try await self?.handle(.read(session: session)) else { break }
                        guard snapshot.revision != revision else { continue }
                        revision = snapshot.revision
                        continuation.yield(snapshot)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reading.cancel() }
        }
    }

    /// Answers a conversation request: creating, reading, sending to, stopping and closing
    /// conversations, and their queues and approvals.
    public func handle(_ request: AgentChatRequest) async throws -> AgentChatSnapshot {
        if applicationToolsOnly {
            if case .setAccess = request { throw ModelError("Application tool access is controlled by the host.") }
            if case .setPlan = request { throw ModelError("Plan mode is unavailable for application tools.") }
        }
        return try await sessions.handle(request)
    }
    /// Sets conversation `session`'s native permission mode, such as Claude Code's
    /// `acceptEdits`, beside its access mode; nil returns to the provider's default. It takes
    /// effect with the next message, and a mode the provider refuses is dropped with a notice
    /// saying why. Unsupported for providers without native modes and for services that run
    /// application tools only. See `AgentNativePermissionMode`.
    public func setNativePermissionMode(_ mode: AgentNativePermissionMode?, session: SessionId) async throws -> AgentChatSnapshot {
        if let reason = nativePermissionModeRefusal(mode) { throw ServiceError(.unsupported, reason) }
        return try await sessions.setNativePermissionMode(mode, session: session)
    }

    /// Why `mode` can't be set now, said to the person; nil when it can. Auto is refused
    /// while a permission policy is set, as Claude's own reviewer would approve calls the
    /// policy never sees; Accept edits stays, as AgentKit applies it after the policy.
    func nativePermissionModeRefusal(_ mode: AgentNativePermissionMode?) -> String? {
        if applicationToolsOnly { return "Application tool access is controlled by the host." }
        if mode == .auto, permissionPolicy != nil {
            return "Not available while the app's permission policy is on."
        }
        return nil
    }
    /// Answers a request about a conversation's content: earlier items, tool output, agents'
    /// steps, forks, reverts and rewinds.
    public func conversation(_ request: AgentConversationRequest) async throws -> AgentConversationReply {
        if case .setNativePermissionMode(let session, let mode) = request {
            return .snapshot(try await setNativePermissionMode(mode, session: session))
        }
        if applicationToolsOnly {
            switch request {
            case .revert, .rewind(_, _, _, _, true, _): throw ModelError("Use the application's undo tools to revert an edit.")
            case .retryCheckpoint: throw ServiceError(.unsupported, "Checkpoints are unavailable for application tools.")
            default: break
            }
        }
        return try await sessions.conversation(request)
    }
    /// Lists, archives, reopens and permanently deletes kept conversations.
    public func library(_ request: AgentConversationLibraryRequest) async throws -> AgentConversationLibraryReply {
        try await sessions.library(request)
    }
    /// The bytes of a file a conversation's message carries.
    public func attachment(_ request: AgentAttachmentRequest) async throws -> AgentAttachmentReply { try await sessions.attachment(request) }
    /// A turn's recorded file changes; unsupported when the service runs application tools only.
    public func checkpoint(_ request: AgentCheckpointRequest) async throws -> AgentCheckpointReply {
        guard !applicationToolsOnly else { throw ServiceError(.unsupported, "Checkpoints are unavailable for application tools.") }
        return try await sessions.checkpoint(request)
    }
    /// The models and reasoning efforts a provider offers.
    public func modelCatalog(_ request: AgentModelCatalogRequest) async throws -> AgentModelCatalogReply { try await models.handle(request) }
    /// How much of each provider account's usage limits is used.
    public func usageLimits(_ request: AgentUsageLimitsRequest = .init()) async -> AgentUsageLimitsReply {
        await usageLimitsService.handle(request)
    }
    /// The slash commands and skills a provider offers in a project, for the composer.
    public func composerContext(_ request: AgentComposerContextRequest) async throws -> AgentComposerContextReply {
        guard !applicationToolsOnly else { throw ServiceError(.unsupported, "Provider commands are unavailable for application tools.") }
        return try await composer.catalog(request)
    }
    /// The provider conversations kept for a project's folder that no open conversation continues.
    public func history(_ request: AgentHistoryRequest) async throws -> AgentHistoryReply {
        guard !applicationToolsOnly else { throw ServiceError(.unsupported, "Provider history is unavailable for application tools.") }
        let directory = try projectDirectory(request.project).path
        let open = sessions.openProviderSessions(), list = listHistory
        return try await runBlocking { list(directory, open) }
    }
    /// Makes a conversation that continues a provider conversation from `history`.
    public func importHistory(_ request: AgentHistoryImport) async throws -> AgentChatSnapshot {
        guard !applicationToolsOnly else { throw ServiceError(.unsupported, "Provider history is unavailable for application tools.") }
        let settings = providers.settings
        var request = request
        request.providerID = AgentHistory.source(request.providerID, kind: request.provider, settings: settings)?.id
        let history = historyStore
        let resolved = request
        return try await sessions.importHistory(resolved) { directory in
            try history().of(resolved.providerID, kind: resolved.provider, settings: settings)
                .transcript(provider: resolved.provider, session: resolved.providerSession, directory: directory)
        }
    }
    /// Reads provider metadata; call off the main or request-handling queue.
    public func sessionTitle(provider: AgentChatProvider, session: String, directory: String) -> String? {
        historyStore().sessionTitle(provider: provider, session: session, directory: directory)
    }
    /// Returns the cached provider title and refreshes it asynchronously after turns.
    public func activityTitle(for snapshot: AgentChatSnapshot, directory: String) -> String? { titles.title(for: snapshot, directory: directory) }
    /// Reports every conversation's activity to `activityChanged` again, and returns once it has run.
    public func publishActivity() { sessions.publishActivity() }
    /// How long shutdown waits for checkpoints being taken, or `nil` until they end; tests shorten it.
    var checkpointDrain: TimeInterval? {
        get { sessions.checkpointDrain }
        set { sessions.checkpointDrain = newValue }
    }
    /// Whether any conversation is open or still has a provider or a message under way.
    public var hasSessions: Bool { sessions.hasSessions }
    /// Closes the project's conversations, and those working inside `directory`.
    public func close(project: ProjectId, directory: String? = nil) { sessions.close(project: project, directory: directory) }
    /// Atomically refuses new work only if no live conversation needs the runtime.
    public func tryRefuseIfIdle() -> Bool { sessions.tryRefuseIfIdle() }
    /// Refuses new conversations and messages from now on, as before a shutdown.
    public func refuseNewRequests() { sessions.refuseNewRequests() }

    /// Stops processes, waits for checkpoints being taken and reverts under way, flushes
    /// persistence, finishes observers, and releases storage, so the store can be opened
    /// again once it returns. Call off the main thread; shutdown can wait for process, Git
    /// and disk operations, though never for a Swift task worker.
    public func shutdown() {
        let first = lifecycle.withLock { () -> Bool in
            guard !didShutdown else { return false }
            didShutdown = true
            shutDown.enter()
            return true
        }
        // Another caller shuts it down: wait until it has, unless this is a callback, which
        // that shutdown waits for in turn.
        guard first else {
            guard !sessions.onCallbackQueue else { return }
            shutDown.wait()
            sessions.drainCallbacks()
            return
        }
        defer { shutDown.leave() }
        shutdownAdmitted?()
        let discoveries = discoveries
        let stopped = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: stopped) { discoveries.shutdown() }
        sessions.shutdown()
        sleepAssertion.hold(false)
        stopped.wait()
        observations.finish()
        // A model catalog read after this can't overwrite a newer one the next owner saves.
        models.cacheWrites.close()
        // A checkpoint still being taken holds the store until it is written.
        let ownership = ownership
        sessions.releaseStore { ownership?.unlock() }
    }
    /// `shutdown()` without holding the caller's thread: it runs on a dispatch worker, never
    /// one of Swift's cooperative threads, and returns once it has finished.
    public func shutdownInBackground() async {
        await withCheckedContinuation { finished in
            DispatchQueue.global(qos: .utility).async { [self] in
                shutdown()
                finished.resume()
            }
        }
    }

    deinit { shutdown() }
}
