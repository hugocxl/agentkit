import AgentCore
import Foundation
import OSLog
import os

internal enum AgentRuntimeEvent: Sendable {
    case item(AgentChatItem)
    /// Replaces an item the conversation still holds; one it no longer has, as after
    /// trimming, stays gone rather than coming back out of order.
    case itemUpdate(AgentChatItem)
    case toolItem(AgentChatItem, images: [AgentChatAttachment])
    case textDelta(id: String, text: String)
    case status(AgentChatStatus)
    case providerSession(String)
    /// The latest message the provider wrote to its conversation, where a fork made now begins.
    case providerMessage(String)
    case contextUsage(AgentContextUsage)
    /// The agents still running for the conversation, then those finished since the
    /// user's last prompt, replacing the previous list.
    case subagents([AgentSubagent])
    /// An agent's own steps so far, keyed by the tool call that started it.
    case subagentSteps(toolUseID: String, items: [AgentChatItem])
    /// The provider began a turn nobody sent, such as Claude answering a background
    /// agent that finished; `reason` says why when it is known.
    case providerTurn(reason: String)
    /// What holds the provider up now, or nil when nothing does.
    case activity(AgentChatActivity?)
    /// What the turn that just ended used, and why it stopped.
    case turnUsage(AgentTurnUsage)
    case resolvedModel(String)
    case commands([String])
    case commandDescriptors([AgentCommandDescriptor])
    case planMode(Bool)
    /// The provider's own permission mode now, as after it refused the one asked for.
    case nativePermissionMode(AgentNativePermissionMode?)
    /// The title the provider gave its session, such as ACP's `session_info_update`; nil clears it.
    case sessionTitle(String?)
    case failure(String)
    /// The turn failed while the provider stays healthy: the turn ends failed, and the
    /// process, its background agents and its warm state carry on for the next message.
    /// The runtime ends the turn itself after this, with its status.
    case turnFailed(AgentTurnFailure)
    /// The runtime failed and stopped: its process exited, or can't go on.
    case runtimeFailed(AgentTurnFailure)
    /// The user granted a standing approval the conversation keeps while the host runs.
    case approvalGrant(AgentApprovalGrant)
}

/// An error carrying the typed failure it stands for.
internal struct AgentFailureError: LocalizedError, AgentFailureCarrying {
    var failure: AgentTurnFailure
    var errorDescription: String? { failure.message }
    /// What a host reads with `agentTurnFailure(_:)`.
    var turnFailure: AgentTurnFailure { failure }
}

/// A follow-up arrived after the provider finished its turn; it needs a turn of its own.
internal struct AgentTurnFinishedError: LocalizedError {
    var errorDescription: String? { "The response has finished. Send the message again to start a follow-up." }
}

/// A follow-up refused because the response it was for is being stopped: it never reached it.
internal struct AgentFollowUpRefused: LocalizedError {
    var errorDescription: String? { "The response was being stopped, so this message didn't reach it." }
}

