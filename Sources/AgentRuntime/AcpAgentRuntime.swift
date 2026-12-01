import Foundation
import AgentCore
import os

// Agent Client Protocol (https://agentclientprotocol.com): JSON-RPC 2.0, one message a line
// on stdio.

/// What an ACP agent lets a session choose: a model, a reasoning level and a mode, as
/// `configOptions` (newer agents) or `models` and `modes` (older ones, such as Gemini CLI).
struct AcpSessionOptions: Equatable {
    struct Choice: Equatable {
        var id: String
        var name: String
        var description: String?
    }

    struct Option: Equatable {
        var id: String
        var category: String?
        var current: String?
        var choices: [Choice]
    }

    var configOptions: [Option] = []
    var models: [Choice] = []
    var currentModel: String?
    var modes: [Choice] = []
    var currentMode: String?

    init() {}

    init(_ response: [String: Any]) {
        update(response)
    }

    mutating func update(_ response: [String: Any]) {
        if let options = response["configOptions"] as? [[String: Any]] { configOptions = options.compactMap(Self.option) }
        if let models = response["models"] as? [String: Any] {
            self.models = (models["availableModels"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["modelId"] as? String, !id.isEmpty else { return nil }
                return Choice(id: id, name: ($0["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? id,
                              description: $0["description"] as? String)
            }
            currentModel = models["currentModelId"] as? String ?? currentModel
        }
        if let modes = response["modes"] as? [String: Any] {
            self.modes = (modes["availableModes"] as? [[String: Any]] ?? []).compactMap {
                guard let id = $0["id"] as? String, !id.isEmpty else { return nil }
                return Choice(id: id, name: $0["name"] as? String ?? id, description: $0["description"] as? String)
            }
            currentMode = modes["currentModeId"] as? String ?? currentMode
        }
    }

    private static func option(_ row: [String: Any]) -> Option? {
        guard let id = row["id"] as? String, row["type"] as? String ?? "select" == "select" else { return nil }
        var choices: [Choice] = []
        for entry in row["options"] as? [[String: Any]] ?? [] {
            if let value = entry["value"] as? String {
                choices.append(Choice(id: value, name: entry["name"] as? String ?? value, description: entry["description"] as? String))
            } else if let group = entry["options"] as? [[String: Any]] {
                // A grouped select lists its choices under each group.
                for nested in group {
                    guard let value = nested["value"] as? String else { continue }
                    choices.append(Choice(id: value, name: nested["name"] as? String ?? value, description: nested["description"] as? String))
                }
            }
        }
        return Option(id: id, category: row["category"] as? String, current: row["currentValue"] as? String, choices: choices)
    }

    func option(_ category: String) -> Option? {
        configOptions.first { $0.category == category } ?? configOptions.first { $0.id == category }
    }

    /// The models to offer, as the option or the model list has them.
    var modelChoices: [Choice] { option("model")?.choices ?? models }
    var model: String? { option("model")?.current ?? currentModel }
    var modeChoices: [Choice] { option("mode")?.choices ?? modes }
    var mode: String? { option("mode")?.current ?? currentMode }
    var effortChoices: [Choice] { option("thought_level")?.choices ?? [] }

    /// The agent's plan mode, when it has one.
    var planMode: String? {
        modeChoices.first { $0.id.lowercased() == "plan" }?.id
            ?? modeChoices.first { $0.id.lowercased().contains("plan") || $0.name.lowercased().contains("plan") }?.id
    }

    /// The mode that approves every tool itself, such as Gemini's `yolo`.
    var fullAccessMode: String? {
        let names = ["yolo", "bypasspermissions", "full-access", "fullaccess", "full_access", "autopilot", "dangerously"]
        return modeChoices.first { choice in names.contains { choice.id.lowercased().contains($0) || choice.name.lowercased().contains($0) } }?.id
    }

    /// The agent's native auto-review mode, such as Antigravity's `auto`, which approves
    /// routine steps itself and escalates only when it needs the user.
    var autoMode: String? {
        modeChoices.first { $0.id.lowercased() == "auto" }?.id
    }

    /// The descriptors the model menu lists, each with the reasoning levels the agent offers.
    /// The reasoning option lists only the current model's levels; where the model list also
    /// names each family's variants, such as Antigravity's `gemini-4-neon-xhigh`, those say
    /// which levels each family has.
    func descriptors() -> [AgentModelDescriptor] {
        let levels: [AgentReasoningEffort] = [.init(rawValue: "minimal"), .low, .medium, .high, .xhigh, .max]
        let efforts = effortChoices.map(\.id).filter { $0 != "default" && $0 != "auto" }
            .map(AgentReasoningEffort.init(rawValue:)).filter { (try? $0.validate()) != nil }
        let defaultEffort = option("thought_level")?.current.flatMap { $0 == "default" ? nil : AgentReasoningEffort(rawValue: $0) }
        let variants = option("model") == nil ? [] : models.map(\.id)
        var seen = Set<String>()
        return modelChoices.compactMap { choice in
            guard seen.insert(choice.id).inserted else { return nil }
            let named = levels.filter { variants.contains(choice.id + "-" + $0.rawValue) }
            let efforts = named.isEmpty ? efforts : named
            let descriptor = AgentModelDescriptor(id: choice.id, title: choice.name, reasoningEfforts: efforts,
                                                  defaultReasoningEffort: defaultEffort, isDefault: choice.id == model)
            return (try? AgentModelCatalogReply(models: [descriptor]).validate()) == nil ? nil : descriptor
        }
    }
}

/// A conversation with an agent that speaks the Agent Client Protocol, such as Antigravity or Gemini CLI.
/// All protocol state is confined to `queue`; process readers never call client code directly.
internal final class AcpAgentRuntime: AgentSessionRuntime, @unchecked Sendable {
    private let queue = DispatchQueue(label: "agentkit.acp-runtime")
    private let provider: AgentChatProvider
    private let suppliedExecutable: URL?
    private let applicationTools: AgentToolConfiguration?
    private let applicationToolNames: Set<String>
    private var applicationOnly: Bool { applicationTools?.applicationOnly == true }
    private var applicationServer: AcpApplicationMCPServer?
    private var applicationRunner: AcpApplicationToolRunner?
    private let directory: String
    private var resumeSession: String?
    private let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    private let launchOverride: AgentProcess.Launch?
    private let requestTimeout: TimeInterval
    private var launch = AgentLaunch()
    private var process: AgentProcess?
    private var processGeneration = UUID()
    /// The process's own temporary folder, for agents that unpack into it.
    private var scratch: URL?
    private var closed = false
    private var failed = false
    private var sequence = 0
    private var pending: [String: (Result<Any, Error>) -> Void] = [:]

    private var initialized: [String: Any]? {
        didSet {
            let capabilities = initialized?["agentCapabilities"] as? [String: Any] ?? [:]
            let sessions = capabilities["sessionCapabilities"] as? [String: Any] ?? [:]
            let resumes = capabilities["loadSession"] as? Bool == true || sessions["resume"] != nil
            resumable.withLock { $0 = resumes }
        }
    }
    /// Whether the initialized agent loads or resumes sessions, read without its queue.
    private let resumable = OSAllocatedUnfairLock(initialState: false)
    private var sessionID: String?
    private var options = AcpSessionOptions()
    /// The selection the session started with, which an empty choice returns to.
    private var initialModel: String?
    private var initialEffort: String?
    private var initialMode: String?
    /// The first prompt of a new session carries host instructions.
    private var sentInstructions = false
    private var starting: [(Result<Void, Error>) -> Void]?

    private var busy = false
    /// Counts every `session/prompt`, so a prompt a steer superseded doesn't end the turn.
    private var promptGeneration = 0
    /// Antigravity's highest logged step before the current prompt, to find an error it ended the turn on silently.
    private var antigravityStepBeforePrompt: Int?
    /// Where Antigravity keeps each session's log; tests point it at a fixture.
    var antigravityConversationsDirectory: URL = AntigravityTurnOutcome.defaultConversationsDirectory
    /// The turn's prompt has answered, but work it started goes on, such as a command the agent
    /// waits on or a scheduled wake, and the agent will reply by itself. Also set for a turn the
    /// agent began on its own. Such a turn ends after a quiet spell.
    private var promptSettled = false
    private var lastProgress = Date()
    private var holdGeneration = 0
    /// How long a held turn waits after the agent's last update before it ends: briefly once
    /// nothing runs, and at most half an hour for a command that never reports back.
    var quietAfterWork: TimeInterval = 10
    var quietWhileWorking: TimeInterval = 30 * 60
    private var interruptRequested = false
    private var planMode = false
    private var accessMode: AgentAccessMode = .standard
    private var noticedModel = false
    private lazy var updates: AcpSessionUpdates = {
        let updates = AcpSessionUpdates(onEvent: onEvent)
        updates.applicationToolNames = applicationToolNames
        return updates
    }()

    private struct Permission {
        var wireID: Any
        var toolKind: String?
        var row: AgentChatItem
        var request: AgentApprovalRequest
    }
    /// An MCP-style prompt for input, such as Antigravity's questions: a form, or an empty
    /// one that only asks to go ahead.
    private struct Elicitation {
        var wireID: Any
        var row: AgentChatItem
        var form: AgentQuestionnaire?
        var fields: [String: [String: Any]]
    }
    private var permissions: [String: Permission] = [:]
    private var elicitations: [String: Elicitation] = [:]
    private var settledRequests: Set<String> = []

    private var name: String { (launch.provider ?? .builtIn(provider)).title }

    init(provider: AgentChatProvider, directory: String, resumeSession: String?,
         executable: URL? = nil, tools: AgentToolConfiguration? = nil,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.suppliedExecutable = executable
        self.applicationTools = tools
        self.applicationToolNames = Set(tools?.definitions.map(\.name) ?? [])
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = nil
        requestTimeout = 60
    }

    /// Test seam: a local fake agent, never a real provider or account.
    init(provider: AgentChatProvider, directory: String, resumeSession: String?, launch: AgentProcess.Launch,
         requestTimeout: TimeInterval = 30, tools: AgentToolConfiguration? = nil,
         onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.provider = provider
        self.suppliedExecutable = nil
        self.applicationTools = tools
        self.applicationToolNames = Set(tools?.definitions.map(\.name) ?? [])
        self.directory = directory
        self.resumeSession = resumeSession
        self.onEvent = onEvent
        launchOverride = launch
        self.requestTimeout = requestTimeout
    }

    func prepare(_ launch: AgentLaunch) {
        queue.sync { self.launch = launch }
    }

    // MARK: Sending

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort, attachments: [])
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?,
              attachments: [StagedAgentAttachment]) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard !self.closed, !self.failed else {
                    continuation.resume(throwing: AgentRuntimeError("Agent is closed or failed; start a new conversation to resume."))
                    return
                }
                guard !self.busy else {
                    continuation.resume(throwing: AgentRuntimeError("Wait for the current turn or interrupt it first."))
                    return
                }
                self.busy = true
                self.interruptRequested = false
                self.onEvent(.status(.working))
                self.ensureSession { result in
                    do {
                        try result.get()
                        self.select(model: model, effort: reasoningEffort) { result in
                            do {
                                try result.get()
                                try self.prompt(text: text, attachments: attachments)
                                continuation.resume()
                            } catch {
                                self.fail(error.localizedDescription)
                                continuation.resume(throwing: error)
                            }
                        }
                    } catch {
                        self.fail(error.localizedDescription)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func prompt(text: String, attachments: [StagedAgentAttachment], beginTurn: Bool = true) throws {
        guard let sessionID else { throw AgentRuntimeError("\(name) has no session.") }
        let capabilities = (initialized?["agentCapabilities"] as? [String: Any])?["promptCapabilities"] as? [String: Any]
        let images = capabilities?["image"] as? Bool == true
        let audio = capabilities?["audio"] as? Bool == true
        let embedded = capabilities?["embeddedContext"] as? Bool == true
        var content: [[String: Any]] = []
        var paths: [StagedAgentAttachment] = []
        for staged in attachments {
            let mime = staged.attachment.mimeType.lowercased()
            if images, AgentAttachments.imageTypes.contains(mime) {
                content.append(["type": "image", "mimeType": mime, "data": staged.attachment.data.base64EncodedString()])
            } else if audio, AgentAttachments.audioTypes.contains(mime), staged.attachment.data.count <= AgentAttachments.maxAudioBytes {
                content.append(["type": "audio", "mimeType": mime, "data": staged.attachment.data.base64EncodedString()])
            } else if embedded, mime.hasPrefix("text/") || mime == "application/json",
                      let text = String(data: staged.attachment.data, encoding: .utf8) {
                content.append(["type": "resource", "resource": ["uri": staged.url.absoluteString, "mimeType": mime, "text": text]])
            } else {
                // Files the agent can't take as content go as paths it reads itself.
                paths.append(staged)
            }
        }
        var blocks: [[String: Any]] = []
        // ACP has no system prompt, so a new session's first prompt carries host instructions.
        if !sentInstructions, resumeSession == nil, let instructions = launch.instructions {
            blocks.append(["type": "text", "text": "<system-reminder>\n\(instructions)\n</system-reminder>"])
        }
        sentInstructions = true
        blocks.append(["type": "text", "text": AgentAttachments.prompt(text: text, attachments: paths)])
        blocks += content
        if beginTurn { updates.beginTurn() }
        if provider == .antigravity {
            antigravityStepBeforePrompt = AntigravityTurnOutcome.lastStepIndex(sessionID: sessionID, in: antigravityConversationsDirectory)
        }
        promptGeneration += 1
        let generation = promptGeneration
        try request("session/prompt", params: ["sessionId": sessionID, "prompt": blocks], timeout: nil) { [weak self] result in
            self?.finishTurn(result, generation: generation)
        }
    }

    private func finishTurn(_ result: Result<Any, Error>, generation: Int) {
        guard busy, generation == promptGeneration else { return }
        switch result {
        case .success(let value):
            let response = value as? [String: Any] ?? [:]
            let reason = response["stopReason"] as? String ?? "end_turn"
            let cancelled = reason == "cancelled" || interruptRequested
            let usage = response["usage"] as? [String: Any]
            onEvent(.turnUsage(AgentTurnUsage(inputTokens: agentTokenCount(usage?["inputTokens"]),
                                              outputTokens: agentTokenCount(usage?["outputTokens"]),
                                              model: options.model, stopReason: reason)))
            if !cancelled, updates.holdsTurn {
                // The agent replies by itself when the work it left running finishes.
                promptSettled = true
                touchHold()
                return
            }
            updates.endTurn(interrupted: cancelled)
            switch reason {
            case "refusal": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) refused to continue this request.")))
            case "max_tokens": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) stopped at its output limit.")))
            case "max_turn_requests": onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) stopped after its most model requests in one turn.")))
            case "end_turn" where !cancelled && provider == .antigravity:
                // agy reports an upstream failure as an ordinary reply; its log says what happened.
                if let sessionID, let previous = antigravityStepBeforePrompt,
                   let failure = AntigravityTurnOutcome.detectError(sessionID: sessionID, after: previous, in: antigravityConversationsDirectory) {
                    onEvent(.item(AgentChatItem(kind: .notice, text: failure.message)))
                }
            default: break
            }
            antigravityStepBeforePrompt = nil
            completeTurn()
        case .failure(let error):
            if interruptRequested {
                updates.endTurn(interrupted: true)
                completeTurn()
            } else {
                updates.endTurn(interrupted: false, failed: true)
                if let acp = error as? AcpError, acp.isRateLimit {
                    onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: acp.resetsAt, message: "Usage limit reached")))
                }
                fail(error.localizedDescription)
            }
        }
    }

    // MARK: Work that outlives the prompt

    /// Notes progress on a held turn and checks again once the quiet spell could be over.
    private func touchHold() {
        lastProgress = Date()
        holdGeneration += 1
        let generation = holdGeneration
        let wait = updates.holdsTurn ? quietWhileWorking : quietAfterWork
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.busy, self.promptSettled, self.holdGeneration == generation else { return }
            self.endHeldTurn(interrupted: false)
        }
    }

    /// Ends a held turn: one whose prompt already answered.
    private func endHeldTurn(interrupted: Bool) {
        guard busy, promptSettled else { return }
        updates.endTurn(interrupted: interrupted)
        completeTurn()
    }

    /// The agent began work nobody prompted, such as its reply when a scheduled wake fires.
    private func beginAgentTurn() {
        busy = true
        promptSettled = true
        interruptRequested = false
        updates.beginTurn()
        onEvent(.providerTurn(reason: "\(name) continued on its own"))
        onEvent(.status(.working))
    }

    private func completeTurn() {
        busy = false
        promptSettled = false
        holdGeneration += 1
        interruptRequested = false
        applicationRunner?.cancelAll()
        cancelPermissions(reason: "The response ended")
        onEvent(.status(.idle))
    }

    /// Whether the agent steers a running turn with a new `session/prompt`, as `agy acp` 1.5.0+ does.
    private var steersWithPrompt: Bool {
        guard provider == .antigravity,
              let info = initialized?["agentInfo"] as? [String: Any],
              let rawVersion = info["version"] as? String,
              let version = AgentProviderVersion.find(in: rawVersion) else { return false }
        return !AgentProviderVersion.isOlder(version, than: "1.5.0")
    }

    /// Most ACP agents have no way to add to a running prompt, so a follow-up waits in the queue.
    /// A held turn, whose prompt already answered, takes it as its next prompt, and `agy` 1.5.0+
    /// takes a mid-turn `session/prompt` to steer the work under way.
    func steer(text: String, attachments: [StagedAgentAttachment]) async throws {
        try await perform {
            guard self.busy, self.promptSettled || self.steersWithPrompt else {
                throw AgentRuntimeError("\(self.name) can't take a message while it works. Queue it, or send it when this response ends.")
            }
            if self.promptSettled {
                self.updates.endTurn(interrupted: false)
                self.promptSettled = false
                self.holdGeneration += 1
                try self.prompt(text: text, attachments: attachments, beginTurn: true)
            } else {
                try self.prompt(text: text, attachments: attachments, beginTurn: false)
            }
        }
    }

    func interrupt() async throws {
        try await perform {
            guard self.busy, let sessionID = self.sessionID else { return }
            self.interruptRequested = true
            self.applicationRunner?.cancelAll()
            // The protocol answers pending permission requests with `cancelled` on cancel.
            self.cancelPermissions(reason: "The response was stopped")
            try self.notify("session/cancel", params: ["sessionId": sessionID])
            // No prompt is left to answer a held turn's cancel, so it ends now.
            if self.promptSettled { self.endHeldTurn(interrupted: true) }
        }
    }

    func stop() {
        queue.async { self.close() }
    }

    /// Whether the agent can load or resume its session in a fresh process.
    var canResumeSession: Bool { resumable.withLock { $0 } }

    func terminate() {
        let running: AgentProcess? = queue.sync {
            let p = self.process
            self.close()
            return p
        }
        running?.waitForExit()
    }

    // MARK: Session

    private func ensureSession(_ completion: @escaping (Result<Void, Error>) -> Void) {
        if sessionID != nil { return completion(.success(())) }
        if starting != nil { starting?.append(completion); return }
        starting = [completion]
        let finish: (Result<Void, Error>) -> Void = { result in
            let waiting = self.starting ?? []
            self.starting = nil
            for completion in waiting { completion(result) }
        }
        do {
            try startProcess()
            try request("initialize", params: [
                "protocolVersion": 1,
                "clientCapabilities": [
                    "fs": ["readTextFile": false, "writeTextFile": false],
                    "terminal": false,
                    "elicitation": ["form": [String: Any]()],
                ],
                "clientInfo": ["name": "agentkit", "title": "AgentKit", "version": AgentKitVersion.current],
            ]) { result in
                do {
                    let response = try result.get() as? [String: Any] ?? [:]
                    self.initialized = response
                    self.openSession(authenticated: false, completion: finish)
                } catch { finish(.failure(error)) }
            }
        } catch { finish(.failure(error)) }
    }

    private func startProcess() throws {
        var environment = AgentProcess.environment()
        environment.removeValue(forKey: "CLAUDECODE")
        environment.removeValue(forKey: "TAB_SESSION_ID")
        let config = launch.provider ?? .builtIn(provider)
        environment = AgentProviderLaunch.environment(config, base: environment)
        environment.merge(launch.environment) { _, host in host }
        if let path = launch.path { environment["PATH"] = [path, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
        scratch = AgentProviderLaunch.scratchDirectory(config)
        if let scratch { environment["TMPDIR"] = scratch.path }
        let arguments = AgentProviderLaunch.sessionArguments(config)
        let launch = try launchOverride ?? AgentProcess.Launch(
            executable: suppliedExecutable ?? AgentProviderLaunch.executable(config, environment: environment),
            arguments: arguments, environment: environment)
        let generation = processGeneration
        let scratch = scratch
        process = try AgentProcess(launch: launch, directory: directory, onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            AgentProviderLaunch.removeScratch(scratch)
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation else { return }
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                self.fail("\(self.name) exited (\(code)). " + (detail.isEmpty
                    ? "Check that it is installed, signed in and up to date." : String(detail.suffix(2000))))
            }
        })
    }

    /// Resumes the conversation's session when the agent can, else starts a new one.
    private func openSession(authenticated: Bool, completion: @escaping (Result<Void, Error>) -> Void) {
        let capabilities = initialized?["agentCapabilities"] as? [String: Any] ?? [:]
        let sessionCapabilities = capabilities["sessionCapabilities"] as? [String: Any] ?? [:]
        let mcpServers: [Any]
        do {
            mcpServers = try prepareApplicationMCPServers(capabilities: capabilities)
        } catch {
            return completion(.failure(error))
        }
        var params: [String: Any] = ["cwd": directory, "mcpServers": mcpServers]
        let method: String
        // Antigravity resumes without replaying.
        let prefersResume = provider == .antigravity && sessionCapabilities["resume"] != nil
        if let resumeSession {
            params["sessionId"] = resumeSession
            if capabilities["loadSession"] as? Bool == true, !prefersResume {
                method = "session/load"
            } else if sessionCapabilities["resume"] != nil {
                method = "session/resume"
            } else {
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) can't resume its earlier session, so this message starts a new one.")))
                params.removeValue(forKey: "sessionId")
                self.resumeSession = nil
                method = "session/new"
            }
        } else {
            method = "session/new"
        }
        if method == "session/new", let instructions = launch.instructions, appendsSystemPrompt {
            params["_meta"] = ["antigravity": ["systemPrompt": ["append": instructions]]]
            sentInstructions = true
        }
        do {
            try request(method, params: params) { result in
                do {
                    let response = try result.get() as? [String: Any] ?? [:]
                    let id = response["sessionId"] as? String ?? self.resumeSession
                    guard let id, !id.isEmpty else { throw AgentRuntimeError("\(self.name) did not return a session ID.") }
                    self.sessionID = id
                    self.options = AcpSessionOptions(response)
                    self.initialModel = self.options.model
                    self.initialEffort = self.options.option("thought_level")?.current
                    let specialModes = Set([self.options.planMode, self.options.fullAccessMode,
                                            self.provider == .antigravity ? self.options.autoMode : nil].compactMap { $0 })
                    self.initialMode = self.options.mode.flatMap { specialModes.contains($0) ? nil : $0 }
                        ?? self.options.modeChoices.first { !specialModes.contains($0.id) }?.id
                    self.onEvent(.providerSession(id))
                    if let model = self.options.model { self.onEvent(.resolvedModel(model)) }
                    completion(.success(()))
                } catch {
                    if !authenticated, let method = self.headlessAuthMethod(error) {
                        self.authenticate(method) { result in
                            if case .failure(let error) = result { return completion(.failure(error)) }
                            self.openSession(authenticated: true, completion: completion)
                        }
                        return
                    }
                    completion(.failure(self.explain(error)))
                }
            }
        } catch { completion(.failure(error)) }
    }

    /// Starts (or reuses) the local MCP bridge server when host application tools are configured.
    private func prepareApplicationMCPServers(capabilities: [String: Any]) throws -> [Any] {
        guard let applicationTools else { return [] }
        if let existing = applicationServer {
            return [existing.mcpServerConfiguration]
        }
        let mcpCapabilities = capabilities["mcpCapabilities"] as? [String: Any] ?? [:]
        let transport: AcpApplicationMCPServer.Transport = (provider == .antigravity || mcpCapabilities["http"] as? Bool == true)
            ? .http : .stdio
        let runner = AcpApplicationToolRunner(
            queue: queue,
            tools: applicationTools,
            processToken: String(processGeneration.uuidString.prefix(8).lowercased()),
            onEvent: onEvent,
            isActive: { [weak self] in
                guard let self else { return false }
                return !self.closed && !self.failed && self.busy && !self.interruptRequested
            },
            currentTurnID: { [weak self] in self?.updates.turnID ?? "acp-turn-0" },
            onToolActivity: { [weak self] in
                guard let self else { return }
                self.updates.breakOpenChunks()
                if self.promptSettled { self.touchHold() }
            })
        let server = try AcpApplicationMCPServer(transport: transport) { [weak self] data, reply in
            self?.queue.async { [weak self] in
                guard let self, let runner = self.applicationRunner, !self.closed, !self.failed else {
                    reply(nil)
                    return
                }
                runner.receive(data: data, reply: reply)
            }
        }
        applicationRunner = runner
        applicationServer = server
        return [server.mcpServerConfiguration]
    }

    /// Whether the agent takes host instructions as an addition to its system prompt, as
    /// Antigravity does, rather than in the first prompt.
    private var appendsSystemPrompt: Bool {
        let meta = (initialized?["agentCapabilities"] as? [String: Any])?["_meta"] as? [String: Any]
        let systemPrompt = (meta?["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any]
        return systemPrompt?["append"] as? Bool == true
    }

    /// An auth method that needs no browser or terminal. `nil` leaves the agent signed out.
    private func headlessAuthMethod(_ error: Error) -> String? {
        guard (error as? AcpError)?.isAuthRequired == true else { return nil }
        let config = launch.provider ?? .builtIn(provider)
        let environment = AgentProviderLaunch.environment(config, base: ProcessInfo.processInfo.environment)
        let hasKey = provider.spec.apiKeyVariables.contains { environment[$0]?.isEmpty == false }
        return AcpAuthentication.method(initialized?["authMethods"] as? [[String: Any]] ?? [], provider: provider, hasKey: hasKey)
    }

    private func authenticate(_ method: String, completion: @escaping (Result<Void, Error>) -> Void) {
        do {
            try request("authenticate", params: ["methodId": method], timeout: 30) { result in
                // Any failure here is a sign-in the agent couldn't make by itself.
                completion(result.map { _ in () }.mapError { self.explain(AcpError(code: -32000, message: $0.localizedDescription)) })
            }
        } catch { completion(.failure(error)) }
    }

    /// An auth failure says how to sign in; others say what the agent said.
    private func explain(_ error: Error) -> Error {
        guard (error as? AcpError)?.isAuthRequired == true else { return error }
        let config = launch.provider ?? .builtIn(provider)
        return AgentRuntimeError("\(name) isn't signed in. \(AgentProviderStore.signInMessage(config)) (\(error.localizedDescription))")
    }

    // MARK: Model, effort and mode

    /// Sets the model, reasoning level and mode the next prompt runs with, one request at a time.
    private func select(model: String?, effort: AgentReasoningEffort?, completion: @escaping (Result<Void, Error>) -> Void) {
        var steps: [(@escaping (Result<Void, Error>) -> Void) throws -> Void] = []
        let targetModel = model ?? initialModel
        if let targetModel, targetModel != options.model {
            if let option = options.option("model") {
                steps.append { done in try self.setOption(option.id, value: targetModel, done) }
            } else if !options.models.isEmpty, let sessionID {
                steps.append { done in
                    try self.request("session/set_model", params: ["sessionId": sessionID, "modelId": targetModel]) { result in
                        if case .success = result { self.options.currentModel = targetModel }
                        done(result.map { _ in () })
                    }
                }
            } else if model != nil, !noticedModel {
                noticedModel = true
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) doesn't let the host choose its model, so it uses the one it is set up with.")))
            }
        }
        if let option = options.option("thought_level") {
            let target = effort?.rawValue ?? initialEffort
            if let target, target != option.current, option.choices.contains(where: { $0.id == target }) {
                steps.append { done in try self.setOption(option.id, value: target, done) }
            }
        }
        let mode: String?
        if applicationOnly {
            mode = initialMode
        } else if planMode {
            guard let plan = options.planMode else {
                return completion(.failure(AgentRuntimeError("\(name) has no plan mode. Turn Plan off to send.")))
            }
            mode = plan
        } else if accessMode == .fullAccess, let full = options.fullAccessMode {
            mode = full
        } else if provider == .antigravity, accessMode == .standard, let auto = options.autoMode {
            mode = auto
        } else {
            mode = initialMode
        }
        if let mode, mode != options.mode {
            if let option = options.option("mode") {
                steps.append { done in try self.setOption(option.id, value: mode, done) }
            } else if !options.modes.isEmpty, let sessionID {
                steps.append { done in
                    try self.request("session/set_mode", params: ["sessionId": sessionID, "modeId": mode]) { result in
                        if case .success = result { self.options.currentMode = mode }
                        done(result.map { _ in () })
                    }
                }
            }
        }
        func next(_ index: Int) {
            guard index < steps.count else {
                if let model = options.model { onEvent(.resolvedModel(model)) }
                return completion(.success(()))
            }
            do {
                let step = steps[index]
                try step { result in
                    if case .failure(let error) = result { return completion(.failure(error)) }
                    next(index + 1)
                }
            } catch { completion(.failure(error)) }
        }
        next(0)
    }

    private func setOption(_ id: String, value: String, _ done: @escaping (Result<Void, Error>) -> Void) throws {
        guard let sessionID else { throw AgentRuntimeError("\(name) has no session.") }
        try request("session/set_config_option", params: ["sessionId": sessionID, "configId": id, "value": value]) { result in
            switch result {
            case .success(let response):
                if let response = response as? [String: Any], response["configOptions"] != nil {
                    self.options.update(response)
                } else if let index = self.options.configOptions.firstIndex(where: { $0.id == id }) {
                    self.options.configOptions[index].current = value
                }
                done(.success(()))
            case .failure(let error):
                done(.failure(error))
            }
        }
    }

    func setPlan(_ enabled: Bool) async throws {
        try await perform { self.planMode = enabled }
    }

    func setAccess(_ mode: AgentAccessMode) async throws {
        try await perform {
            self.accessMode = mode
            for id in self.permissions.keys.sorted() {
                guard let permission = self.permissions[id], self.allowsAutomatically(permission.toolKind),
                      let choice = permission.request.decisions.first(where: { $0.kind == .allowOnce })
                        ?? permission.request.decisions.first(where: { $0.kind == .allowSession }) else { continue }
                try self.resolve(id, decision: choice.id, automatic: true)
            }
        }
    }

    // MARK: Permissions

    private func allowsAutomatically(_ toolKind: String?) -> Bool {
        switch accessMode {
        case .fullAccess: return true
        case .ask: return false
        case .standard:
            if provider == .antigravity, let auto = options.autoMode, options.mode == auto {
                // Antigravity's native Auto mode already reviewed what it escalates; the user decides.
                return false
            }
            return ["read", "search", "fetch", "think"].contains(toolKind ?? "")
        }
    }

    /// The warning an agent attaches to an always-allow choice, such as Antigravity's
    /// `agy.security.warning`, so the choice says what it gives away.
    private static func securityWarning(_ option: [String: Any]) -> String? {
        guard let meta = option["_meta"] as? [String: Any],
              let warning = meta["agy.security.warning"] as? [String: Any] else { return nil }
        let message = (warning["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (warning["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text = (message?.isEmpty == false ? message : title), !text.isEmpty else { return nil }
        return text.count > 512 ? String(text.prefix(509)) + "..." : text
    }

    private func presentPermission(wireID: Any, params: [String: Any]) throws {
        let key = "acp-permission:" + agentRuntimeID(wireID)
        let tool = params["toolCall"] as? [String: Any] ?? [:]
        if applicationTools != nil {
            let options = params["options"] as? [[String: Any]] ?? []
            if AcpApplicationToolNaming.match(tool: tool, registeredNames: applicationToolNames) != nil {
                if let allowID = options.first(where: { $0["kind"] as? String == "allow_once" })?["optionId"] as? String
                    ?? options.first(where: { $0["kind"] as? String == "allow_always" })?["optionId"] as? String {
                    try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "selected", "optionId": allowID]]])
                    return
                }
            } else if applicationOnly {
                if let rejectID = options.first(where: { $0["kind"] as? String == "reject_once" })?["optionId"] as? String
                    ?? options.first(where: { $0["kind"] as? String == "reject_always" })?["optionId"] as? String {
                    try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "selected", "optionId": rejectID]]])
                } else {
                    try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "cancelled"]]])
                }
                return
            }
        }
        let title = (tool["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Tool approval"
        let toolKind = tool["kind"] as? String
        var requested: [String] = ["Tool: " + title]
        if let raw = tool["rawInput"] as? [String: Any] {
            if let command = raw["command"] as? String { requested.append("Command: " + command) }
            if let path = (raw["path"] ?? raw["file_path"] ?? raw["filePath"]) as? String { requested.append("Path: " + path) }
            if let url = raw["url"] as? String { requested.append("URL: " + url) }
        }
        for location in (tool["locations"] as? [[String: Any]] ?? []).prefix(8) {
            if let path = location["path"] as? String, !requested.contains("Path: " + path) {
                requested.append("Path: " + path)
            }
        }
        var decisions: [AgentApprovalDecision] = []
        for option in params["options"] as? [[String: Any]] ?? [] {
            guard let id = option["optionId"] as? String, !id.isEmpty, decisions.count < 8,
                  !decisions.contains(where: { $0.id == id }) else { continue }
            let label = (option["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            switch option["kind"] as? String {
            case "allow_once":
                decisions.append(.init(id: id, kind: .allowOnce, label: label ?? "Allow once", consequence: "\(name) runs this tool this time."))
            case "allow_always":
                let base = "\(name) runs matching tools without asking again."
                decisions.append(.init(id: id, kind: .allowSession, label: label ?? "Always allow",
                                       consequence: Self.securityWarning(option).map { "\(base) Warning: \($0)" } ?? base))
            case "reject_once":
                decisions.append(.init(id: id, kind: .decline, label: label ?? "Decline", consequence: "\(name) skips this tool and carries on."))
            case "reject_always":
                decisions.append(.init(id: id, kind: .decline, label: label ?? "Always decline",
                                       consequence: "\(name) skips matching tools without asking again."))
            default:
                continue
            }
        }
        guard !decisions.isEmpty else {
            try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            onEvent(.item(AgentChatItem(kind: .notice, text: "\(name) asked to run \(title) without offering a choice AgentKit can send, so it was declined.")))
            return
        }
        let request = AgentApprovalRequest(method: "session/request_permission",
                                           providerRequestID: agentProviderRequestValue(wireID),
                                           summary: title == "Tool approval" ? nil : title,
                                           requested: requested,
                                           decisions: decisions,
                                           origin: AgentRequestOrigin(threadID: sessionID))
        let row = AgentChatItem(id: key, kind: .approval, text: title, detail: agentRuntimeJSON(tool["rawInput"]), isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: toolKind == "execute" ? "command"
                                                   : ["edit", "delete", "move"].contains(toolKind ?? "") ? "file-change" : "tool"),
                                interaction: request)
        permissions[key] = Permission(wireID: wireID, toolKind: toolKind, row: row, request: request)
        if allowsAutomatically(toolKind),
           let choice = request.decisions.first(where: { $0.kind == .allowOnce })
            ?? request.decisions.first(where: { $0.kind == .allowSession }) {
            try resolve(key, decision: choice.id, automatic: true)
            return
        }
        onEvent(.item(row))
        onEvent(.status(.waiting))
    }

    func approve(request: String, allow: Bool) async throws {
        try await approve(request: request, allow: allow, always: false, reason: nil)
    }

    func approve(request id: String, allow: Bool, always: Bool, reason: String?) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.permissions[id] == nil { return }
            guard let permission = self.permissions[id] else { throw AgentRuntimeError("Approval is no longer pending.") }
            guard reason == nil else { throw AgentRuntimeError("\(self.name) can't take a reason with a denial.") }
            let request = permission.request
            let choice = allow
                ? (always ? request.decisions.first(where: { $0.kind == .allowSession }) ?? request.decisions.first(where: { $0.kind == .allowAlways })
                          : request.decisions.first(where: { $0.kind == .allowOnce }))
                : request.decisions.first(where: { $0.kind == .decline })
            guard let choice else {
                throw AgentRuntimeError(allow && always ? "This request can only be allowed once." : "\(self.name) didn't offer that choice.")
            }
            try self.resolve(id, decision: choice.id)
        }
    }

    func answer(request id: String, answers: [String: [String]], cancelled: Bool) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.elicitations[id] == nil { return }
            guard self.elicitations[id] != nil else { throw AgentRuntimeError("This question is no longer pending.") }
            try self.resolveElicitation(id, decision: cancelled ? "cancel" : "accept", answers: cancelled ? nil : answers)
        }
    }

    func decide(request id: String, decision: String, answers: [String: [String]]?) async throws {
        try await perform {
            if self.settledRequests.contains(id), self.permissions[id] == nil, self.elicitations[id] == nil { return }
            if self.elicitations[id] != nil {
                try self.resolveElicitation(id, decision: decision, answers: answers)
                return
            }
            guard self.permissions[id]?.request.decision(decision) != nil else {
                throw AgentRuntimeError(self.permissions[id] == nil ? "This request is no longer pending." : "That option isn't offered for this request.")
            }
            try self.resolve(id, decision: decision)
        }
    }

    func setAlwaysAllowed(_ tools: Set<String>) async throws {}

    /// An ACP `session/elicitation`, such as Antigravity's questions or an MCP server's form:
    /// flat fields become the native question card, an empty form an approval, and anything
    /// else is dismissed with a notice.
    private func presentElicitation(wireID: Any, params: [String: Any]) throws {
        let key = "acp-elicitation:" + agentRuntimeID(wireID)
        let server = (params["serverName"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let asker = server ?? name
        let message = (params["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(asker) asks for input"
        let parsed: Result<(AgentQuestionnaire?, [String: [String: Any]]), AgentRuntimeError>
        if (params["mode"] as? String ?? "form") == "form", let schema = params["requestedSchema"] as? [String: Any] {
            parsed = AgentRuntime.elicitationForm(schema)
        } else {
            parsed = .failure(AgentRuntimeError("its \(params["mode"] as? String ?? "unknown") mode isn't supported"))
        }
        guard case .success(let (form, fields)) = parsed else {
            if case .failure(let reason) = parsed {
                onEvent(.item(AgentChatItem(kind: .notice, text: "\(asker) asked for input AgentKit can't show (\(reason.message)), so it was dismissed.")))
            }
            try write(["jsonrpc": "2.0", "id": wireID, "result": ["action": "cancel"]])
            return
        }
        guard elicitations.count < 12 else { throw AgentRuntimeError("Too many pending question forms.") }
        let decisions: [AgentApprovalDecision] = [
            .init(id: "accept", kind: form == nil ? .allowOnce : .submit, label: form == nil ? "Allow" : "Submit answers",
                  consequence: form == nil ? "Tells \(asker) to go ahead." : "Sends your answers to \(asker)."),
            .init(id: "decline", kind: .decline, label: "Decline", consequence: "Tells \(asker) you declined."),
            .init(id: "cancel", kind: .cancel, label: "Cancel", consequence: "Dismisses the request without an answer.")]
        let request = AgentApprovalRequest(method: "session/elicitation", providerRequestID: agentProviderRequestValue(wireID),
                                           summary: message, scope: server.map { "MCP server " + $0 }, decisions: decisions,
                                           origin: AgentRequestOrigin(threadID: sessionID))
        let row = AgentChatItem(id: key, kind: .approval, text: message, isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: "elicitation"),
                                questionnaire: form, interaction: request)
        elicitations[key] = Elicitation(wireID: wireID, row: row, form: form, fields: fields)
        onEvent(.item(row))
        onEvent(.status(.waiting))
    }

    private func resolveElicitation(_ id: String, decision: String, answers: [String: [String]]?) throws {
        guard let elicitation = elicitations[id], let choice = elicitation.row.interaction?.decision(decision) else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        var result: [String: Any] = ["action": decision]
        var summary: String?
        if decision == "accept", let form = elicitation.form {
            let submitted = answers ?? [:]
            do { try form.validate(answers: submitted, cancelled: false) } catch {
                throw AgentRuntimeError("Answer each required question first.")
            }
            var content: [String: Any] = [:]
            for question in form.questions {
                guard let values = submitted[question.id], !values.isEmpty, let field = elicitation.fields[question.id] else { continue }
                content[question.id] = try AgentRuntime.typed(values, field: field, title: question.title)
            }
            result["content"] = content
            summary = form.questions.map { $0.title + ": " + (submitted[$0.id] ?? []).joined(separator: ", ") }.joined(separator: "\n")
        }
        elicitations.removeValue(forKey: id)
        try write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": result])
        var row = elicitation.row
        row.text = choice.kind == .cancel ? "Cancelled" : AgentRuntime.recorded(choice)
        row.detail = summary
        row.isComplete = true
        row.interaction?.chosen = choice.id
        row.interaction?.outcome = .decided
        if settledRequests.count > 512 { settledRequests.removeAll() }
        settledRequests.insert(row.id)
        onEvent(.item(row))
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    private func resolve(_ id: String, decision: String, automatic: Bool = false) throws {
        guard let permission = permissions.removeValue(forKey: id), let choice = permission.request.decision(decision) else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        try write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "selected", "optionId": decision]]])
        let text = automatic ? "Automatically approved" : AgentRuntime.recorded(choice)
        settle(permission, text: text, chosen: choice.id, outcome: automatic ? .automatic : .decided)
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// Answers every pending request `cancelled`, as the protocol asks when a turn ends or stops.
    private func cancelPermissions(reason: String) {
        for id in permissions.keys.sorted() {
            guard let permission = permissions.removeValue(forKey: id) else { continue }
            try? write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            settle(permission, text: "No longer pending", chosen: nil, outcome: .ended)
        }
        for id in elicitations.keys.sorted() {
            guard let elicitation = elicitations.removeValue(forKey: id) else { continue }
            try? write(["jsonrpc": "2.0", "id": elicitation.wireID, "result": ["action": "cancel"]])
            var row = elicitation.row
            row.text = "No longer pending"
            row.isComplete = true
            row.interaction?.outcome = .ended
            if settledRequests.count > 512 { settledRequests.removeAll() }
            settledRequests.insert(row.id)
            onEvent(.item(row))
        }
    }

    private func settle(_ permission: Permission, text: String, chosen: String?, outcome: AgentApprovalRequest.Outcome) {
        var row = permission.row
        row.text = text
        row.isComplete = true
        row.interaction?.chosen = chosen
        row.interaction?.outcome = outcome
        if settledRequests.count > 512 { settledRequests.removeAll() }
        settledRequests.insert(row.id)
        onEvent(.item(row))
    }

    // MARK: Protocol

    private func receive(_ data: Data) {
        guard !closed, !failed else { return }
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            // Some agents log to stdout before they start; only JSON is protocol. A sign-in link
            // means the agent wants a browser sign-in, which belongs in its own terminal.
            if AcpAuthentication.asksForBrowser(data) {
                let config = launch.provider ?? .builtIn(provider)
                fail("\(name) isn't signed in. \(AgentProviderStore.signInMessage(config))")
            }
            return
        }
        let method = message["method"] as? String
        if method == nil, let wireID = message["id"] {
            guard let completion = pending.removeValue(forKey: agentRuntimeID(wireID)) else { return }
            if let error = message["error"] as? [String: Any] {
                completion(.failure(AcpError(error)))
            } else {
                completion(.success(message["result"] ?? NSNull()))
            }
            return
        }
        guard let method else { return }
        let params = message["params"] as? [String: Any] ?? [:]
        if let wireID = message["id"] {
            do {
                switch method {
                case "session/request_permission":
                    try presentPermission(wireID: wireID, params: params)
                case "session/elicitation":
                    try presentElicitation(wireID: wireID, params: params)
                default:
                    try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32601, "message": "AgentKit does not support \(method)."]])
                }
            } catch { fail("Couldn't answer \(name): \(error.localizedDescription)") }
            return
        }
        guard method == "session/update", let update = params["update"] as? [String: Any] else { return }
        if let id = params["sessionId"] as? String, let sessionID, id != sessionID { return }
        // A session being loaded replays its history, which the transcript already holds.
        guard sessionID != nil else { return }
        switch update["sessionUpdate"] as? String {
        case "available_commands_update", "usage_update":
            updates.receive(update)
        case "current_mode_update":
            options.currentMode = update["currentModeId"] as? String ?? options.currentMode
            agentChangedMode()
        case "config_option_update":
            let before = options.model
            options.update(["configOptions": update["configOptions"] ?? []])
            if let model = options.model, model != before { onEvent(.resolvedModel(model)) }
            agentChangedMode()
        default:
            let kind = update["sessionUpdate"] as? String ?? ""
            if !busy {
                guard ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"].contains(kind) else { return }
                beginAgentTurn()
            }
            updates.receive(update)
            if promptSettled { touchHold() }
        }
    }

    /// The agent left plan mode by itself, as when the user approves its plan.
    private func agentChangedMode() {
        guard let plan = options.planMode, let mode = options.mode else { return }
        let inPlan = mode == plan
        guard inPlan != planMode else { return }
        planMode = inPlan
        onEvent(.planMode(inPlan))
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

    private func notify(_ method: String, params: [String: Any]) throws {
        try write(["jsonrpc": "2.0", "method": method, "params": params])
    }

    /// Sends a request; `timeout` nil waits as long as it takes, as a prompt does.
    private func request(_ method: String, params: [String: Any], timeout: TimeInterval? = 0,
                         completion: @escaping (Result<Any, Error>) -> Void) throws {
        sequence += 1
        let id = String(sequence)
        try write(["jsonrpc": "2.0", "id": sequence, "method": method, "params": params])
        pending[id] = completion
        guard let wait = timeout.map({ $0 == 0 ? requestTimeout : $0 }) else { return }
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, let completion = self.pending.removeValue(forKey: id) else { return }
            completion(.failure(AgentRuntimeError("\(self.name) timed out responding to \(method). Check that it is signed in and up to date.")))
        }
    }

    private func resolvePending(_ error: Error) {
        let completions = Array(pending.values)
        pending.removeAll()
        for completion in completions { completion(.failure(error)) }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        applicationRunner?.cancelAll(stop: true)
        applicationRunner = nil
        applicationServer?.stop()
        applicationServer = nil
        cancelPermissions(reason: "The agent stopped")
        process?.stop()
        resolvePending(AgentRuntimeError("Agent stopped."))
        onEvent(.status(.closed))
    }

    private func fail(_ message: String) {
        guard !failed, !closed else { return }
        applicationRunner?.cancelAll(stop: true)
        applicationRunner = nil
        applicationServer?.stop()
        applicationServer = nil
        cancelPermissions(reason: "The agent stopped")
        failed = true
        busy = false
        process?.stop()
        onEvent(.failure(message))
        onEvent(.status(.failed))
        resolvePending(AgentRuntimeError(message))
    }

    deinit {
        applicationServer?.stop()
        process?.stop()
        AgentProviderLaunch.removeScratch(scratch, after: 5)
    }
}