internal struct AgentRuntimeError: LocalizedError {
    var message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// All protocol state is confined to queue; process readers never call client code directly.
// Raw control envelope reference: the provider source
// apps/server/src/orchestration-v2/Adapters/ClaudeAdapterV2.test.ts:2366–2402.
// Codex handshake/request lifecycle: the adjacent CodexAdapterV2.ts,
// ensureInitialized, ensureThread/resumeThread, startNativeTurn, interruptTurn.
internal final class AgentRuntime: @unchecked Sendable {
    private static let queueKey = DispatchSpecificKey<ObjectIdentifier>()
    private let queue = DispatchQueue(label: "agentkit.runtime")
    private let provider: AgentChatProvider
    private var suppliedExecutable: URL?
    private let directory: String
    /// The physical folder the current provider process launched in.
    private var launchDirectory: String?
    private var applicationTools: AgentToolConfiguration?
    private var applicationCalls: [String: ApplicationCall] = [:]
    private var applicationCallOrder: [String] = []
    private var applicationTasks: [String: Task<Void, Never>] = [:]
    private var applicationQueue: [String] = []
    private var applicationSerialID: String?
    private var applicationLeases: [UUID: AgentToolExecutionContext] = [:]
    private var cancellingApplicationTools = false
    private var applicationOnly: Bool { applicationTools?.applicationOnly == true }
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let launchOverride: AgentProcess.Launch?
    private let launchBuilder: (@Sendable ([String]) -> AgentProcess.Launch)?
    private let requestTimeout: TimeInterval
    /// How long the provider may take to start: Claude waits for its MCP servers to connect
    /// before it answers `initialize`, up to half a minute each.
    private let startupTimeout: TimeInterval
    /// Counts turns begun and ended, so a timer armed for one turn does nothing to the next.
    private var turnSerial = 0
    /// Counts Claude's reports of its session state, so an idle report a later one
    /// contradicts ends nothing.
    private var sessionStateSerial = 0
    /// How long after Claude reports itself idle a turn whose result never came is ended.
    var idleTurnGrace: TimeInterval = 0.5
    /// How long Claude may stay silent after a result while follow-ups it hasn't echoed are
    /// pending, before they count as lost and the turn ends.
    var followUpQuiet: TimeInterval = 60
    /// When the provider last wrote a line.
    private var lastFrame = Date()
    /// Claude's result ended the turn, and only unechoed follow-ups keep it open.
    private var awaitingFollowUps = false
    private var process: AgentProcess?
    /// Processes replaced by a restart, until they exit.
    private(set) var replaced: [AgentProcess] = []
    /// Its provider processes with the folders they run in, each as it was at its launch,
    /// and launches reserved before their process starts; once refused, it launches none.
    private struct Launches {
        var running: [(process: AgentProcess, folder: AgentFolder)] = []
        var reserved: [UUID: AgentFolder] = [:]
        var refused = false
    }
    private let launches = OSAllocatedUnfairLock(initialState: Launches())
    private var closed = false
    private var failed = false
    private var busy = false
    /// The user stopped the running turn. Providers end such a turn with an error
    /// (Claude's `error_during_execution` result); that error is the stop, not a failure.
    private var interruptRequested = false
    /// Follow-ups written to Claude that it has not echoed back yet. Claude folds a
    /// follow-up into the running turn at a tool boundary, or else answers it in
    /// its own turn after the current result; only the echo tells which.
    private var unconsumedClaudeInputs: Set<String> = []
    /// Retries the provider announced since its last successful output.
    private var retryAttempts = 0
    /// The running turn is one the provider began on its own, such as Claude answering
    /// a background agent that finished.
    private var providerInitiatedTurn = false
    /// The Claude messages of the latest turn, so frames it flushes after its result start no other.
    private var turnMessages: Set<String> = []
    /// Sends that arrived during a provider-initiated turn; they start when it ends,
    /// so a queued prompt's delivery is never refused or folded into that turn.
    private var deferredSends: [(Error?) -> Void] = []
    private var ready = false
    private var sequence = 0
    private var pending: [String: (Result<[String: Any], Error>) -> Void] = [:]
    private var approvals: [String: [String: Any]] = [:]
    private var questions: [String: (form: AgentQuestionnaire, wire: [String: Any])] = [:]
    private var answeredQuestions: Set<String> = []
    private var completedApprovals: Set<String> = []
    /// The cards of pending requests that carry offered decisions, by item ID.
    private var interactions: [String: AgentApprovalRequest] = [:]
    /// Decisions sent, by item ID, so a repeated decision is answered as already sent.
    private var decided: [String: String] = [:]
    /// Child agents' Codex threads, with the transcript row that started each.
    private var childThreads: [String: String] = [:]
    /// The latest usage-limit reset Codex reported, for a turn its limit stops.
    private var codexRateLimitReset: Date?
    private var completedApprovalOrder: [String] = []
    private var threadID: String?
    private var turnID: String?
    private var model: String?
    private var reasoningEffort: AgentReasoningEffort?
    private var hasSubmittedTurn = false
    private var processGeneration = UUID()
    private var accessMode: AgentAccessMode = .standard
    private var launch = AgentLaunch()
    private lazy var claude = ClaudeAgentRuntime(onEvent: onEvent)
    private lazy var codex = CodexAgentRuntime(onEvent: onEvent)

    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         executable: URL? = nil, tools: AgentToolConfiguration? = nil, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.suppliedExecutable = executable
        self.applicationTools = tools
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        launchBuilder = nil
        requestTimeout = 30
        startupTimeout = 180
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))
    }

    /// Test seam uses an actual local fake subprocess, never a provider/account.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         launch: AgentProcess.Launch, requestTimeout: TimeInterval = 30,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = launch
        launchBuilder = nil
        self.requestTimeout = requestTimeout
        startupTimeout = requestTimeout
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))
    }

    /// Replays the actual generated provider arguments against a synthetic subprocess.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         launchBuilder: @escaping @Sendable ([String]) -> AgentProcess.Launch, requestTimeout: TimeInterval = 30, tools: AgentToolConfiguration? = nil,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        self.launchBuilder = launchBuilder
        self.applicationTools = tools
        self.requestTimeout = requestTimeout
        startupTimeout = requestTimeout
        queue.setSpecific(key: Self.queueKey, value: ObjectIdentifier(self))
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort? = nil) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.startSend(text: text, model: model, reasoningEffort: reasoningEffort, attachments: attachments,
                               continuation: continuation)
            }
        }
    }

    private func startSend(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
                           attachments: [StagedAgentAttachment], continuation: CheckedContinuation<Void, Error>) {
                guard !self.closed, !self.failed else {
                    continuation.resume(throwing: AgentRuntimeError(Self.stoppedMessage))
                    return
                }
                if self.busy, self.providerInitiatedTurn {
                    self.deferredSends.append { error in
                        if let error { continuation.resume(throwing: error); return }
                        self.startSend(text: text, model: model, reasoningEffort: reasoningEffort,
                                       attachments: attachments, continuation: continuation)
                    }
                    return
                }
                guard !self.busy else {
                    continuation.resume(throwing: AgentRuntimeError("Wait for the current turn or interrupt it first."))
                    return
                }
                if let reasoningEffort,
                   !reasoningEffort.isAccepted(provider: self.provider, model: model) {
                    continuation.resume(throwing: AgentRuntimeError("This provider/model does not support \(reasoningEffort.title) reasoning."))
                    return
                }
                self.busy = true
                self.turnSerial += 1
                self.interruptRequested = false
                self.turnMessages.removeAll()
                self.onEvent(.status(.working))
                let submit: (Result<[String: Any], Error>) -> Void = { result in
                    do {
                        _ = try result.get()
                        try self.submit(text: text, model: model, reasoningEffort: reasoningEffort,
                                        attachments: attachments, continuation: continuation)
                    } catch {
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
                let launch = {
                    do {
                        if self.ready { submit(.success([:])); return }
                        try self.start(model: model, reasoningEffort: reasoningEffort, completion: submit)
                    } catch {
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
                guard self.provider == .claude, self.ready,
                      model != self.model || reasoningEffort != self.reasoningEffort else { return launch() }
                // Claude changes model and effort in place, keeping its process and the agents
                // it runs in the background; a CLI that can't is restarted with the new choice.
                self.changeClaudeSelection(model: model, effort: reasoningEffort) { changed in
                    guard !self.closed, !self.failed else { return continuation.resume(throwing: AgentRuntimeError(Self.stoppedMessage)) }
                    if !changed {
                        do { try self.restartClaudeSelection() } catch {
                            self.busy = false
                            return continuation.resume(throwing: error)
                        }
                    }
                    launch()
                }
    }

    /// Why a stopped runtime takes no more messages; the next one starts a new runtime.
    static let stoppedMessage = "The agent stopped. Send your message again to start it afresh."

    /// Changes the running Claude's model and reasoning effort with its `set_model` and
    /// `apply_flag_settings` control requests. `completion` gets false when the CLI refused
    /// either, or when the effort is cleared, which only a restart reverts to Claude's default.
    private func changeClaudeSelection(model: String?, effort: AgentReasoningEffort?, completion: @escaping (Bool) -> Void) {
        var steps: [(method: String, params: [String: Any])] = []
        if model != self.model { steps.append(("set_model", model.map { ["model": $0] } ?? [:])) }
        if effort != reasoningEffort {
            guard let effort else { return completion(false) }
            steps.append(("apply_flag_settings", ["settings": ["effortLevel": claudeWireEffort(effort, model: model ?? self.model)]]))
        }
        func run(_ index: Int) {
            guard index < steps.count else {
                self.model = model
                self.reasoningEffort = effort
                return completion(true)
            }
            do {
                try request(steps[index].method, params: steps[index].params) { result in
                    if case .success = result { run(index + 1) } else {
                        AgentLog.logger.info("claude_selection_restart method=\(steps[index].method, privacy: .public)")
                        completion(false)
                    }
                }
            } catch { completion(false) }
        }
        run(0)
    }

    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        try await steer(text: text, attachments: attachments, delivery: AgentDelivery())
    }

    func steer(text: String, attachments: [StagedAgentAttachment], delivery: AgentDelivery) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed else {
                        throw AgentRuntimeError(Self.stoppedMessage)
                    }
                    guard self.busy, self.ready else { throw AgentTurnFinishedError() }
                    // In order with Stop on this queue: once a stop is asked for, nothing joins the turn.
                    guard !self.interruptRequested else { throw AgentFollowUpRefused() }
                    // Stop cancels the hand-over from the sessions queue: whichever comes first
                    // decides, so a stopped follow-up never joins a later turn either.
                    guard delivery.handOver() else { throw AgentFollowUpRefused() }
                    if self.provider == .claude {
                        let input = UUID().uuidString.lowercased()
                        try self.write(["type": "user", "message": ["role": "user",
                            "content": AgentAttachments.claudeContent(text: text, attachments: attachments)],
                            "parent_tool_use_id": NSNull(), "session_id": self.claude.sessionID ?? self.resumeSession ?? "",
                            "uuid": input])
                        self.unconsumedClaudeInputs.insert(input)
                        continuation.resume()
                    } else {
                        guard let thread = self.threadID, let turn = self.turnID else {
                            throw AgentRuntimeError("The response is still starting. Try sending again shortly.")
                        }
                        try self.request("turn/steer", params: ["threadId": thread, "expectedTurnId": turn,
                            "input": AgentAttachments.codexInput(text: text, attachments: attachments)]) { result in
                            do { _ = try result.get(); continuation.resume() }
                            catch { continuation.resume(throwing: error) }
                        }
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func restartClaudeSelection() throws {
        // the source renderer's query identity includes model and effort. Clearing effort must
        // reload provider settings, not silently retain the previous override.
        guard let session = claude.sessionID ?? resumeSession else {
            throw AgentRuntimeError("Claude has not supplied a session ID to resume after changing model or effort.")
        }
        processGeneration = UUID()
        cancelApplicationTools()
        applicationCalls.removeAll(); applicationCallOrder.removeAll()
        discardProcess()
        let stopped = claude.endProcess()
        if stopped > 0 {
            onEvent(.item(AgentChatItem(kind: .notice, text: Self.stoppedAgents(stopped, because: "the model or reasoning effort changed, which restarts Claude"))))
        }
        pending.removeAll() // Only non-awaited interrupt acknowledgments can remain after an idle turn.
        resumeSession = session
        ready = false
    }

    private func start(model: String?, reasoningEffort: AgentReasoningEffort?,
                       completion: @escaping (Result<[String: Any], Error>) -> Void) throws {
        // Without the parent agent's session markers, such as `CLAUDECODE`: see `AgentLaunchEnvironment`.
        let config = launch.provider ?? .builtIn(provider)
        let base = AgentProcess.environment().merging(launch.inheritedEnvironment) { _, inherited in inherited }
        var environment = AgentProviderLaunch.environment(config, base: base)
        environment.merge(launch.environment) { _, host in host }
        // A resumed Claude otherwise takes the first message before its MCP servers connect,
        // and tells the agent they are gone; startup waits for them instead.
        if provider == .claude, resumeSession != nil, environment["MCP_CONNECTION_NONBLOCKING"] == nil {
            environment["MCP_CONNECTION_NONBLOCKING"] = "0"
        }

        if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
        let forking = launch.forkSource != nil && resumeSession == launch.forkSource
        var arguments = provider == .claude
            ? ["--print", "--verbose", "--input-format", "stream-json", "--output-format", "stream-json",
               "--include-partial-messages", "--replay-user-messages", "--permission-prompt-tool", "stdio", "--permission-mode", "default"]
            : ["app-server"]
        if provider == .claude {
            appliedClaudePlanMode = false; appliedNativeMode = nil
            claudeSessionStarted = false
            if let resumeSession { arguments += ["--resume", resumeSession] }
            if forking {
                arguments.append("--fork-session")
                if let point = launch.forkPoint { arguments += ["--resume-session-at", point] }
            }
            if let model { arguments += ["--model", model] }
            if let reasoningEffort { arguments += ["--effort", claudeWireEffort(reasoningEffort, model: model)] }
            if let instructions = self.launch.instructions { arguments += [applicationOnly ? "--system-prompt" : "--append-system-prompt", instructions] }
            if applicationTools != nil {
                arguments += ["--mcp-config", #"{"mcpServers":{"agentkit":{"type":"sdk","name":"agentkit"}}}"#,
                              "--allowedTools", "mcp__agentkit__*"]
                if applicationOnly { arguments += ["--strict-mcp-config", "--tools", "", "--setting-sources", ""] }
            }
            // Otherwise the project's settings stay loaded: `--setting-sources user` would also
            // drop the hooks, MCP servers and rules the person keeps there. The agent can't
            // add a rule of its own, since edits of those files always ask (`AgentProtectedPaths`).
            self.model = model
            self.reasoningEffort = reasoningEffort
        }
        if provider == .codex { try AgentProviderLaunch.prepareShadowHome(config) }
        if provider == .codex, applicationTools != nil {
            // Application dynamicTools must route directly instead of through Codex's optional code-mode worker.
            arguments += [
                "-c", "features.code_mode.enabled=false",
                "-c", "features.code_mode_host=false",
                "-c", "features.code_mode_only=false",
                "-c", #"features.code_mode.direct_only_tool_namespaces=["functions"]"#,
            ]
        }
        if provider == .codex, applicationOnly {
            arguments += ["-c", "features.shell_tool=false", "-c", "features.multi_agent=false", "-c", "web_search=\"disabled\""]
        }
        arguments += AgentProviderLaunch.homeArguments(config) + config.arguments
        let launch = try launchBuilder?(arguments) ?? launchOverride ?? AgentProcess.Launch(
            executable: suppliedExecutable ?? AgentProviderLaunch.executable(config, environment: environment),
            arguments: arguments, environment: environment)
        let generation = processGeneration
        // One physical folder per launch: the identity recorded, the process's folder and the
        // cwd Codex is given all name it, however a link on the way changes meanwhile.
        let launchDirectory = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        // Reserved before the process exists, so a revert in its folder finds it, and refused
        // once the runtime is retired, so none launches after a revert found nothing.
        let folder = AgentFolder(launchDirectory), reservation = UUID()
        guard launches.withLock({ launches -> Bool in
            guard !launches.refused else { return false }
            launches.reserved[reservation] = folder
            return true
        }) else { throw AgentRuntimeError("Agent stopped.") }
        defer { launches.withLock { _ = $0.reserved.removeValue(forKey: reservation) } }
        let recorder = self.launch.recording.flatMap {
            AgentWireRecorder($0, session: self.launch.session, provider: provider.rawValue, wire: provider == .claude ? "claude-stream-json" : "codex-app-server")
        }
        let started = try AgentProcess(launch: launch, directory: launchDirectory, recorder: recorder, ledger: self.launch.ledger,
                                       onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation else { return }
                self.fail(Self.exitFailure(provider: self.provider.name, code: code, stderr: stderr, resuming: self.resumingClaudeSession))
            }
        })
        launches.withLock {
            $0.running.removeAll { !$0.process.isRunning }
            $0.running.append((started, folder))
        }
        process = started
        self.launchDirectory = launchDirectory
        if provider == .claude {
            try request("initialize", params: applicationTools == nil ? ["hooks": [:]] : ["hooks": [:], "sdkMcpServers": ["agentkit"]],
                        timeout: startupTimeout, completion: { result in
                if case .success(let response) = result {
                    self.ready = true
                    let descriptors = AgentCommandDiscovery.descriptors(response["commands"] as? [[String: Any]] ?? [])
                    self.onEvent(.commandDescriptors(Array(descriptors.prefix(256))))
                }
                completion(result)
            })
        } else {
            try request("initialize", params: ["clientInfo": ["name": "agentkit", "version": AgentKitVersion.current], "capabilities": ["experimentalApi": true]],
                        timeout: startupTimeout, completion: { result in
                do {
                    _ = try result.get()
                    try self.write(["method": "initialized"])
                    var params: [String: Any] = ["cwd": self.launchDirectory ?? self.directory,
                        "approvalPolicy": self.codexApprovalPolicy,
                        "sandbox": self.accessMode == .fullAccess ? "danger-full-access" : self.accessMode == .ask ? "read-only" : "workspace-write"]
                    if self.applicationOnly { params["approvalPolicy"] = "never"; params["sandbox"] = "read-only" }
                    if self.resumeSession == nil, let tools = self.applicationTools { params["dynamicTools"] = tools.codexDefinitions }
                    if let model { params["model"] = model }
                    if let instructions = self.launch.instructions { params["developerInstructions"] = instructions }
                    if let resumeSession = self.resumeSession { params["threadId"] = resumeSession }
                    let method = self.resumeSession == nil ? "thread/start" : forking ? "thread/fork" : "thread/resume"
                    try self.request(method, params: params, timeout: self.startupTimeout) { result in
                        do {
                            let response: [String: Any]
                            do { response = try result.get() } catch where method == "thread/resume" {
                                // A thread Codex no longer has, said in its answer to resuming it:
                                // the conversation carries on in a new one.
                                guard AgentFailureClassifier.codexResumeFoundNothing(error.localizedDescription) else { throw error }
                                throw AgentFailureError(failure: AgentFailureClassifier.classify(
                                    error.localizedDescription, provider: "Codex", kind: .sessionNotFound))
                            }
                            guard let thread = response["thread"] as? [String: Any], let id = thread["id"] as? String else {
                                throw AgentRuntimeError("Codex did not return a thread ID.")
                            }
                            self.threadID = id
                            if forking { self.resumeSession = id }
                            self.ready = true
                            self.onEvent(.providerSession(id))
                            if let model = response["model"] as? String { self.onEvent(.resolvedModel(model)) }
                            completion(.success(response))
                        } catch { completion(.failure(error)) }
                    }
                } catch { completion(.failure(error)) }
            })
        }
    }

    private func submit(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
                        attachments: [StagedAgentAttachment],
                        continuation: CheckedContinuation<Void, Error>) throws {
        if provider == .claude {
            let submitUser: (Result<[String: Any], Error>) -> Void = { result in
                do {
                    _ = try result.get()
                    self.claude.beginTurn()
                    self.claude.clearFinishedSubagents()
                    try self.write(["type": "user", "message": ["role": "user", "content": AgentAttachments.claudeContent(text: text, attachments: attachments)],
                                     "parent_tool_use_id": NSNull(), "session_id": self.claude.sessionID ?? self.resumeSession ?? ""])
                    self.hasSubmittedTurn = true
                    continuation.resume()
                } catch {
                    self.fail(error)
                    continuation.resume(throwing: error)
                }
            }
            try applyClaudeMode(then: submitUser)
        } else {
            guard let threadID else { throw AgentRuntimeError("Codex thread is not initialized.") }
            let invocation = AgentSlashCommand(text: text)
            if let command = invocation, ["compact", "review"].contains(command.name) {
                if let error = command.validationError(provider: .codex, commands: ["compact", "review"], hasAttachments: !attachments.isEmpty) {
                    throw AgentRuntimeError(error)
                }
                guard attachments.isEmpty else { throw AgentRuntimeError("This command does not accept attachments.") }
                let method = command.name == "compact" ? "thread/compact/start" : "review/start"
                var params: [String: Any] = ["threadId": threadID]
                if command.name == "review" {
                    var target = ["type": "uncommittedChanges"]
                    if command.arguments.hasPrefix("branch ") { target = ["type": "baseBranch", "branch": String(command.arguments.dropFirst(7)).trimmingCharacters(in: .whitespaces)] }
                    if command.arguments.hasPrefix("commit ") { target = ["type": "commit", "sha": String(command.arguments.dropFirst(7)).trimmingCharacters(in: .whitespaces)] }
                    params["target"] = target; params["delivery"] = "inline"
                }
                try request(method, params: params) { result in
                    do { _ = try result.get(); continuation.resume() }
                    catch { self.fail(error); continuation.resume(throwing: error) }
                }
                return
            }
            try codexSelection(model: model, reasoningEffort: reasoningEffort) { selection in
                do {
                    let (wireModel, effort) = try selection.get()
                    var params: [String: Any] = ["threadId": threadID, "input": AgentAttachments.codexInput(text: text, attachments: attachments)]
                    // Source codexRuntimeModeTurnDefaults: explicitly reset on every
                    // turn so leaving Full access restores native prompting/sandboxing.
                    params["approvalPolicy"] = self.codexApprovalPolicy
                    params["sandboxPolicy"] = ["type": self.accessMode == .fullAccess ? "dangerFullAccess" : self.accessMode == .ask ? "readOnly" : "workspaceWrite"]
                    if self.applicationOnly {
                        params["approvalPolicy"] = "never"
                        params["sandboxPolicy"] = ["type": "readOnly"]
                    }
                    // Application tools are the app's own, which no policy governs.
                    self.turnAsksNothing = !self.applicationOnly && params["approvalPolicy"] as? String == "never"
                    if let wireModel { params["model"] = wireModel }
                    if let effort { params["effort"] = effort }
                    if self.planModeConfigured, let collaborationModel = wireModel {
                        params["collaborationMode"] = ["mode": self.planMode ? "plan" : "default",
                            "settings": ["model": collaborationModel, "reasoning_effort": effort as Any? ?? NSNull(),
                                         "developer_instructions": NSNull()]]
                    } else if self.planMode {
                        throw AgentRuntimeError("Choose an explicit model before starting plan mode.")
                    }
                    try self.request("turn/start", params: params) { result in
                        do {
                            let response = try result.get()
                            self.model = model
                            if let wireModel { self.onEvent(.resolvedModel(wireModel)) }
                            self.reasoningEffort = reasoningEffort
                            self.hasSubmittedTurn = true
                            if self.busy, let turn = response["turn"] as? [String: Any] { self.turnID = turn["id"] as? String }
                            continuation.resume()
                        } catch {
                            self.fail(error)
                            continuation.resume(throwing: error)
                        }
                    }
                } catch {
                    self.fail(error)
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func claudeWireEffort(_ effort: AgentReasoningEffort, model: String?) -> String {
        let model = (model ?? "").lowercased().replacingOccurrences(of: ".", with: "-")
        // Source manifest adapter.claudeCode.effortMap for the two legacy profiles.
        if effort == .xhigh, model.contains("opus-4-7") { return "max" }
        if effort == .max, model.contains("sonnet-4-6") { return "high" }
        return effort.rawValue
    }

    private func codexSelection(model: String?, reasoningEffort: AgentReasoningEffort?,
                                completion: @escaping (Result<(String?, String?), Error>) -> Void) throws {
        let resumedDefaults = !hasSubmittedTurn && resumeSession != nil
        let resetModel = model == nil && (planModeConfigured || resumedDefaults || (hasSubmittedTurn && self.model != nil))
        let resetEffort = reasoningEffort == nil && (resumedDefaults
            || (hasSubmittedTurn && (self.reasoningEffort != nil || model != self.model)))
        guard resetModel || resetEffort else {
            completion(.success((model, reasoningEffort?.rawValue)))
            return
        }
        // Codex turn/start overrides persist to subsequent turns. Omitting a
        // cleared selector would keep its old value. Read real provider defaults.
        try request("config/read", params: ["includeLayers": false, "cwd": launchDirectory ?? directory]) { result in
            do {
                let config = try result.get()["config"] as? [String: Any] ?? [:]
                try self.codexModels { result in
                    do {
                        let models = try result.get()
                        let defaultModel = config["model"] as? String
                            ?? models.first(where: { $0["isDefault"] as? Bool == true })?["model"] as? String
                        let effectiveModel = model ?? defaultModel
                        let descriptor = models.first { ($0["model"] as? String ?? $0["id"] as? String) == effectiveModel }
                        let defaultEffort = config["model_reasoning_effort"] as? String
                            ?? descriptor?["defaultReasoningEffort"] as? String
                        guard (!resetModel || defaultModel != nil), (!resetEffort || defaultEffort != nil) else {
                            throw AgentRuntimeError("Codex did not report its default model/effort. Cannot safely reset this selection; choose explicit values.")
                        }
                        completion(.success((resetModel ? defaultModel : model,
                                             resetEffort ? defaultEffort : reasoningEffort?.rawValue)))
                    } catch { completion(.failure(error)) }
                }
            } catch { completion(.failure(error)) }
        }
    }

    private func codexModels(cursor: String? = nil, rows: [[String: Any]] = [],
                             cursors: Set<String> = [],
                             completion: @escaping (Result<[[String: Any]], Error>) -> Void) throws {
        var params: [String: Any] = ["includeHidden": false, "limit": 100]
        if let cursor { params["cursor"] = cursor }
        try request("model/list", params: params) { result in
            do {
                let response = try result.get()
                let models = rows + (response["data"] as? [[String: Any]] ?? [])
                guard models.count <= 4096 else { throw AgentRuntimeError("Codex model catalog is too large.") }
                if let next = response["nextCursor"] as? String, !next.isEmpty {
                    guard cursors.count < 32, !cursors.contains(next) else {
                        throw AgentRuntimeError("Codex model catalog pagination did not finish.")
                    }
                    try self.codexModels(cursor: next, rows: models, cursors: cursors.union([next]), completion: completion)
                } else { completion(.success(models)) }
            } catch { completion(.failure(error)) }
        }
    }

    private var planMode = false
    /// Whether this Claude process said its session started (`system/init`).
    private var claudeSessionStarted = false
    /// Standing approvals the user granted in this conversation, each as narrow as its tool
    /// allows; never questions or plans.
    private var approvalGrants: [AgentApprovalGrant] = []
    private var planModeConfigured = false
    private var appliedClaudePlanMode = false
    /// Claude's own permission mode the conversation asks for, and the one its process runs in.
    private var nativeMode: AgentNativePermissionMode?
    private var appliedNativeMode: AgentNativePermissionMode?
    /// Whether Codex runs the current turn without asking about anything, which a policy
    /// set during it can't reach until the next.
    private var turnAsksNothing = false

    /// Takes effect with the next message, as plan mode does. Only the modes AgentKit knows
    /// reach Claude: any other, as a newer build or a hand edit may have saved, such as
    /// `bypassPermissions`, is dropped, and the conversation says so.
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        try await perform {
            guard self.provider == .claude else { return }
            if let mode, !AgentNativePermissionMode.available(for: .claude).contains(mode) {
                AgentLog.logger.info("claude_permission_mode_unknown mode=\(mode.rawValue, privacy: .public)")
                self.nativeMode = nil
                self.onEvent(.nativePermissionMode(nil))
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "AgentKit doesn't know the “\(String(mode.rawValue.prefix(64)))” permission mode, so Claude Code asks as usual.")))
                return
            }
            self.nativeMode = mode
        }
    }

    /// The native mode Claude itself runs in. While the host has a permission policy, none:
    /// a mode in which Claude runs tools without asking would keep them from the policy.
    /// Accept edits is then applied by AgentKit (`automaticallyAllows`), after the policy.
    private var claudeNativeMode: AgentNativePermissionMode? { launch.permissionPolicy == nil ? nativeMode : nil }

    /// Puts Claude in plan mode, the conversation's native mode or its default, as the next
    /// message needs, then calls `next`. A native mode Claude refuses, as an older CLI refuses
    /// `auto`, is dropped with a notice saying why, and the message goes in the default mode;
    /// so is Auto while the host has a permission policy, since Claude's own reviewer would
    /// approve commands the policy never sees.
    private func applyClaudeMode(then next: @escaping (Result<[String: Any], Error>) -> Void) throws {
        if nativeMode == .auto, launch.permissionPolicy != nil {
            AgentLog.logger.info("claude_permission_mode_refused_by_policy mode=auto")
            nativeMode = nil
            onEvent(.nativePermissionMode(nil))
            onEvent(.item(AgentChatItem(kind: .notice,
                text: "\(AgentNativePermissionMode.auto.title) isn't available while the app's permission policy is on, so Claude Code asks as usual.")))
        }
        let native = claudeNativeMode
        let wanted = planMode ? "plan" : native?.rawValue ?? "default"
        let applied = appliedClaudePlanMode ? "plan" : appliedNativeMode?.rawValue ?? "default"
        guard wanted != applied else { return next(.success([:])) }
        try request("set_permission_mode", params: ["mode": wanted]) { result in
            switch result {
            case .success:
                self.appliedClaudePlanMode = self.planMode
                if !self.planMode { self.appliedNativeMode = native }
                next(result)
            case .failure(let error):
                guard !self.planMode, let refused = self.nativeMode else { return next(result) }
                AgentLog.logger.info("claude_permission_mode_refused mode=\(refused.rawValue, privacy: .public)")
                self.nativeMode = nil
                self.onEvent(.nativePermissionMode(nil))
                self.onEvent(.item(AgentChatItem(kind: .notice, text: "Claude Code didn't accept the \(refused.title) mode, so it asks as usual.",
                                                 detail: error.localizedDescription)))
                do { try self.applyClaudeMode(then: next) } catch { next(.failure(error)) }
            }
        }
    }

    func setPlan(_ enabled: Bool) async throws {
        try await perform { self.planMode = enabled; self.planModeConfigured = true }
    }

    /// Claude takes a new permission mode mid-turn, so one that skips asking is left at once
    /// and the policy sees Claude's next tool call. Codex fixes its approval policy as a turn
    /// starts, so a turn that asks about nothing runs on as it began, and says so.
    func permissionPolicyChanged() {
        queue.async { [self] in
            guard busy, !closed, launch.permissionPolicy != nil else { return }
            if provider == .claude {
                guard appliedNativeMode != nil || nativeMode == .auto else { return }
                do { try applyClaudeMode { _ in } } catch {
                    AgentLog.logger.error("claude_permission_mode_policy_failed error=\(error.localizedDescription, privacy: .public)")
                }
            } else if turnAsksNothing {
                turnAsksNothing = false
                onEvent(.item(AgentChatItem(kind: .notice, text: AgentPermissionRequests.policyFromNextMessage(name: provider.name))))
            }
        }
    }

    func approve(request: String, allow: Bool) async throws {
        try await approve(request: request, allow: allow, always: false, reason: nil)
    }

    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await perform {
            // A mode change may have answered the same request while a manual
            // response was in flight. Return the real, already-completed outcome.
            if self.approvals[request] == nil, self.completedApprovals.contains(request) { return }
            guard let approval = self.approvals[request] else { throw AgentRuntimeError("Approval is no longer pending.") }
            if reason != nil, self.provider != .claude {
                throw AgentRuntimeError("Codex can't take a reason with a denial.")
            }
            guard always else {
                try self.resolveApproval(request, allow: allow, reason: reason)
                return
            }
            guard allow, self.provider == .claude, let proposal = Self.proposedGrant(approval) else {
                throw AgentRuntimeError("This request can only be allowed once.")
            }
            try self.resolveApproval(request, allow: true)
            try self.grant(proposal)
        }
    }

    /// Keeps `grant`, says so, and answers the pending requests it covers.
    private func grant(_ grant: AgentApprovalGrant) throws {
        if !approvalGrants.contains(grant) { approvalGrants.append(grant) }
        onEvent(.approvalGrant(grant))
        onEvent(.item(AgentChatItem(kind: .notice, text: "Allowed \(grant.summary) for the rest of this conversation.")))
        try allowPendingAutomatically()
    }

    /// Whole-tool grants, as conversations saved them before grants were scoped.
    func setAlwaysAllowed(_ tools: Set<String>) async throws {
        try await setApprovalGrants(tools.sorted().map { AgentApprovalGrant(tool: $0) })
    }

    /// The conversation's standing approvals, replacing those held.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        try await perform {
            self.approvalGrants = grants
            try self.allowPendingAutomatically()
        }
    }

    /// What a Claude tool call is about, for grants: its command, file path or URL.
    static func grantSubject(tool: String, input: [String: Any]) -> String? {
        switch AgentApprovalScope.subject(of: tool) {
        case .command: input["command"] as? String
        case .path: (input["file_path"] ?? input["notebook_path"] ?? input["path"]) as? String
        case .domain: input["url"] as? String
        case .tool: nil
        }
    }

    /// Whether a Claude call asks to run outside its sandbox: never answered by a grant or an
    /// access mode, only by the host's policy or the person.
    static func disablesSandbox(_ input: [String: Any]) -> Bool {
        guard let value = input["dangerouslyDisableSandbox"] else { return false }
        if let flag = value as? Bool { return flag }
        // Anything but a plain `false` might be read as true by the CLI.
        return !(value is NSNull)
    }

    /// What Always Allow grants for a Claude request: one grant, exactly what its button names.
    ///
    /// The grant stays in AgentKit; Claude is never sent a rule (`updatedPermissions`), so
    /// every later call reaches the host's policy first and ending the grant takes effect at
    /// once. Claude's own allow rules for the tool (`permission_suggestions` of type
    /// `addRules`) may only shape it: the first of them that the strict matcher agrees covers
    /// this very request becomes the grant, and every other rule is dropped. Without one, the
    /// grant is this command, this file or this host exactly, and only tools named for one
    /// narrow kind of call can be granted whole. Nil when the request can only be allowed
    /// once, as one that disables the sandbox can.
    static func proposedGrant(_ request: [String: Any]) -> AgentApprovalGrant? {
        guard let tool = request["tool_name"] as? String, AgentApprovalScope.canAlwaysAllow(tool) else { return nil }
        let input = request["input"] as? [String: Any] ?? [:]
        guard !disablesSandbox(input) else { return nil }
        let kind = AgentApprovalScope.subject(of: tool)
        if kind == .tool { return AgentApprovalGrant(tool: tool) }
        guard let subject = grantSubject(tool: tool, input: input), !subject.isEmpty, subject.utf8.count <= 4096 else { return nil }
        for suggestion in (request["permission_suggestions"] as? [[String: Any]] ?? []).prefix(16)
            where suggestion["type"] as? String == "addRules" && suggestion["behavior"] as? String == "allow" {
            for entry in (suggestion["rules"] as? [[String: Any]] ?? []).prefix(16) where entry["toolName"] as? String == tool {
                guard let content = entry["ruleContent"] as? String, let grant = suggestedGrant(tool: tool, kind: kind, rule: content),
                      grant.covers(tool: tool, subject: subject) else { continue }
                return grant
            }
        }
        let exact: AgentApprovalGrant?
        switch kind {
        case .tool:
            exact = nil
        case .command:
            exact = .command(subject, tool: tool)
        case .path:
            exact = subject.hasPrefix("/") ? AgentApprovalGrant(tool: tool, rule: URL(fileURLWithPath: subject).standardizedFileURL.path) : nil
        case .domain:
            exact = AgentWebOrigin(subject).map { origin in
                AgentApprovalGrant(tool: tool, rule: "domain:" + origin.host + (origin.hasDefaultPort ? "" : ":\(origin.port)"))
            }
        }
        // Offered only when it answers this very request, so the button never names a grant
        // that wouldn't cover the call it is shown on.
        return exact.flatMap { $0.covers(tool: tool, subject: subject) ? $0 : nil }
    }

    /// Claude's suggested rule `rule` for `tool` as a grant, when it is one AgentKit reads:
    /// a command prefix (`prefix:*` or `prefix *`) or exact command, an absolute path or
    /// folder, or a `domain:` host.
    private static func suggestedGrant(tool: String, kind: AgentApprovalScope.Subject, rule: String) -> AgentApprovalGrant? {
        let rule = rule.trimmingCharacters(in: .whitespaces)
        guard !rule.isEmpty, rule.utf8.count <= 4096, rule != "*" else { return nil }
        switch kind {
        case .command:
            for suffix in [":*", " *"] where rule.hasSuffix(suffix) {
                return .commandPrefix(String(rule.dropLast(suffix.count)), tool: tool)
            }
            return .command(rule, tool: tool)
        case .path, .domain:
            return AgentApprovalGrant(tool: tool, rule: rule)
        case .tool:
            return nil
        }
    }

    private func allowPendingAutomatically() throws {
        for id in approvals.keys.sorted() {
            guard let approval = approvals[id] else { continue }
            // The policy first, as for a new request: it may have changed to deny what a
            // grant or the access mode would now allow.
            if let request = policyRequest(approval), try answerByPolicy(id, request) { continue }
            guard automaticallyAllows(approval),
                  interactions[id].map({ $0.only(.allowOnce) != nil }) ?? true else { continue }
            try resolveApproval(id, allow: true, automatic: true)
        }
    }

    /// Changes host approvals immediately without restarting an active turn.
    /// Codex native prompting/sandbox changes are sent on its next turn/start.
    func setAccess(_ mode: AgentAccessMode) async throws {
        try await perform {
            self.accessMode = mode
            try self.allowPendingAutomatically()
        }
    }

    private func automaticallyAllows(_ approval: [String: Any]) -> Bool {
        let tool = approval["tool_name"] as? String
        // An MCP server's request is the user's to answer, whatever the access mode.
        guard tool != "AskUserQuestion", tool != "ExitPlanMode", approval["elicitation"] == nil else { return false }
        if provider == .claude {
            let input = approval["input"] as? [String: Any] ?? [:]
            // Running unsandboxed is the person's call every time, whatever was allowed before.
            if Self.disablesSandbox(input) { return false }
            if let tool {
                let subject = Self.grantSubject(tool: tool, input: input)
                let project = launchDirectory ?? directory, protected = protectedPaths
                // Settings of agents, git and the shell are the person's to change, whatever
                // the grants, Accept edits or the access mode say: see `AgentProtectedPaths`.
                if AgentApprovalScope.subject(of: tool) == .path, editsProtectedPath(subject) { return false }
                if approvalGrants.contains(where: { $0.covers(tool: tool, subject: subject, protecting: protected, within: project) }) { return true }
                // Accept edits, applied here rather than by Claude while a policy is set: an
                // edit inside the working folder, its real location checked, runs unasked.
                if nativeMode == .acceptEdits, claudeNativeMode == nil, !planMode, AgentApprovalScope.subject(of: tool) == .path,
                   AgentApprovalGrant(tool: tool, rule: project + "/**").covers(tool: tool, subject: subject, protecting: protected, within: project) {
                    return true
                }
            }
        } else if let method = approval["method"] as? String {
            let request = AgentPermissionRequests.codex(method: method, params: approval, directory: launchDirectory ?? directory)
            if AgentPermissionRequests.editsProtectedPath(request, protecting: protectedPaths) { return false }
            // A standing approval kept in AgentKit rather than Codex (see `heldStandingDecisions`).
            if request.kind == .command, let command = request.command,
               approvalGrants.contains(where: { $0.covers(tool: Self.codexCommandTool, subject: command) }) { return true }
        }
        switch accessMode {
        case .ask: return false
        case .fullAccess: return true
        case .standard:
            // Reading and searching only. Fetching a URL can carry what the agent read
            // anywhere, so WebFetch asks.
            guard provider == .claude, let tool else { return false }
            return ["Read", "Glob", "Grep", "WebSearch"].contains(tool)
        }
    }

    /// What the host's policy is asked about a pending request; nil for one it never sees,
    /// such as a question, a plan's approval or an MCP server's prompt.
    private func policyRequest(_ approval: [String: Any]) -> AgentPermissionRequest? {
        guard approval["elicitation"] == nil else { return nil }
        if provider == .claude {
            guard let tool = approval["tool_name"] as? String, tool != "ExitPlanMode", tool != "AskUserQuestion" else { return nil }
            return AgentPermissionRequests.claude(tool: tool, input: approval["input"] as? [String: Any] ?? [:], directory: launchDirectory ?? directory)
        }
        return (approval["method"] as? String).map { AgentPermissionRequests.codex(method: $0, params: approval, directory: launchDirectory ?? directory) }
    }

    /// The paths whose edits always ask: the policy's list, else the standard one.
    private var protectedPaths: AgentProtectedPaths { launch.permissionPolicy?.protectedPaths ?? .standard }

    /// Whether an edit of `path`, relative to the working folder or absolute, touches a protected path.
    private func editsProtectedPath(_ path: String?) -> Bool {
        path.map { AgentPermissionRequests.editsProtectedPath($0, in: launchDirectory ?? directory, protecting: protectedPaths) } ?? false
    }

    /// When Codex asks before it acts. In Full access it asks nothing, unless the host has a
    /// permission policy, which can only refuse what Codex asks about: then it asks about
    /// what isn't trusted, and AgentKit allows what the policy doesn't deny.
    private var codexApprovalPolicy: String {
        switch accessMode {
        case .fullAccess: launch.permissionPolicy == nil ? "never" : "untrusted"
        case .ask: "untrusted"
        case .standard: "on-request"
        }
    }

    /// Answers request `id` as the host's permission policy decides, and says whether it did:
    /// false leaves it to the conversation's approvals, its access mode and the person.
    private func answerByPolicy(_ id: String, _ request: AgentPermissionRequest) throws -> Bool {
        guard let policy = launch.permissionPolicy else { return false }
        switch policy.decide(request) {
        case .ask:
            return false
        case .allow:
            // An edit of a protected path is the person's, unless the host took it off the list.
            if AgentPermissionRequests.editsProtectedPath(request, protecting: policy.protectedPaths) { return false }
            try resolveApproval(id, allow: true, automatic: true)
        case .deny(let reason):
            let words = AgentPermissionRequests.denial(reason)
            if provider != .claude, let approval = approvals[id], let interaction = interactions[id],
               let decision = interaction.only(.decline) ?? interaction.only(.cancel) {
                // Codex takes no reason; the conversation shows it.
                try writeCodexDecision(id, approval: approval, decision: decision.id)
                finishDecision(id, approval: approval, decision: decision, automatic: true, text: words)
            } else {
                try resolveApproval(id, allow: false, automatic: true, denial: words)
            }
        }
        return true
    }

    private func resolveApproval(_ id: String, allow: Bool, automatic: Bool = false, reason: String? = nil,
                                 denial: String? = nil) throws {
        guard let approval = approvals[id] else { throw AgentRuntimeError("Approval is no longer pending.") }
        if provider == .claude {
            let input = approval["input"] as? [String: Any] ?? [:]
            var response: [String: Any] = ["behavior": allow ? "allow" : "deny"]
            let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if allow { response["updatedInput"] = input }
            else if let denial { response["message"] = denial }
            else { response["message"] = reason.isEmpty ? "User declined tool execution." : "User declined tool execution: " + reason }
            if let toolID = approval["tool_use_id"] { response["toolUseID"] = toolID }
            try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
        } else if let interaction = interactions[id] {
            // Plain Allow and Deny, from a client that predates offered decisions or the access
            // mode, send the provider's own one-time answer only when it was offered.
            let wanted: [AgentApprovalDecision.Kind] = allow ? [.allowOnce] : [.decline, .cancel]
            guard let decision = wanted.lazy.compactMap({ interaction.only($0) }).first else {
                throw AgentRuntimeError("Codex did not offer a one-time \(allow ? "approval" : "rejection"). Choose one of the offered answers or stop the turn.")
            }
            try writeCodexDecision(id, approval: approval, decision: decision.id)
            finishDecision(id, approval: approval, decision: decision, automatic: automatic)
            return
        } else {
            let available = (approval["availableDecisions"] as? [Any])?.compactMap { $0 as? String }
            let decision = allow ? "accept" : available?.contains("decline") == false ? "cancel" : "decline"
            guard available == nil || available?.contains(decision) == true else {
                throw AgentRuntimeError("Codex did not offer a one-time \(allow ? "approval" : "rejection"). This interaction is unsupported; interrupt the turn instead.")
            }
            try write(["id": approval["wireID"] ?? id, "result": ["decision": decision]])
        }
        if allow, approval["tool_name"] as? String == "ExitPlanMode" {
            planMode = false; appliedClaudePlanMode = false; appliedNativeMode = nil
            onEvent(.planMode(false))
        }
        approvals.removeValue(forKey: id)
        if id.utf8.count <= 1024, completedApprovals.insert(id).inserted {
            completedApprovalOrder.append(id)
            if completedApprovalOrder.count > 512 {
                completedApprovals.remove(completedApprovalOrder.removeFirst())
            }
        }
        let text = denial ?? (automatic ? "Automatically approved" : allow ? "Approved" : "Declined")
        if var interaction = interactions.removeValue(forKey: id) {
            let kind: AgentApprovalDecision.Kind = allow ? .allowOnce : .decline
            interaction.chosen = interaction.only(kind)?.id ?? (allow ? "allow" : "deny")
            interaction.outcome = automatic ? .automatic : .decided
            onEvent(.item(AgentChatItem(id: id, kind: .approval, text: text, interaction: interaction)))
        } else {
            onEvent(.item(AgentChatItem(id: id, kind: .approval, text: text)))
        }
        onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    func interrupt() async throws {
        try await perform {
            guard self.busy else { return }
            self.interruptRequested = true
            self.cancelApplicationTools()
            if self.provider == .claude {
                if !self.unconsumedClaudeInputs.isEmpty {
                    // A CLI that can withdraw follow-ups it hasn't taken stops without a restart,
                    // keeping its background agents.
                    guard self.claude.capabilities.contains("interrupt_cancel_queued_v1") else { return self.restartToStop() }
                    try self.request("interrupt", params: ["cancel_queued": true]) { result in
                        self.withdrawFollowUps(after: result)
                    }
                    return
                }
                try self.request("interrupt", params: [:], completion: self.interruptAcknowledged)
            } else if let threadID = self.threadID, let turnID = self.turnID {
                try self.request("turn/interrupt", params: ["threadId": threadID, "turnId": turnID],
                                 completion: self.interruptAcknowledged)
            } else { self.close() }
        }
    }

    /// Stops Claude by restarting it, which cancels the follow-ups it hasn't taken and the
    /// agents it runs in the background: for a CLI that can't withdraw follow-ups.
    private func restartToStop() {
        resumeSession = claude.sessionID ?? resumeSession
        processGeneration = UUID()
        discardProcess()
        let stopped = claude.endProcess()
        if stopped > 0 {
            onEvent(.item(AgentChatItem(kind: .notice, text: Self.stoppedAgents(stopped, because: "Claude was restarted to stop the response"))))
        }
        ready = false
        let count = unconsumedClaudeInputs.count
        unconsumedClaudeInputs.removeAll()
        onEvent(.item(AgentChatItem(kind: .notice, text: "Stopped Claude and cancelled \(count) unconsumed follow-up(s). Delivered prompts remain in the transcript; review them before retrying.")))
        resolvePending(AgentRuntimeError("Interrupted"))
        completeTurn()
    }

    /// Settles the follow-ups an `interrupt` with `cancel_queued` withdrew, as its receipt
    /// lists them; any it says are still queued are withdrawn one by one with
    /// `cancel_async_message`. A CLI that answers without a receipt is restarted instead.
    private func withdrawFollowUps(after result: Result<[String: Any], Error>) {
        guard !closed, !failed else { return }
        guard case .success(let receipt) = result, let queued = receipt["still_queued"] as? [Any] else {
            if case .failure(let error) = result { AgentLog.error("Claude did not withdraw follow-ups: \(error.localizedDescription)") }
            if busy, !unconsumedClaudeInputs.isEmpty { restartToStop() }
            return
        }
        var withdrawn = 0
        for id in (receipt["cancelled"] as? [Any] ?? []).compactMap({ $0 as? String }) {
            if unconsumedClaudeInputs.remove(id.lowercased()) != nil { withdrawn += 1 }
        }
        let remaining = queued.compactMap { $0 as? String }.filter { unconsumedClaudeInputs.contains($0.lowercased()) }
        var waiting = remaining.count
        let settle = {
            if withdrawn > 0 {
                self.onEvent(.item(AgentChatItem(kind: .notice, text: withdrawn == 1 ? "Cancelled 1 follow-up that hadn't reached Claude."
                    : "Cancelled \(withdrawn) follow-ups that hadn't reached Claude.")))
            }
            // The turn already ended and waited only for them.
            if self.awaitingFollowUps, self.busy, self.unconsumedClaudeInputs.isEmpty { self.completeTurn() }
        }
        guard waiting > 0 else { return settle() }
        for id in remaining {
            do {
                try request("cancel_async_message", params: ["message_uuid": id]) { result in
                    if case .success(let answer) = result, answer["cancelled"] as? Bool != false,
                       self.unconsumedClaudeInputs.remove(id.lowercased()) != nil { withdrawn += 1 }
                    waiting -= 1
                    if waiting == 0 { settle() }
                }
            } catch {
                waiting -= 1
                if waiting == 0 { settle() }
            }
        }
    }

    /// Stops one task Claude runs in the background, such as an agent or a shell, with its
    /// `stop_task` control request; the conversation and its other work carry on. Claude
    /// reports the task's end as it does any other.
    func stopTask(_ id: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed, self.ready else { throw AgentRuntimeError("The agent isn't running.") }
                    guard self.provider == .claude else {
                        throw AgentRuntimeError("\(self.provider.name) can't stop one background task. Stop the response instead.")
                    }
                    try self.request("stop_task", params: ["task_id": id]) { result in
                        continuation.resume(with: result.map { _ in () })
                    }
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    /// A refused or unanswered stop isn't a failure: the turn may have just finished, and one
    /// that keeps running is stopped by its session after a bounded wait.
    private func interruptAcknowledged(_ result: Result<[String: Any], Error>) {
        if case .failure(let error) = result {
            AgentLog.error("\(provider.name) did not acknowledge an interrupt: \(error.localizedDescription)")
        }
    }

    func stop() {
        if DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(self) { close() }
        else { queue.sync { self.close() } }
    }

    // Read without the runtime's queue, which may be held by a write to a provider that
    // stopped reading.
    func mayRun(in scope: AgentRevertScope) -> Bool {
        launches.withLock { launches in
            launches.reserved.values.contains { scope.holds($0) }
                || launches.running.contains { scope.holds($0.folder, process: $0.process.processIdentifier) && $0.process.isRunning }
        }
    }

    func isStopping(in scope: AgentRevertScope) -> Bool {
        launches.withLock { $0.running.contains { scope.holds($0.folder, process: $0.process.processIdentifier) && $0.process.isStopping } }
    }

    func providerProcesses() -> [Int32] {
        launches.withLock { $0.running.filter { $0.process.isRunning }.map { $0.process.processIdentifier } }
    }

    func refuseLaunches() { launches.withLock { $0.refused = true } }

    /// Stops, then waits until the provider process, and any it replaced, has exited.
    func terminate() {
        stop()
        let processes = DispatchQueue.getSpecific(key: Self.queueKey) == ObjectIdentifier(self)
            ? [process].compactMap { $0 } + replaced : queue.sync { [process].compactMap { $0 } + replaced }
        for process in processes { process.waitForExit() }
    }

    /// Stops the provider process this runtime is about to replace, keeping it until it
    /// has exited so `terminate()` can wait for it. Runs on the runtime's queue.
    private func discardProcess() {
        guard let process else { return }
        process.stop()
        replaced.removeAll { !$0.isRunning }
        replaced.append(process)
        self.process = nil
    }

    private func close() {
        guard !closed else { return }
        closed = true
        cancelApplicationTools()
        process?.stop()
        resolvePending(AgentRuntimeError("Agent stopped."))
        resolveDeferredSends(AgentRuntimeError("Agent stopped."))
        finishApprovals()
        onEvent(.status(.closed))
    }

    func prepare(_ launch: AgentLaunch) {
        queue.sync { self.launch = launch }
    }

    private func perform(_ action: @escaping () throws -> Void) async throws {

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    guard !self.closed, !self.failed else { throw AgentRuntimeError("Agent is not running.") }
                    try action()
                    continuation.resume()
                } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func write(_ message: [String: Any]) throws {
        guard let process, !closed, !failed else { throw AgentRuntimeError("Agent process is not running.") }
        try process.write(message)
    }

    private func request(_ method: String, params: [String: Any], timeout: TimeInterval? = nil,
                         completion: @escaping (Result<[String: Any], Error>) -> Void) throws {
        sequence += 1
        let id = String(sequence)
        if provider == .claude {
            var request = params
            request["subtype"] = method
            try write(["type": "control_request", "request_id": id, "request": request])
        } else { try write(["id": sequence, "method": method, "params": params]) }
        pending[id] = completion
        let wait = timeout ?? requestTimeout
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, let completion = self.pending.removeValue(forKey: id) else { return }
            completion(.failure(AgentFailureError(failure: self.timeoutFailure(method, after: wait))))
        }
    }

    /// A request the provider never answered. A start that takes this long is most often an
    /// MCP server that is slow to connect, or a CLI waiting for a sign-in it can't show.
    private func timeoutFailure(_ method: String, after seconds: TimeInterval) -> AgentTurnFailure {
        let name = provider.name, time = "\(Int(seconds.rounded())) seconds"
        let starting = ["initialize", "thread/start", "thread/resume", "thread/fork"].contains(method)
        let message = starting
            ? "\(name) didn't finish starting within \(time). An MCP server may be slow to connect, or it may be waiting to sign in."
            : "\(name) didn't answer within \(time)."
        let detail = starting
            ? "No answer to \(method). Run `\(provider.spec.executable ?? name)` in a terminal to check that it starts and is signed in; on macOS, also check whether system security is blocking it."
            : "No answer to \(method)."
        return AgentTurnFailure(kind: .processCrashed, message: message, detail: detail, recovery: .retry, code: "timeout")
    }

    /// Whether this Claude process was started to resume a session and hasn't started it yet:
    /// only then does its word that the session is missing mean the session is gone.
    private var resumingClaudeSession: Bool { provider == .claude && resumeSession != nil && !claudeSessionStarted }

    /// A provider process that exited by itself: what its stderr says, else that it stopped.
    /// `resuming` is a Claude process that was resuming a session it hadn't started.
    static func exitFailure(provider name: String, code: Int32, stderr: String, resuming: Bool = false) -> AgentTurnFailure {
        if resuming, AgentFailureClassifier.claudeResumeFoundNothing(stderr) {
            return AgentFailureClassifier.failure(.sessionNotFound, provider: name, detail: AgentFailureClassifier.diagnostic(stderr),
                                                  code: "exit \(code)")
        }
        let kind = AgentFailureClassifier.kind(of: stderr)
        guard kind == .unknown || kind == .cancelled else {
            return AgentFailureClassifier.failure(kind, provider: name, detail: AgentFailureClassifier.diagnostic(stderr), code: "exit \(code)")
        }
        return AgentTurnFailure(kind: .processCrashed, message: "\(name) stopped unexpectedly (exit code \(code)).",
                                detail: AgentFailureClassifier.diagnostic(stderr)
                                    ?? "It wrote nothing to stderr. Check that it is installed, signed in and up to date.",
                                recovery: .retry, code: "exit \(code)")
    }

    /// Handles one provider line as if its process wrote it; replay tests feed captured shapes.
    func replay(_ line: String) { queue.sync { receive(Data(line.utf8)) } }

    private func receive(_ line: Data) {
        guard !closed, !failed else { return }
        var data = line
        if (try? JSONSerialization.jsonObject(with: data)) == nil {
            // Text a CLI damaged, such as half an emoji, is repaired rather than ending the
            // session; a line that isn't a message at all, such as a debugger's notice, is skipped.
            if let repaired = AgentProviderJSON.repaired(data), (try? JSONSerialization.jsonObject(with: repaired)) != nil {
                data = repaired
            } else if AgentProviderJSON.isStray(data) {
                AgentLog.logger.info("provider_stray_output provider=\(self.provider.rawValue, privacy: .public) bytes=\(data.count, privacy: .public)")
                return
            }
        }
        do {
            guard let message = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw AgentRuntimeError("Expected a JSON object from agent.")
            }
            let source = AgentProviderJSON(data: data)
            if provider == .claude { try receiveClaude(message, source: source) } else { try receiveCodex(message, source: source) }
        } catch { fail("Invalid \(provider.name) protocol: \(error.localizedDescription)") }
    }

    private func receiveClaude(_ message: [String: Any], source: AgentProviderJSON) throws {
        let type = message["type"] as? String
        if type == "control_response", let response = message["response"] as? [String: Any],
           let id = response["request_id"] as? String, let completion = pending.removeValue(forKey: id) {
            if response["subtype"] as? String == "error" {
                completion(.failure(AgentRuntimeError(response["error"] as? String ?? "Claude control request failed.")))
            } else { completion(.success(response["response"] as? [String: Any] ?? [:])) }
            return
        }
        if type == "control_request", let id = message["request_id"] as? String,
           let request = message["request"] as? [String: Any] {
            if request["subtype"] as? String == "mcp_message", applicationTools != nil {
                try receiveApplicationMCP(request, requestID: id)
                return
            }
            if applicationOnly, request["subtype"] as? String == "can_use_tool" {
                let name = request["tool_name"] as? String ?? ""
                let allowed = applicationTools?.definitions.contains { "mcp__agentkit__" + $0.name == name } == true
                var body: [String: Any] = ["behavior": allowed ? "allow" : "deny"]
                if allowed { body["updatedInput"] = request["input"] ?? [:] }
                else { body["message"] = "This application uses its registered tools for editing." }
                try write(applicationMCPResponse(id, body))
                return
            }
            guard request["subtype"] as? String == "can_use_tool" else {
                try write(["type": "control_response", "response": ["subtype": "error", "request_id": id,
                            "error": "This application supports tool approvals only; this interactive request is unsupported."]])
                onEvent(.item(AgentChatItem(kind: .notice, text: "Unsupported Claude interaction: \(request["subtype"] as? String ?? "unknown")")))
                return
            }
            if request["tool_name"] as? String == "AskUserQuestion" {
                let input = request["input"] as? [String: Any] ?? [:]
                try presentQuestions(id: id, form: AgentQuestionParser.parse(input, claude: true), wire: request)
                return
            }
            if request["tool_name"] as? String == "ExitPlanMode" {
                // Capture actual supplied proposal content without changing this
                // native provider's existing approval/permission behavior.
                claude.capturePlan(nativeID: request["tool_use_id"] as? String ?? id, name: "ExitPlanMode", input: request["input"])
            }
            approvals[id] = request
            if let tool = request["tool_name"] as? String, tool != "ExitPlanMode", request["elicitation"] == nil,
               try answerByPolicy(id, AgentPermissionRequests.claude(tool: tool, input: request["input"] as? [String: Any] ?? [:],
                                                                      directory: launchDirectory ?? directory)) {
                return
            }
            if automaticallyAllows(request) {
                try resolveApproval(id, allow: true, automatic: true)
                return
            }
            let tool = request["tool_name"] as? String ?? "Tool approval"
            let grant = Self.proposedGrant(request)
            // A subagent's request names the agent; its card says so and offers the same answers.
            let interaction = (request["agent_id"] as? String).map { agent in
                claudeInteraction(id: id, tool: tool, grant: grant, origin: AgentRequestOrigin(agentID: agent, name: request["agent_type"] as? String))
            }
            if let interaction { interactions[id] = interaction }
            onEvent(.item(AgentChatItem(id: id, kind: .approval, text: tool,
                                       detail: agentRuntimeJSON(request["input"]), isComplete: false,
                                       workContext: .init(requestKind: agentClaudeApprovalKind(tool)), interaction: interaction,
                                       grant: grant)))
            onEvent(.status(.waiting))
            return
        }
        if type == "control_cancel_request", let id = message["request_id"] as? String {
            if questions.removeValue(forKey: id) != nil || approvals.removeValue(forKey: id) != nil {
                settle(id, text: "Cancelled", outcome: .resolvedElsewhere)
                onEvent(.status(approvals.isEmpty && questions.isEmpty ? .working : .waiting))
            }
            return
        }
        lastFrame = Date()
        if type == "user", message["isReplay"] as? Bool == true, let input = message["uuid"] as? String {
            unconsumedClaudeInputs.remove(input.lowercased())
        }
        let subtype = message["subtype"] as? String
        if type == "system", subtype == "init" { claudeSessionStarted = true }
        if type == "system", subtype == "session_state_changed" {
            sessionStateSerial += 1
            if message["state"] as? String == "idle", busy { endTurnIfResultMissing(serial: turnSerial, state: sessionStateSerial) }
        }
        if type == "system", subtype == "api_retry" {
            retryAttempts = max(1, (message["attempt"] as? NSNumber)?.intValue ?? retryAttempts + 1)
            onEvent(.activity(Self.claudeRetryActivity(message, attempt: retryAttempts)))
        } else if retryAttempts > 0, type == "stream_event" || type == "assistant" {
            // The request got through.
            retryAttempts = 0
            onEvent(.activity(nil))
        }
        if type == "stream_event" || type == "assistant" { awaitingFollowUps = false }
        let messageID = Self.claudeMessageID(message)
        if busy, let messageID, turnMessages.count < 1024 { turnMessages.insert(messageID) }
        // Output with no turn running is a turn Claude began itself, such as its answer
        // to a background agent that finished. It gets a turn, so it can be watched and stopped.
        // Only a new message begins one: the frames a stopped turn still flushes after its
        // result, such as `message_stop`, or more of a message it was writing, belong to it.
        if !busy, ready, type == "assistant" || (message["event"] as? [String: Any])?["type"] as? String == "message_start",
           messageID.map({ !turnMessages.contains($0) }) ?? true,
           message["parent_tool_use_id"] == nil || message["parent_tool_use_id"] is NSNull {
            turnMessages = messageID.map { [$0] } ?? []
            busy = true
            turnSerial += 1
            providerInitiatedTurn = true
            interruptRequested = false
            claude.beginTurn()
            let reason = claude.lastFinishedBackground.map { "Background agent “\($0.description)” finished" }
                ?? "Claude continued on its own"
            onEvent(.providerTurn(reason: reason))
            onEvent(.status(.working))
        }
        claude.interrupted = interruptRequested
        if type == "rate_limit_event", let info = message["rate_limit_info"] as? [String: Any] {
            onEvent(.activity(Self.rateLimitActivity(info)))
        }
        claude.receive(message, source: source)
        if type == "result" {
            guard busy else { return }
            if message["is_error"] as? Bool == true, !interruptRequested {
                let failure = AgentFailureClassifier.claudeResult(message, provider: provider.name, resuming: resumingClaudeSession)
                // A resumed session Claude no longer has can't carry this conversation on;
                // its runtime ends, and the conversation continues in a new session.
                if failure.kind == .sessionNotFound { return fail(failure) }
                onEvent(.turnFailed(failure))
            }
            completeTurn()
        }
    }

    /// The id of the message a Claude `assistant` frame or stream event belongs to, when it names one.
    static func claudeMessageID(_ message: [String: Any]) -> String? {
        let event = message["event"] as? [String: Any]
        let owner = message["message"] as? [String: Any] ?? event?["message"] as? [String: Any]
        return owner?["id"] as? String
    }

    /// Claude's `api_retry`: which attempt, of how many, when the next one goes, and why.
    static func claudeRetryActivity(_ message: [String: Any], attempt: Int) -> AgentChatActivity {
        let status = (message["error_status"] as? NSNumber)?.intValue
        let delay = (message["retry_delay_ms"] as? NSNumber).map { max(0, $0.doubleValue) / 1000 }
        let reason: String
        switch (status, message["error"] as? String) {
        case (529?, _), (_, "overloaded"?): reason = "Overloaded"
        case (429?, _), (_, "rate_limit"?): reason = "Rate limited"
        case (let code?, _) where code >= 500: reason = "Server error"
        case (_, "authentication_failed"?): reason = "Authentication failed"
        case (_, let error?) where !error.isEmpty && error.utf8.count <= 64:
            reason = error.replacingOccurrences(of: "_", with: " ").prefix(1).uppercased() + error.replacingOccurrences(of: "_", with: " ").dropFirst()
        default: reason = "Request failed"
        }
        let maxAttempts = (message["max_retries"] as? NSNumber)?.intValue
        return AgentChatActivity(kind: .retrying, attempt: attempt, resumesAt: delay.map { Date().addingTimeInterval($0) },
                                 message: status.map { "\(reason) (\($0))" } ?? reason,
                                 maxAttempts: maxAttempts.flatMap { $0 > 0 ? $0 : nil })
    }

    /// Claude reported itself idle. Its result comes first, so a turn still running a moment
    /// later lost it, or waits on follow-ups Claude won't answer: the turn ends, rather than
    /// working until the user stops it.
    private func endTurnIfResultMissing(serial: Int, state: Int) {
        queue.asyncAfter(deadline: .now() + idleTurnGrace) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.turnSerial == serial,
                  self.sessionStateSerial == state else { return }
            AgentLog.logger.info("claude_turn_ended_idle followups=\(self.unconsumedClaudeInputs.count, privacy: .public)")
            self.endTurnWithoutResult()
        }
    }

    /// Ends a Claude turn whose result never came, or whose follow-ups were never answered.
    private func endTurnWithoutResult() {
        if !unconsumedClaudeInputs.isEmpty {
            let count = unconsumedClaudeInputs.count
            unconsumedClaudeInputs.removeAll()
            onEvent(.item(AgentChatItem(kind: .notice, text: count == 1
                ? "Claude finished without answering a follow-up. Send it again if it still matters."
                : "Claude finished without answering \(count) follow-ups. Send them again if they still matter.")))
        }
        if !awaitingFollowUps { claude.receive(["type": "result", "subtype": "success", "is_error": false], source: nil) }
        completeTurn()
    }

    /// After a result, Claude still owes follow-ups it hasn't echoed. A CLI that reports
    /// neither them nor its idle state would leave the turn working forever, so a turn
    /// silent for `followUpQuiet` ends.
    private func watchFollowUps(serial: Int) {
        queue.asyncAfter(deadline: .now() + followUpQuiet) { [weak self] in
            guard let self, !self.closed, !self.failed, self.busy, self.awaitingFollowUps,
                  self.turnSerial == serial, !self.unconsumedClaudeInputs.isEmpty else { return }
            guard Date().timeIntervalSince(self.lastFrame) >= self.followUpQuiet else { return self.watchFollowUps(serial: serial) }
            self.endTurnWithoutResult()
        }
    }

    private func receiveCodex(_ message: [String: Any], source: AgentProviderJSON) throws {
        let method = message["method"] as? String
        let params = message["params"] as? [String: Any] ?? [:]
        if method == nil, let wireID = message["id"], let completion = pending.removeValue(forKey: agentRuntimeID(wireID)) {
            if let error = message["error"] as? [String: Any] {
                completion(.failure(AgentRuntimeError(error["message"] as? String ?? "Codex request failed.")))
            } else { completion(.success(message["result"] as? [String: Any] ?? [:])) }
            return
        }
        if let method, let wireID = message["id"] {
            let id = agentProviderRequestKey(wireID)
            if method == "item/tool/call" {
                if let thread = params["threadId"] as? String, thread != threadID {
                    try write(["id": wireID, "result": Self.codexApplicationResult(.failure("Tool belongs to another thread."))]); return
                }
                if let turn = params["turnId"] as? String, turn != turnID {
                    try write(["id": wireID, "result": Self.codexApplicationResult(.failure("Tool belongs to an inactive turn."))]); return
                }
                let call = AgentToolCall(id: params["callId"] as? String ?? id, name: params["tool"] as? String ?? "",
                                         arguments: try AgentJSONValue(foundation: params["arguments"] ?? [:]))
                runApplicationTool(call) { result in ["id": wireID, "result": Self.codexApplicationResult(result)] }
                return
            }
            if applicationOnly, ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "execCommandApproval", "applyPatchApproval"].contains(method) {
                try write(["id": wireID, "result": ["decision": "decline"]])
                return
            }
            if method == "item/tool/requestUserInput" || method == "tool/requestUserInput" {
                var wire = params
                wire["wireID"] = wireID
                try presentQuestions(id: id, form: AgentQuestionParser.parse(params, claude: false), wire: wire)
                return
            }
            if method == "item/commandExecution/requestApproval" || method == "item/fileChange/requestApproval"
                || method == "item/permissions/requestApproval" {
                try receiveCodexApproval(method: method, id: id, wireID: wireID, params: params)
            } else if method == "mcpServer/elicitation/request" {
                try receiveCodexElicitation(id: id, wireID: wireID, params: params)
            } else {
                try write(["id": wireID, "error": ["code": -32601, "message": "AgentKit does not support this interaction: \(method)"]])
                onEvent(.item(AgentChatItem(kind: .notice, text: "Unsupported Codex interaction: \(method)")))
            }
            return
        }
        if method == "serverRequest/resolved", let requestID = params["requestId"] {
            let id = agentProviderRequestKey(requestID)
            if questions.removeValue(forKey: id) != nil || approvals.removeValue(forKey: id) != nil {
                settle(id, text: "Resolved elsewhere or cancelled by the provider", outcome: .resolvedElsewhere)
                onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
            }
        }
        observeCodexChildren(method: method, params: params)
        if method == "account/rateLimits/updated", let limits = params["rateLimits"] as? [String: Any] {
            observeCodexRateLimits(limits)
        }
        // Agents Codex starts run in threads of their own; their notifications must not
        // end or fill this conversation's turn.
        if message["id"] == nil, let thread = params["threadId"] as? String, let threadID, thread != threadID { return }
        if method == "thread/tokenUsage/updated", params["threadId"] as? String != threadID { return }
        if let incomingTurn = params["turnId"] as? String, let turnID, incomingTurn != turnID { return }
        if method == "turn/started" || method == "turn/completed" {
            if let incomingTurn = (params["turn"] as? [String: Any])?["id"] as? String,
               let turnID, incomingTurn != turnID { return }
            if method == "turn/completed", !busy { return }
        }
        codex.receive(message, source: source)
        if method == "turn/started", let turn = params["turn"] as? [String: Any] { turnID = turn["id"] as? String }
        if method == "turn/completed" {
            let turn = params["turn"] as? [String: Any] ?? [:]
            if turn["status"] as? String == "failed", !interruptRequested {
                let error = turn["error"] as? [String: Any]
                reportCodexUsageLimit(error)
                // The turn failed; Codex and its thread carry on for the next message.
                onEvent(.turnFailed(AgentFailureClassifier.codexError(error)))
            }
            completeTurn()
        }
        if method == "error", params["willRetry"] as? Bool == true {
            retryAttempts += 1
            let error = params["error"] as? [String: Any]
            onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: retryAttempts,
                message: (error?["message"] as? String).flatMap(agentSubagentText))))
        } else if method != nil, method != "error", retryAttempts > 0 {
            // The provider got through.
            retryAttempts = 0
            onEvent(.activity(nil))
        }
        if method == "error", params["willRetry"] as? Bool != true, !interruptRequested {
            let error = params["error"] as? [String: Any]
            let failure = AgentFailureClassifier.codexError(error)
            if busy {
                reportCodexUsageLimit(error)
                // Codex gave up on the turn; it and its thread carry on for the next message.
                onEvent(.turnFailed(failure))
                completeTurn()
            } else {
                onEvent(.item(AgentChatItem(kind: .notice, text: failure.message, detail: failure.detail,
                                            workContext: .init(itemType: "error", sourceStatus: "failed"), failure: failure)))
            }
        }
    }

    private func completeTurn() {
        cancelApplicationTools()
        turnSerial += 1
        if provider == .claude, !unconsumedClaudeInputs.isEmpty {
            // Claude answers the remaining follow-ups in a turn of their own.
            claude.beginTurn()
            finishApprovals()
            awaitingFollowUps = true
            watchFollowUps(serial: turnSerial)
            onEvent(.status(.working))
            return
        }
        awaitingFollowUps = false
        let deferred = deferredSends
        deferredSends.removeAll()
        providerInitiatedTurn = false
        busy = false
        interruptRequested = false
        turnID = nil
        finishApprovals()
        // A send that waited for this turn starts now, so its own turn follows without
        // an idle moment in which the queue could deliver something else.
        if let next = deferred.first {
            next(nil)
            for send in deferred.dropFirst() { send(nil) }
            return
        }
        onEvent(.status(.idle))
    }

    private func resolveDeferredSends(_ error: Error) {
        let deferred = deferredSends
        deferredSends.removeAll()
        providerInitiatedTurn = false
        for send in deferred { send(error) }
    }

    /// Claude's `rate_limit_event`: a warning near the limit, a stop at it, else nothing.
    static func rateLimitActivity(_ info: [String: Any]) -> AgentChatActivity? {
        let resets = (info["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        switch info["status"] as? String {
        case "allowed_warning":
            let used = (info["utilization"] as? NSNumber).map { "\(Int(($0.doubleValue * 100).rounded()))% of the usage limit used" }
            return AgentChatActivity(kind: .rateLimitWarning, resumesAt: resets, message: used)
        case "rejected":
            return AgentChatActivity(kind: .rateLimited, resumesAt: resets, message: "Usage limit reached")
        default: return nil
        }
    }

    /// A transcript note for agents that stopped with their provider process.
    static func stoppedAgents(_ count: Int, because reason: String) -> String {
        (count == 1 ? "Stopped 1 running agent" : "Stopped \(count) running agents") + " because " + reason + "."
    }

    private func finishApprovals() {
        for id in questions.keys { settle(id, text: "Question cancelled — response ended", outcome: .ended) }
        questions.removeAll()
        for id in approvals.keys { settle(id, text: "No longer pending", outcome: .ended) }
        approvals.removeAll()
    }

    private func resolvePending(_ error: Error) {
        let completions = Array(pending.values)
        pending.removeAll()
        for completion in completions { completion(.failure(error)) }
    }

    /// Ends the runtime for a failure it can't carry on after, such as its process exiting,
    /// a broken protocol or a handshake refused. A failed turn is `.turnFailed` instead.
    private func fail(_ failure: AgentTurnFailure) {
        guard !failed, !closed else { return }
        failed = true
        cancelApplicationTools()
        busy = false
        let error = AgentFailureError(failure: failure)
        resolveDeferredSends(error)
        process?.stop()
        finishApprovals()
        onEvent(.runtimeFailed(failure))
        onEvent(.status(.failed))
        resolvePending(error)
    }

    private func fail(_ message: String) {
        fail(AgentFailureClassifier.classify(message, provider: provider.name))
    }

    private func fail(_ error: Error) {
        if let typed = error as? AgentFailureError { return fail(typed.failure) }
        fail(error.localizedDescription)
    }

    deinit { process?.stop() }
}

internal func agentRuntimeID(_ value: Any) -> String { (value as? String) ?? String(describing: value) }

internal func agentRuntimeJSON(_ value: Any?, originalJSON: String? = nil) -> String? {
    if let value, JSONSerialization.isValidJSONObject(value), let originalJSON { return originalJSON }
    guard let value, JSONSerialization.isValidJSONObject(value),
          let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return value as? String }
    return text
}

internal func agentRuntimeStructuredJSON(_ value: Any) -> String? {
    guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]),
          let string = String(data: data, encoding: .utf8) else { return nil }
    return string
}


extension AgentRuntime {
    private func presentQuestions(id: String, form: AgentQuestionnaire, wire: [String: Any]) throws {
        guard questions.count < 12, questions.values.reduce(0, { $0 + $1.form.transcriptByteCount }) + form.transcriptByteCount <= 128 * 1024 else { throw AgentRuntimeError("Too many pending question forms.") }
        questions[id] = (form, wire)
        onEvent(.item(AgentChatItem(id: id, kind: .approval, text: "Questions for you", isComplete: false,
                                   questionnaire: form)))
        onEvent(.status(.waiting))
    }

    func answer(request id: String, answers: [String: [String]], cancelled: Bool) async throws {
        try await perform {
            guard let pending = self.questions[id] else {
                if self.answeredQuestions.contains(id) { return }
                throw AgentRuntimeError("This question is no longer pending.")
            }
            try pending.form.validate(answers: answers, cancelled: cancelled)
            if pending.wire["elicitation"] != nil {
                // A form answered without offered decisions: Submit accepts, Cancel cancels.
                try self.decideElicitation(id, pending: pending, decision: cancelled ? "cancel" : "accept", answers: answers)
                return
            }
            if self.provider == .claude {
                var response: [String: Any] = ["behavior": cancelled ? "deny" : "allow"]
                if cancelled { response["message"] = "The user cancelled the questions." }
                else {
                    var input = pending.wire["input"] as? [String: Any] ?? [:]
                    input["answers"] = answers.mapValues { $0.joined(separator: ", ") }
                    response["updatedInput"] = input
                }
                if let tool = pending.wire["tool_use_id"] { response["toolUseID"] = tool }
                try self.write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
            } else {
                let values: [String: Any] = cancelled ? [:] : answers.mapValues { ["answers": $0] }
                try self.write(["id": pending.wire["wireID"] ?? id, "result": ["answers": values]])
            }
            self.questions.removeValue(forKey: id)
            self.answeredQuestions.insert(id)
            if self.answeredQuestions.count > 512 { self.answeredQuestions = [id] }
            let summary = cancelled ? nil : pending.form.questions.map { question in
                question.title + ": " + (question.secret ? "[Private answer provided]" : (answers[question.id] ?? []).joined(separator: ", "))
            }.joined(separator: "\n")
            self.onEvent(.item(AgentChatItem(id: id, kind: .approval,
                text: cancelled ? "Questions cancelled" : "Answered \(pending.form.questions.count) question(s)", detail: summary)))
            self.onEvent(.status(self.approvals.isEmpty && self.questions.isEmpty ? (self.busy ? .working : .idle) : .waiting))
        }
    }
}