/// A JSON-RPC error an ACP agent answered with.
struct AcpError: LocalizedError {
    var code: Int
    var message: String
    /// The agent stopped at a rate or usage limit, which `resetsAt` may say when ends.
    var isRateLimit: Bool
    var resetsAt: Date?

    init(code: Int, message: String, isRateLimit: Bool = false, resetsAt: Date? = nil) {
        self.code = code
        self.message = message
        self.isRateLimit = isRateLimit
        self.resetsAt = resetsAt
    }

    init(_ error: [String: Any], now: Date = Date()) {
        code = (error["code"] as? NSNumber)?.intValue ?? 0
        let details = error["data"] as? [String: Any]
        let data = details?["details"] as? String ?? error["data"] as? String
        message = [error["message"] as? String ?? "The agent reported an error.", data].compactMap { $0 }.joined(separator: ": ")
        let status = (details?["status"] as? String ?? error["status"] as? String ?? "").uppercased()
        let lower = message.lowercased()
        isRateLimit = code == 429 || status == "RESOURCE_EXHAUSTED"
            || ["rate limit", "rate_limit", "quota_exhausted", "resource_exhausted", "usage limit", "too many requests"].contains { lower.contains($0) }
        resetsAt = Self.reset(in: details, now: now) ?? Self.reset(in: error, now: now)
    }