private struct ApplicationCall {
    var call: AgentToolCall
    var item: AgentChatItem
    var result: AgentToolResult?
    var context: AgentToolExecutionContext
    var replies: [(AgentToolResult) -> [String: Any]]
}

extension AgentRuntime {
    private func applicationMCPResponse(_ id: String, _ body: [String: Any]) -> [String: Any] {
        ["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": body]]
    }

    private func receiveApplicationMCP(_ request: [String: Any], requestID: String) throws {
        guard request["server_name"] as? String == "agentkit" || request["server_name"] == nil else {
            try write(["type": "control_response", "response": ["subtype": "error", "request_id": requestID,
                       "error": "Unknown application tool server."]])
            return
        }
        let message = request["message"] as? [String: Any] ?? [:]
        guard let id = message["id"], !(id is NSNull) else {
            try write(applicationMCPResponse(requestID, ["mcp_response": [:]])); return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        let reply: ([String: Any]) -> [String: Any] = { [weak self] result in
            self?.applicationMCPResponse(requestID, ["mcp_response": ["jsonrpc": "2.0", "id": id, "result": result]]) ?? [:]
        }
        switch message["method"] as? String {
        case "initialize":
            try write(reply(["protocolVersion": params["protocolVersion"] ?? "2025-06-18", "capabilities": ["tools": [:]],
                             "serverInfo": ["name": "agentkit", "version": AgentKitVersion.current]]))
        case "ping":
            try write(reply([:]))
        case "tools/list":
            let definitions = applicationTools.map { tools in
                tools.definitions.map { tools.mcpToolDictionary(for: $0) }
            } ?? []
            try write(reply(["tools": definitions]))
        case "tools/call":
            let metadata = params["_meta"] as? [String: Any]
            let call = AgentToolCall(id: metadata?["claudecode/toolUseId"] as? String ?? agentRuntimeID(id),
                                    name: params["name"] as? String ?? "",
                                    arguments: try AgentJSONValue(foundation: params["arguments"] ?? [:]))
            runApplicationTool(call) { result in reply(Self.claudeApplicationResult(result)) }
        default:
            try write(applicationMCPResponse(requestID, ["mcp_response": ["jsonrpc": "2.0", "id": id,
                      "error": ["code": -32601, "message": "Method not found"]]]))
        }
    }

    private static func claudeApplicationResult(_ result: AgentToolResult) -> [String: Any] {
        var content: [[String: Any]] = [["type": "text", "text": result.text]]
        content += result.images.map { ["type": "image", "data": $0.data.base64EncodedString(), "mimeType": $0.mimeType] }
        return ["content": content, "isError": result.isError]
    }

    private static func codexApplicationResult(_ result: AgentToolResult) -> [String: Any] {
        var content: [[String: Any]] = [["type": "inputText", "text": result.text]]
        content += result.images.map { ["type": "inputImage", "imageUrl": "data:\($0.mimeType);base64,\($0.data.base64EncodedString())"] }
        return ["contentItems": content, "success": !result.isError]
    }

    private func runApplicationTool(_ call: AgentToolCall, reply: @escaping (AgentToolResult) -> [String: Any]) {
        do {
            guard let tools = applicationTools, tools.definitions.contains(where: { $0.name == call.name }) else {
                try write(reply(.failure("Unknown application tool: \(call.name)"))); return
            }
            guard busy, !interruptRequested, call.arguments.object != nil, !call.id.isEmpty, call.id.utf8.count <= 1024 else {
                try write(reply(.failure("The tool call was cancelled or its arguments are invalid."))); return
            }
            if var existing = applicationCalls[call.id] {
                guard existing.call == call else {
                    try write(reply(.failure("A tool call ID was reused with different arguments."))); return
                }
                if let result = existing.result { try write(reply(result)) }
                else { existing.replies.append(reply); applicationCalls[call.id] = existing }
                return
            }
            guard applicationTasks.count + applicationQueue.count < 64 else {
                try write(reply(.failure("Too many pending application tool calls."))); return
            }
            var item = AgentChatItem(id: call.id, kind: .tool, text: call.name, isComplete: false,
                                     tool: .init(name: call.name, category: .other, input: call.arguments.text,
                                                 status: .queued, presentation: .dynamicTool))
            item.tool?.isApplicationTool = true
            let context = AgentToolExecutionContext(callID: call.id, tool: call.name)
            applicationLeases[context.id] = context
            applicationCalls[call.id] = ApplicationCall(call: call, item: item, context: context, replies: [reply])
            applicationCallOrder.append(call.id)
            onEvent(.item(item))
            if tools.canRunConcurrently(call) { startApplicationTool(call.id) }
            else { applicationQueue.append(call.id); drainApplicationTools() }
        } catch { fail(error) }
    }

    private func drainApplicationTools() {
        guard !cancellingApplicationTools, busy, !interruptRequested, applicationSerialID == nil,
              !applicationQueue.isEmpty else { return }
        let id = applicationQueue.removeFirst()
        applicationSerialID = id
        startApplicationTool(id)
    }

    private func startApplicationTool(_ id: String) {
        guard let tools = applicationTools, var pending = applicationCalls[id], pending.result == nil else { return }
        let context = pending.context, call = pending.call, generation = processGeneration
        pending.item.tool?.status = .running
        pending.item.tool?.startedAt = Date()
        AgentLog.logger.info("application_tool_start call=\(id, privacy: .public) tool=\(call.name, privacy: .public) lease=\(context.id.uuidString, privacy: .public)")
        applicationCalls[id] = pending
        onEvent(.item(pending.item))
        applicationTasks[id] = Task { [weak self] in
            let result = await AgentToolExecutionContext.$current.withValue(context) {
                guard !context.isCancelled, !Task.isCancelled else { return AgentToolResult.failure("Tool call cancelled.") }
                return await tools.handle(call)
            }
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation,
                      self.applicationTasks[id] != nil, self.applicationCalls[id]?.context.id == context.id else { return }
                self.finishApplicationTool(id, result: result)
            }
        }
        // Do not race children in a task group: leaving its scope would wait for a
        // cancellation-uncooperative host. This timer retires the invocation directly.
        queue.asyncAfter(deadline: .now() + tools.executionTimeout) { [weak self] in
            guard let self, self.applicationTasks[id] != nil,
                  self.applicationCalls[id]?.context.id == context.id else { return }
            context.revoke()
            self.applicationTasks[id]?.cancel()
            self.finishApplicationTool(id, result: .failure("Tool timed out. Execution authority was revoked; inspect the application state before retrying."), timedOut: true)
        }
    }

    private func finishApplicationTool(_ id: String, result supplied: AgentToolResult, interrupted: Bool = false, timedOut: Bool = false) {
        guard var pending = applicationCalls[id], pending.result == nil else { return }
        var result = supplied
        do {
            try AgentChatAttachment.validate(result.images)
            guard result.images.allSatisfy({ ["image/jpeg", "image/png", "image/gif", "image/webp"].contains($0.mimeType) }) else {
                throw AgentRuntimeError("Unsupported tool image format.")
            }
        } catch {
            result.images = []
            result.text += "\nPresentation warning: " + error.localizedDescription
        }
        let fullText = result.text
        if result.text.utf8.count > 1024 * 1024 {
            var summary: [String: Any] = ["presentation_warning": "Result exceeds transport limit. Execution outcome is unchanged; full output is retained in the tool inspector.", "is_error": result.isError]
            if let original = try? JSONSerialization.jsonObject(with: Data(result.text.utf8)) as? [String: Any] {
                for key in ["revision", "draft_id", "operation_id", "mutation", "error"] {
                    if let value = original[key] as? String, value.utf8.count < 4096 { summary[key] = value }
                }
            }
            result.text = agentRuntimeJSON(summary) ?? "Execution finished; full output is retained in the tool inspector."
        }
        pending.result = result
        pending.item.isComplete = true
        pending.item.detail = result.text
        pending.item.tool?.output = fullText
        pending.item.tool?.status = interrupted ? .interrupted : timedOut ? .timedOut : result.isError ? .failed : .completed
        pending.item.tool?.completedAt = Date()
        AgentLog.logger.info("application_tool_finish call=\(id, privacy: .public) tool=\(pending.call.name, privacy: .public) status=\(pending.item.tool?.status?.rawValue ?? "unknown", privacy: .public)")
        pending.item.attachments = result.images.isEmpty ? nil : result.images.map(\.descriptor)
        let replies = pending.replies
        pending.replies.removeAll()
        applicationCalls[id] = pending
        applicationTasks.removeValue(forKey: id)
        if applicationSerialID == id { applicationSerialID = nil }
        onEvent(result.images.isEmpty ? .item(pending.item) : .toolItem(pending.item, images: result.images))
        if !closed, !failed {
            do { for reply in replies { try write(reply(result)) } }
            catch { fail(error) }
        }
        drainApplicationTools()
        // Keep enough completed call IDs to deduplicate provider retries without growing forever.
        while applicationCallOrder.count > 512, let first = applicationCallOrder.first,
              applicationCalls[first]?.result != nil {
            applicationCallOrder.removeFirst(); applicationCalls.removeValue(forKey: first)
        }
    }

    private func cancelApplicationTools() {
        cancellingApplicationTools = true
        let leases = applicationLeases.values
        applicationLeases.removeAll()
        for context in leases { context.revoke() }
        let ids = Set(applicationTasks.keys).union(applicationQueue)
        applicationQueue.removeAll()
        applicationSerialID = nil
        for id in ids {
            applicationTasks[id]?.cancel()
            finishApplicationTool(id, result: .failure("Tool call cancelled; no further work is authorized."), interrupted: true)
        }
        cancellingApplicationTools = false
    }
}

/// A server request's key: its transcript item ID and the session's request name. Numbers
/// keep their decimal spelling, as before; a string that reads as a number, or as such an
/// escape, is prefixed, so request `7` and request `"7"` never share an item.
internal func agentProviderRequestKey(_ value: Any) -> String {
    if let text = value as? String {
        return Double(text) != nil || text.hasPrefix("str:") ? "str:" + text : text
    }
    return agentRuntimeID(value)
}

/// The request ID exactly as the provider sent it.
internal func agentProviderRequestValue(_ value: Any) -> AgentJSONValue? {
    if let text = value as? String { return .string(text) }
    if let number = value as? NSNumber { return .number(number.doubleValue) }
    return nil
}

// MARK: Provider requests with offered decisions

extension AgentRuntime {
    /// Codex's command, file-change and permission approvals: the provider's own decisions,
    /// what is asked for, and who asked.
    fileprivate func receiveCodexApproval(method: String, id: String, wireID: Any, params: [String: Any]) throws {
        var approval = params
        approval["wireID"] = wireID
        approval["method"] = method
        let permissions = method == "item/permissions/requestApproval"
        let (offered, offeredValues) = permissions ? Self.permissionDecisions() : Self.codexDecisions(method: method, params: params)
        let (kept, keptValues, held) = heldStandingDecisions(method: method, params: params, decisions: offered, values: offeredValues)
        var decisions = kept, values = keptValues
        // Every card can refuse the request: offered no refusal, a Decline of AgentKit's own
        // answers it with an error, as a request AgentKit can't show is refused.
        if !decisions.contains(where: { $0.kind == .decline || $0.kind == .cancel }), values["decline"] == nil {
            decisions.append(.init(id: "decline", kind: .decline, label: "Decline", consequence: "Refuses it; the agent carries on without it."))
            values["decline"] = NSNull()
        }
        // As JSON, like the rest of the request it is kept with.
        if let held, let rule = held.rule { approval["heldGrant"] = ["rule": rule, "exact": held.exact == true] }
        guard !decisions.isEmpty else {
            try write(["id": wireID, "error": ["code": -32602, "message": "AgentKit can't show any of the decisions offered for this request."]])
            onEvent(.item(AgentChatItem(kind: .notice, text: "Codex asked for an approval with no decision AgentKit can show, so it was refused.")))
            return
        }
        approval["decisionValues"] = values
        var requested: [String] = []
        let summary: String
        let scope: String?
        switch method {
        case "item/permissions/requestApproval":
            requested = Self.describe(permissions: params["permissions"] as? [String: Any] ?? [:])
            summary = params["reason"] as? String ?? "Allow additional permissions"
            scope = (params["cwd"] as? String).map { "Working in " + $0 }
        case "item/fileChange/requestApproval":
            summary = params["reason"] as? String ?? "Approve file changes"
            scope = (params["grantRoot"] as? String).map { "Writes under " + $0 }
        default:
            summary = params["command"] as? String ?? params["reason"] as? String ?? "Run a command"
            scope = (params["cwd"] as? String).map { "Runs in " + $0 }
            if let reason = params["reason"] as? String, params["command"] != nil { requested.append(reason) }
            if let host = (params["networkApprovalContext"] as? [String: Any])?["host"] as? String { requested.append("Network access to " + host) }
        }
        let interaction = AgentApprovalRequest(method: method, providerRequestID: agentProviderRequestValue(wireID), summary: summary,
            scope: scope, requested: requested.isEmpty ? nil : Array(requested.prefix(64)), decisions: decisions, origin: origin(params))
        approvals[id] = approval
        interactions[id] = interaction
        if try answerByPolicy(id, AgentPermissionRequests.codex(method: method, params: params, directory: launchDirectory ?? directory)) {
            return
        }
        if automaticallyAllows(approval), let allow = interaction.only(.allowOnce) {
            try writeCodexDecision(id, approval: approval, decision: allow.id)
            finishDecision(id, approval: approval, decision: allow, automatic: true)
            return
        }
        let kind = method == "item/fileChange/requestApproval" ? "file-change" : permissions ? "permissions" : "command"
        onEvent(.item(AgentChatItem(id: id, kind: .approval, text: summary, detail: agentRuntimeJSON(params), isComplete: false,
                                   workContext: .init(providerTurnID: params["turnId"] as? String, requestKind: kind),
                                   interaction: interaction)))
        onEvent(.status(.waiting))
    }