    /// When the limit resets: a timestamp in seconds or milliseconds, an ISO 8601 date, or
    /// seconds to wait.
    private static func reset(in values: [String: Any]?, now: Date) -> Date? {
        guard let values else { return nil }
        for key in ["resetsAt", "resetAt", "resets_at", "reset_at"] {
            if let number = values[key] as? NSNumber {
                let seconds = number.doubleValue
                if seconds > 1_000_000_000_000 { return Date(timeIntervalSince1970: seconds / 1000) }
                if seconds > 1_000_000_000 { return Date(timeIntervalSince1970: seconds) }
            }
            if let text = values[key] as? String {
                let iso = ISO8601DateFormatter()
                iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = iso.date(from: text) { return date }
                iso.formatOptions = [.withInternetDateTime]
                if let date = iso.date(from: text) { return date }
            }
        }
        for key in ["retryAfter", "retry_after", "retryAfterSeconds", "retry_after_seconds"] {
            if let number = values[key] as? NSNumber, number.doubleValue > 0 { return now.addingTimeInterval(number.doubleValue) }
        }
        return nil
    }

    /// ACP's `auth_required`, -32000, which Gemini CLI also sends when a session can't sign in.
    var isAuthRequired: Bool { code == -32000 }

    var errorDescription: String? { message }
}

/// How AgentKit signs an ACP agent in without a browser or a terminal.
enum AcpAuthentication {
    /// An API key method when the provider's variables hold a key; for Antigravity, its Google
    /// sign-in, which reuses the account `agy` keeps in the keychain. Nil leaves it signed out.
    static func method(_ methods: [[String: Any]], provider: AgentChatProvider, hasKey: Bool) -> String? {
        let ids = methods.compactMap { $0["id"] as? String }
        if hasKey, let key = ids.first(where: { $0.lowercased().contains("api-key") || $0.lowercased().contains("api_key") }) {
            return key
        }
        if provider == .antigravity, ids.contains("oauth-personal") { return "oauth-personal" }
        return nil
    }

    /// Whether a line the agent printed asks the user to open a Google sign-in page.
    static func asksForBrowser(_ line: Data) -> Bool {
        let text = String(decoding: line.prefix(4096), as: UTF8.self)
        return text.contains("https://accounts.google.com/") || text.hasPrefix("Open the following link to authenticate")
    }
}