    /// The decisions Codex offers for a command or file change: `availableDecisions` in its
    /// order when sent, else the four its schema defines. Unknown ones are left out.
    static func codexDecisions(method: String, params: [String: Any]) -> ([AgentApprovalDecision], [String: Any]) {
        let offered: [Any] = params["availableDecisions"] as? [Any] ?? ["accept", "acceptForSession", "decline", "cancel"]
        let command = method == "item/commandExecution/requestApproval"
        var decisions: [AgentApprovalDecision] = [], values: [String: Any] = [:]
        for value in offered {
            let decision: AgentApprovalDecision?
            if let token = value as? String {
                switch token {
                case "accept": decision = .init(id: token, kind: .allowOnce, label: "Allow once",
                    consequence: command ? "Runs this command only." : "Applies these changes only.")
                case "acceptForSession": decision = .init(id: token, kind: .allowSession, label: "Allow for session",
                    consequence: command ? "Runs it, and matching commands without asking until Codex restarts." : "Applies them, and later changes to the same files without asking until Codex restarts.")
                case "decline": decision = .init(id: token, kind: .decline, label: "Decline", consequence: "Refuses it; the agent carries on without it.")
                case "cancel": decision = .init(id: token, kind: .cancel, label: "Decline and stop", consequence: "Refuses it and stops the turn.")
                default: decision = nil
                }
            } else if let object = value as? [String: Any], object.count == 1, let key = object.keys.first {
                let body = object[key] as? [String: Any] ?? [:]
                switch key {
                case "acceptWithExecpolicyAmendment":
                    let prefix = (body["execpolicy_amendment"] as? [String])?.joined(separator: " ") ?? ""
                    decision = .init(id: key, kind: .allowAlways, label: prefix.isEmpty ? "Always allow" : "Always allow “\(prefix.prefix(60))”",
                                     consequence: "Runs it, and adds a rule to Codex's own settings so commands starting with it run without asking, in later conversations too.")
                case "applyNetworkPolicyAmendment":
                    let amendment = body["network_policy_amendment"] as? [String: Any] ?? [:]
                    let host = amendment["host"] as? String ?? "this host"
                    let allow = amendment["action"] as? String == "allow"
                    decision = .init(id: key, kind: allow ? .allowAlways : .decline,
                                     label: (allow ? "Always allow " : "Always block ") + String(host.prefix(60)),
                                     consequence: allow ? "Adds a rule to Codex's own settings allowing connections to \(host), in later conversations too."
                                         : "Adds a rule refusing connections to \(host).")
                default: decision = nil
                }
            } else { decision = nil }
            guard let decision, values[decision.id] == nil else { continue }
            decisions.append(decision)
            values[decision.id] = value
        }
        return (decisions, values)
    }

    /// The tool name AgentKit's own grants for Codex commands carry, matched as shell commands.
    static let codexCommandTool = "Bash"
    /// The grant `heldStandingDecisions` kept with a Codex request.
    static func heldGrant(_ approval: [String: Any]) -> AgentApprovalGrant? {
        guard let held = approval["heldGrant"] as? [String: Any], let rule = held["rule"] as? String else { return nil }
        if held["exact"] as? Bool == true { return .command(rule, tool: codexCommandTool) }
        return rule.hasSuffix(":*") ? .commandPrefix(String(rule.dropLast(2)), tool: codexCommandTool) : nil
    }

    /// The decision that stands for a standing approval AgentKit keeps rather than Codex.
    static let heldStandingDecision = "agentkitConversation"

    /// The decisions to offer while the host has a permission policy. Codex keeps a
    /// standing approval itself, for the session or in its exec-policy rules for every
    /// later session, and stops asking about what it covers, so the policy would never see
    /// those calls. Instead a command is answered once and AgentKit keeps the grant, as for
    /// Claude: an exact command, or the prefix Codex proposed when AgentKit's strict matcher
    /// offers it, weighed after the policy. Other standing allows, such as for file changes,
    /// more permissions or a network host, aren't offered. Without a policy Codex's own
    /// choices stand, as the person sees them on the card.
    private func heldStandingDecisions(method: String, params: [String: Any], decisions: [AgentApprovalDecision],
                                       values: [String: Any]) -> ([AgentApprovalDecision], [String: Any], AgentApprovalGrant?) {
        guard launch.permissionPolicy != nil else { return (decisions, values, nil) }
        let standing = { (decision: AgentApprovalDecision) in decision.kind == .allowSession || decision.kind == .allowAlways }
        guard decisions.contains(where: standing) else { return (decisions, values, nil) }
        var kept = decisions.filter { !standing($0) }, values = values
        for decision in decisions where standing(decision) { values[decision.id] = nil }
        let request = AgentPermissionRequests.codex(method: method, params: params, directory: launchDirectory ?? directory)
        guard request.kind == .command, let command = request.command, !command.isEmpty, command.utf8.count <= 4096,
              let once = kept.firstIndex(where: { $0.kind == .allowOnce }) else { return (kept, values, nil) }
        let proposed = (params["availableDecisions"] as? [Any] ?? []).lazy
            .compactMap { (($0 as? [String: Any])?["acceptWithExecpolicyAmendment"] as? [String: Any])?["execpolicy_amendment"] as? [String] }
            .compactMap { AgentApprovalGrant.commandPrefix($0.joined(separator: " "), tool: Self.codexCommandTool) }
            .first { $0.covers(tool: Self.codexCommandTool, subject: command) }
        let grant = proposed ?? .command(command, tool: Self.codexCommandTool)
        guard grant.covers(tool: Self.codexCommandTool, subject: command) else { return (kept, values, nil) }
        kept.insert(.init(id: Self.heldStandingDecision, kind: .allowSession, label: "Allow in this conversation",
                          consequence: "Runs it, and allows \(grant.summary) without asking for the rest of this conversation; the app's policy is still asked first."),
                    at: kept.index(after: once))
        values[Self.heldStandingDecision] = values[kept[once].id]
        return (kept, values, grant)
    }

    /// A permission grant reaches this turn or the whole session; declining grants nothing.
    static func permissionDecisions() -> ([AgentApprovalDecision], [String: Any]) {
        ([.init(id: "turn", kind: .allowOnce, label: "Allow for this turn", consequence: "Grants the permissions until this turn ends."),
          .init(id: "session", kind: .allowSession, label: "Allow for session", consequence: "Grants the permissions until Codex restarts."),
          .init(id: "decline", kind: .decline, label: "Decline", consequence: "Grants nothing; the agent carries on without them.")],
         ["turn": "turn", "session": "session", "decline": "decline"])
    }

    /// The requested permission profile, a line per path or capability.
    static func describe(permissions: [String: Any]) -> [String] {
        var lines: [String] = []
        let files = permissions["fileSystem"] as? [String: Any] ?? [:]
        for path in files["read"] as? [String] ?? [] { lines.append("Read " + path) }
        for path in files["write"] as? [String] ?? [] { lines.append("Write " + path) }
        for entry in files["entries"] as? [[String: Any]] ?? [] {
            let access = (entry["access"] as? String).map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? "Access"
            let path = entry["path"] as? [String: Any] ?? [:]
            let target = path["path"] as? String ?? path["pattern"] as? String
                ?? ((path["value"] as? [String: Any])?["kind"] as? String).map { "special: " + $0 } ?? "a path"
            lines.append(access + " " + target)
        }
        if let network = permissions["network"] as? [String: Any], network["enabled"] as? Bool == true { lines.append("Network access") }
        return lines.isEmpty ? ["No specific access listed"] : lines
    }

    /// Who asked: a child agent's thread, named by the row that started it.
    fileprivate func origin(_ params: [String: Any]) -> AgentRequestOrigin? {
        guard let thread = params["threadId"] as? String, let threadID, thread != threadID else { return nil }
        return AgentRequestOrigin(threadID: thread, agentID: thread, toolUseID: childThreads[thread])
    }

    fileprivate func claudeInteraction(id: String, tool: String, grant: AgentApprovalGrant?, origin: AgentRequestOrigin) -> AgentApprovalRequest {
        var decisions: [AgentApprovalDecision] = [.init(id: "allow", kind: .allowOnce, label: "Allow")]
        if let grant {
            decisions.append(.init(id: "allowAlways", kind: .allowSession, label: "Always Allow",
                                   consequence: "Allows \(grant.summary) without asking for the rest of this conversation."))
        }
        decisions.append(.init(id: "deny", kind: .decline, label: "Deny"))
        return AgentApprovalRequest(method: "can_use_tool", providerRequestID: .string(id), summary: tool,
                                    scope: grant.map { "Always Allow covers \($0.summary)" }, decisions: decisions, origin: origin)
    }

    /// An MCP server's elicitation: a form of primitive fields becomes the native question
    /// card, an empty form an approval; anything else is refused explicitly.
    fileprivate func receiveCodexElicitation(id: String, wireID: Any, params: [String: Any]) throws {
        let server = params["serverName"] as? String ?? "An MCP server"
        let message = params["message"] as? String ?? "\(server) asks for input"
        let parsed: Result<(AgentQuestionnaire?, [String: [String: Any]]), AgentRuntimeError>
        if params["mode"] as? String == "form", let schema = params["requestedSchema"] as? [String: Any] {
            parsed = Self.elicitationForm(schema)
        } else {
            parsed = .failure(AgentRuntimeError("its \(params["mode"] as? String ?? "unknown") mode isn't supported"))
        }
        switch parsed {
        case .failure(let reason):
            try write(["id": wireID, "error": ["code": -32602, "message": "AgentKit can't show this MCP request: \(reason.message)."]])
            onEvent(.item(AgentChatItem(kind: .notice, text: "\(server) asked for input AgentKit can't show (\(reason.message)), so the request was refused.")))
        case .success(let (form, fields)):
            var wire = params
            wire["wireID"] = wireID
            wire["elicitation"] = true
            wire["fields"] = fields
            let decisions: [AgentApprovalDecision] = [
                .init(id: "accept", kind: form == nil ? .allowOnce : .submit, label: form == nil ? "Allow" : "Submit",
                      consequence: form == nil ? "Tells \(server) to go ahead." : "Sends your answers to \(server)."),
                .init(id: "decline", kind: .decline, label: "Decline", consequence: "Tells \(server) you declined."),
                .init(id: "cancel", kind: .cancel, label: "Cancel", consequence: "Dismisses the request without an answer.")]
            let interaction = AgentApprovalRequest(method: "mcpServer/elicitation/request", providerRequestID: agentProviderRequestValue(wireID),
                summary: message, scope: "MCP server " + server, decisions: decisions, origin: origin(params))
            interactions[id] = interaction
            if let form {
                guard questions.count < 12 else { throw AgentRuntimeError("Too many pending question forms.") }
                questions[id] = (form, wire)
            } else {
                approvals[id] = wire
            }
            onEvent(.item(AgentChatItem(id: id, kind: .approval, text: message, isComplete: false,
                                       workContext: .init(providerTurnID: params["turnId"] as? String, requestKind: "elicitation"),
                                       questionnaire: form, interaction: interaction)))
            onEvent(.status(.waiting))
        }
    }

    /// The form's questions and, per field, how an answer becomes its typed value.
    static func elicitationForm(_ schema: [String: Any]) -> Result<(AgentQuestionnaire?, [String: [String: Any]]), AgentRuntimeError> {
        guard schema["type"] as? String == "object", let properties = schema["properties"] as? [String: Any] else {
            return .failure(AgentRuntimeError("its form isn't an object schema"))
        }
        guard !properties.isEmpty else { return .success((nil, [:])) }
        guard properties.count <= 12 else { return .failure(AgentRuntimeError("it has more than 12 fields")) }
        let required = Set(schema["required"] as? [String] ?? [])
        var questions: [AgentQuestionnaire.Question] = [], fields: [String: [String: Any]] = [:]
        for name in properties.keys.sorted() {
            guard let field = properties[name] as? [String: Any], let type = field["type"] as? String else {
                return .failure(AgentRuntimeError("field \(name) has no type"))
            }
            var title = field["title"] as? String ?? name
            if let description = field["description"] as? String, !description.isEmpty { title += " — " + description }
            var options: [(label: String, value: String)] = []
            var multiple = false
            switch type {
            case "string":
                if let values = field["enum"] as? [String] {
                    let names = field["enumNames"] as? [String]
                    options = values.enumerated().map { (names?.indices.contains($0.offset) == true ? names?[$0.offset] ?? $0.element : $0.element, $0.element) }
                } else if let choices = field["oneOf"] as? [[String: Any]] {
                    options = choices.compactMap { choice in (choice["const"] as? String).map { (choice["title"] as? String ?? $0, $0) } }
                }
            case "array":
                multiple = true
                let items = field["items"] as? [String: Any] ?? [:]
                if let values = items["enum"] as? [String] { options = values.map { ($0, $0) } }
                else if let choices = items["anyOf"] as? [[String: Any]] {
                    options = choices.compactMap { choice in (choice["const"] as? String).map { (choice["title"] as? String ?? $0, $0) } }
                }
                guard !options.isEmpty else { return .failure(AgentRuntimeError("list field \(name) offers no choices")) }
            case "boolean": options = [("Yes", "true"), ("No", "false")]
            case "number", "integer": break
            default: return .failure(AgentRuntimeError("field \(name) has unsupported type \(type)"))
            }
            guard Set(options.map(\.label)).count == options.count else { return .failure(AgentRuntimeError("field \(name) repeats a choice")) }
            questions.append(.init(id: name, title: title, options: options.map { .init(label: $0.label) }, multiple: multiple,
                                   required: required.contains(name)))
            fields[name] = ["type": type, "choices": Dictionary(options.map { ($0.label, $0.value) }, uniquingKeysWith: { first, _ in first }),
                            "closed": !options.isEmpty]
        }
        let form = AgentQuestionnaire(questions: questions)
        do { try form.validate() } catch { return .failure(AgentRuntimeError("its form is too large")) }
        return .success((form, fields))
    }

    /// Answers a request with one of its offered decisions.
    func decide(request id: String, decision: String, answers: [String: [String]]?) async throws {
        try await perform {
            if self.decided[id] == decision { return }
            if let pending = self.questions[id] {
                guard pending.wire["elicitation"] != nil else { throw AgentRuntimeError("Answer this form with its questions.") }
                try self.decideElicitation(id, pending: pending, decision: decision, answers: answers ?? [:])
                return
            }
            guard let approval = self.approvals[id], let interaction = self.interactions[id],
                  let chosen = interaction.decision(decision) else {
                throw AgentRuntimeError(self.decided[id] != nil ? "This request was already answered." : "This request is no longer pending.")
            }
            if self.provider == .claude {
                let proposal = decision == "allowAlways" ? Self.proposedGrant(approval) : nil
                if decision == "allowAlways", proposal == nil { throw AgentRuntimeError("This request can only be allowed once.") }
                try self.resolveClaude(id, approval: approval, allow: chosen.kind.allows)
                self.finishDecision(id, approval: approval, decision: chosen, automatic: false)
                if let proposal { try self.grant(proposal) }
            } else if self.launch.permissionPolicy != nil, chosen.kind == .allowSession || chosen.kind == .allowAlways,
                      decision != Self.heldStandingDecision {
                // Offered before the host set its policy: answered once, and nothing is kept,
                // so the policy sees the next call.
                guard let once = interaction.only(.allowOnce) else {
                    throw AgentRuntimeError("While the app's permission policy is on, Codex can only be allowed once here.")
                }
                try self.writeCodexDecision(id, approval: approval, decision: once.id)
                self.finishDecision(id, approval: approval, decision: once, automatic: false)
            } else {
                try self.writeCodexDecision(id, approval: approval, decision: decision)
                self.finishDecision(id, approval: approval, decision: chosen, automatic: false)
                if decision == Self.heldStandingDecision, let held = Self.heldGrant(approval) { try self.grant(held) }
            }
        }
    }

    private func resolveClaude(_ id: String, approval: [String: Any], allow: Bool) throws {
        var response: [String: Any] = ["behavior": allow ? "allow" : "deny"]
        if allow { response["updatedInput"] = approval["input"] as? [String: Any] ?? [:] }
        else { response["message"] = "User declined tool execution." }
        if let toolID = approval["tool_use_id"] { response["toolUseID"] = toolID }
        try write(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
    }

    fileprivate func decideElicitation(_ id: String, pending: (form: AgentQuestionnaire, wire: [String: Any]), decision: String,
                                       answers: [String: [String]]) throws {
        guard ["accept", "decline", "cancel"].contains(decision) else { throw AgentRuntimeError("The MCP server didn't offer that answer.") }
        var result: [String: Any] = ["action": decision]
        if decision == "accept" {
            try pending.form.validate(answers: answers, cancelled: false)
            let fields = pending.wire["fields"] as? [String: [String: Any]] ?? [:]
            var content: [String: Any] = [:]
            for question in pending.form.questions {
                guard let values = answers[question.id], !values.isEmpty, let field = fields[question.id] else { continue }
                content[question.id] = try Self.typed(values, field: field, title: question.title)
            }
            result["content"] = content
        } else { result["content"] = NSNull() }
        try write(["id": pending.wire["wireID"] ?? id, "result": result])
        questions.removeValue(forKey: id)
        answeredQuestions.insert(id)
        var interaction = interactions.removeValue(forKey: id)
        interaction?.chosen = decision
        interaction?.outcome = .decided
        decided[id] = decision
        let summary = decision != "accept" ? nil : pending.form.questions.map { question in
            question.title + ": " + (answers[question.id] ?? []).joined(separator: ", ")
        }.joined(separator: "\n")
        let label = interaction?.decision(decision)?.label ?? decision
        onEvent(.item(AgentChatItem(id: id, kind: .approval, text: decision == "accept" ? "Submitted" : label == "Cancel" ? "Cancelled" : "Declined",
                                   detail: summary, interaction: interaction)))
        onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// An answer as the field's schema type: a number, a boolean, a choice's value or a list.
    static func typed(_ values: [String], field: [String: Any], title: String) throws -> Any {
        let choices = field["choices"] as? [String: String] ?? [:]
        let closed = field["closed"] as? Bool == true
        let mapped = try values.map { value -> String in
            if let choice = choices[value] { return choice }
            guard !closed else { throw AgentRuntimeError("Choose one of the offered answers for “\(title)”.") }
            return value
        }
        switch field["type"] as? String {
        case "array": return mapped
        case "boolean": return mapped.first == "true"
        case "integer":
            guard let first = mapped.first, let number = Int(first.trimmingCharacters(in: .whitespaces)) else {
                throw AgentRuntimeError("“\(title)” needs a whole number.")
            }
            return number
        case "number":
            guard let first = mapped.first, let number = Double(first.trimmingCharacters(in: .whitespaces)), number.isFinite else {
                throw AgentRuntimeError("“\(title)” needs a number.")
            }
            return number
        default: return mapped.first ?? ""
        }
    }

    fileprivate func writeCodexDecision(_ id: String, approval: [String: Any], decision: String) throws {
        let wireID = approval["wireID"] ?? id
        if approval["elicitation"] != nil {
            guard ["accept", "decline", "cancel"].contains(decision) else { throw AgentRuntimeError("The MCP server didn't offer that answer.") }
            try write(["id": wireID, "result": ["action": decision, "content": decision == "accept" ? [String: Any]() as Any : NSNull() as Any]])
            return
        }
        let values = approval["decisionValues"] as? [String: Any] ?? [:]
        guard let value = values[decision] else { throw AgentRuntimeError("Codex didn't offer that decision.") }
        if value is NSNull {
            // AgentKit's own Decline, for a request Codex offered no refusal for.
            try write(["id": wireID, "error": ["code": -32000, "message": "The person declined this request."]])
            return
        }
        if approval["method"] as? String == "item/permissions/requestApproval" {
            let granted: Any = decision == "decline" ? [String: Any]() : approval["permissions"] ?? [String: Any]()
            try write(["id": wireID, "result": ["permissions": granted, "scope": decision == "session" ? "session" : "turn"]])
        } else {
            try write(["id": wireID, "result": ["decision": value]])
        }
    }

    /// Records a decision sent, on the card and in its history.
    fileprivate func finishDecision(_ id: String, approval: [String: Any], decision: AgentApprovalDecision, automatic: Bool,
                                    text: String? = nil) {
        approvals.removeValue(forKey: id)
        decided[id] = decision.id
        if decided.count > 512 { decided = [id: decision.id] }
        if id.utf8.count <= 1024, completedApprovals.insert(id).inserted {
            completedApprovalOrder.append(id)
            if completedApprovalOrder.count > 512 { completedApprovals.remove(completedApprovalOrder.removeFirst()) }
        }
        var interaction = interactions.removeValue(forKey: id)
        interaction?.chosen = decision.id
        interaction?.outcome = automatic ? .automatic : .decided
        let text = text ?? (automatic ? "Automatically approved" : Self.recorded(decision))
        onEvent(.item(AgentChatItem(id: id, kind: .approval, text: text, interaction: interaction)))
        onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// The history's words for a decision sent, matching its kind.
    static func recorded(_ decision: AgentApprovalDecision) -> String {
        switch decision.kind {
        case .allowOnce: "Approved"
        case .allowSession: "Approved for the session"
        case .allowAlways: "Approved: " + decision.label
        case .decline: decision.id == "decline" || decision.id == "deny" ? "Declined" : "Declined: " + decision.label
        case .cancel: "Declined and stopped"
        case .submit: "Submitted"
        default: decision.label
        }
    }

    /// Ends a pending request nobody answered, keeping its card with how it ended.
    fileprivate func settle(_ id: String, text: String, outcome: AgentApprovalRequest.Outcome) {
        var interaction = interactions.removeValue(forKey: id)
        interaction?.outcome = outcome
        onEvent(.item(AgentChatItem(id: id, kind: .approval, text: text, interaction: interaction)))
    }

    /// Follows Codex's child agents: which row started each thread, and when one ends, its
    /// unanswered requests expire, since nothing is waiting for their answer.
    fileprivate func observeCodexChildren(method: String?, params: [String: Any]) {
        if method == "item/started" || method == "item/completed",
           let item = params["item"] as? [String: Any], item["type"] as? String == "collabAgentToolCall", let row = item["id"] as? String {
            for thread in item["receiverThreadIds"] as? [String] ?? [] where childThreads[thread] == nil || childThreads.count < 256 {
                childThreads[thread] = childThreads[thread] ?? row
            }
            for (thread, state) in item["agentsStates"] as? [String: [String: Any]] ?? [:]
                where ["completed", "errored", "shutdown", "interrupted", "notFound"].contains(state["status"] as? String ?? "") {
                expireRequests(from: thread)
            }
        }
        if method == "thread/closed", let thread = params["threadId"] as? String, thread != threadID { expireRequests(from: thread) }
    }

    fileprivate func expireRequests(from thread: String) {
        let expired = interactions.filter { $0.value.origin?.threadID == thread }.map(\.key)
        guard !expired.isEmpty else { return }
        for id in expired {
            approvals.removeValue(forKey: id)
            questions.removeValue(forKey: id)
            settle(id, text: "Expired: the agent that asked has ended", outcome: .expired)
        }
        onEvent(.status(approvals.isEmpty && questions.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// Codex's rolling limits: a reached limit is shown with the latest reset it names.
    fileprivate func observeCodexRateLimits(_ limits: [String: Any]) {
        let resets = ["primary", "secondary"].compactMap { (limits[$0] as? [String: Any])?["resetsAt"] as? NSNumber }
            .map { Date(timeIntervalSince1970: $0.doubleValue) }
        if let latest = resets.max() { codexRateLimitReset = latest }
        guard let reached = limits["rateLimitReachedType"] as? String else { return }
        onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: resets.max(),
            message: reached == "rate_limit_reached" ? "Usage limit reached" : reached.replacingOccurrences(of: "_", with: " ").capitalized)))
    }

    /// A turn Codex ends at a usage limit is marked so before it fails.
    fileprivate func reportCodexUsageLimit(_ error: [String: Any]?) {
        guard let info = error?["codexErrorInfo"] as? String, info == "usageLimitExceeded" || info == "rateLimitExceeded" else { return }
        onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: codexRateLimitReset,
                                            message: error?["message"] as? String ?? "Usage limit reached")))
    }
}
