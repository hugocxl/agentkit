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
            let resumes = capabilities["loadSession"] as? Bool == true || Self.advertises(sessions["resume"])
            resumable.withLock { $0 = resumes }
        }
    }

    /// The protocol version AgentKit speaks.
    static let protocolVersion = 1

    /// What AgentKit tells an agent it handles in `initialize`: form elicitations, live
    /// notices, compaction entities and identified plans. It reads and writes no files and
    /// runs no terminals for the agent, which works in its own folder.
    static func clientCapabilities() -> [String: Any] {
        [
            "fs": ["readTextFile": false, "writeTextFile": false],
            "terminal": false,
            "elicitation": ["form": [String: Any]()],
            "session": ["notices": [String: Any](), "compaction": [String: Any]()],
            "plan": [String: Any](),
        ]
    }

    /// What every AgentKit `initialize` sends an agent, a conversation's and a model
    /// discovery's alike: the protocol version, the client capabilities and who it is.
    static func initializeParams() -> [String: Any] {
        ["protocolVersion": protocolVersion, "clientCapabilities": clientCapabilities(),
         "clientInfo": ["name": "agentkit", "title": "AgentKit", "version": AgentKitVersion.current]]
    }

    /// Whether an agent advertises a capability: an object, as the protocol sends, or `true`.
    /// Omitted and `null` both mean it doesn't.
    static func advertises(_ value: Any?) -> Bool {
        value is [String: Any] || (value as? Bool) == true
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
    /// Whether the prompt under way runs in the agent's own unprompted mode, which a policy
    /// set during it can't reach until the next prompt.
    private var promptAsksNothing = false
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
    /// When the user last stopped a turn. Updates that trail a stopped prompt's answer are
    /// what it left behind, not new work, for `cancelGrace`.
    private var cancelledAt: Date?
    var cancelGrace: TimeInterval = 3
    /// Counts sends, so a send the user stopped while the session opened doesn't prompt once it opens.
    private var sendAttempt = 0
    /// The send waiting for its session to open and its prompt to go out.
    private var opening: CheckedContinuation<Void, Error>?
    /// When the agent last said anything: a response, a request or an update.
    private var lastHeard = Date()
    private var watchGeneration = 0
    /// How long a prompt may go without a word from the agent before the conversation says
    /// so, and before AgentKit takes it for stuck and stops it: while nothing runs, and while
    /// a tool the agent reported runs. A question waiting on the user pauses the count, and
    /// any word from the agent restarts it, so a long turn that keeps working is never cut short.
    var stallLimits = AgentStallLimits()
    /// The silence the stall notice was last shown for, by when it began, so it shows once per silence.
    private var noticedSilence: Date?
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
        /// Whether it edits a protected path, which only the person may allow.
        var protectedEdit = false
        /// The shell command it runs, for a command, which AgentKit's own grants may cover.
        var command: String?
        /// What its “always allow”, offered while the host has a policy, has AgentKit keep in
        /// place of the agent; see `heldGrant(for:options:policy:)`.
        var heldGrant: AgentApprovalGrant?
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
    /// Command grants AgentKit keeps in place of the agent's “always allow”.
    private var approvalGrants: [AgentApprovalGrant] = []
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
        queue.sync {
            self.launch = launch
            if let limits = launch.stallLimits { self.stallLimits = limits }
        }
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
                self.cancelledAt = nil
                self.sendAttempt += 1
                let attempt = self.sendAttempt
                self.opening = continuation
                self.onEvent(.status(.working))
                // Each step goes on only while this send still owns the turn: a stop while
                // the session opens ends the turn at once, and the session opens unprompted.
                let take = { () -> CheckedContinuation<Void, Error>? in
                    guard attempt == self.sendAttempt, let continuation = self.opening else { return nil }
                    self.opening = nil
                    return continuation
                }
                self.ensureSession { result in
                    guard attempt == self.sendAttempt, self.opening != nil else { return }
                    do {
                        try result.get()
                        self.select(model: model, effort: reasoningEffort) { result in
                            guard let continuation = take() else { return }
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
                        guard let continuation = take() else { return }
                        self.fail(error)
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func prompt(text: String, attachments: [StagedAgentAttachment], beginTurn: Bool = true) throws {
        guard sessionID != nil else { throw AgentRuntimeError("\(name) has no session.") }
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
        // An agent without a system prompt for the host takes its instructions in a new
        // session's first prompt.
        if !sentInstructions, resumeSession == nil, let instructions = launch.instructions {
            blocks.append(["type": "text", "text": "<system-reminder>\n\(instructions)\n</system-reminder>"])
        }
        sentInstructions = true
        blocks.append(["type": "text", "text": AgentAttachments.prompt(text: text, attachments: paths)])
        blocks += content
        if beginTurn { promptRetries = 0 }
        lastPrompt = blocks
        try send(prompt: blocks, beginTurn: beginTurn)
    }

    /// Sends `blocks` as the session's next prompt, which ends the turn when it answers.
    private func send(prompt blocks: [[String: Any]], beginTurn: Bool) throws {
        guard let sessionID else { throw AgentRuntimeError("\(name) has no session.") }
        promptProgressed = false
        if beginTurn { updates.beginTurn() }
        if provider == .antigravity {
            antigravityStepBeforePrompt = AntigravityTurnOutcome.lastStepIndex(sessionID: sessionID, in: antigravityConversationsDirectory)
        }
        promptGeneration += 1
        let generation = promptGeneration
        let requestID = try request("session/prompt", params: ["sessionId": sessionID, "prompt": blocks], timeout: nil) { [weak self] result in
            self?.finishTurn(result, generation: generation)
        }
        lastHeard = Date()
        watch(prompt: requestID, generation: generation)
    }

    // MARK: Stalls

    /// Checks, once the agent could have gone quiet too long, that the prompt still hears from
    /// it: past the notice limit the conversation says so, once per silence, and past the stop
    /// limit, when there is one, the agent is stopped.
    private func watch(prompt requestID: String, generation: Int) {
        watchGeneration += 1
        let watch = watchGeneration
        let wait = max(0.01, nextStallCheck(silent: Date().timeIntervalSince(lastHeard)))
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.watchGeneration == watch, generation == self.promptGeneration,
                  self.busy, !self.promptSettled, !self.closed, !self.failed,
                  self.pending[requestID] != nil else { return }
            // A question for the user waits on the user, not the agent.
            if !self.permissions.isEmpty || !self.elicitations.isEmpty { self.lastHeard = Date() }
            let silent = Date().timeIntervalSince(self.lastHeard)
            let (notice, stop) = self.stallLimit
            if let stop, silent >= stop { return self.stalled(prompt: requestID, after: stop) }
            if silent >= notice, self.noticedSilence != self.lastHeard {
                self.noticedSilence = self.lastHeard
                self.onEvent(.item(AgentChatItem(kind: .notice, text: Self.silenceNotice(name: self.name, after: notice))))
            }
            self.watch(prompt: requestID, generation: generation)
        }
    }

    /// How long the agent may be quiet now before the notice, and before it is stopped:
    /// longer while a tool it reported, or a host tool, runs.
    private var stallLimit: (notice: TimeInterval, stop: TimeInterval?) {
        updates.runsTools || applicationRunner?.runsCalls == true
            ? (stallLimits.noticeAfterWhileToolsRun, stallLimits.stopAfterWhileToolsRun)
            : (stallLimits.noticeAfter, stallLimits.stopAfter)
    }

    /// How long after `silent` seconds of silence the watch should look again: at the next
    /// limit this silence hasn't reached, or a notice's length later when it reached them all.
    private func nextStallCheck(silent: TimeInterval) -> TimeInterval {
        let (notice, stop) = stallLimit
        let ahead = [notice, stop].compactMap { $0 }.filter { $0 > silent }.min()
        return (ahead ?? silent + notice) - silent
    }

    /// What the conversation says when the agent has said nothing for `limit` seconds.
    static func silenceNotice(name: String, after limit: TimeInterval) -> String {
        "\(name) hasn't responded for \(duration(limit)). It may still be working; press Stop to end this response."
    }

    /// `seconds` as words: "a minute", "10 minutes", "2 hours".
    static func duration(_ seconds: TimeInterval) -> String {
        if seconds >= 2 * 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "\(Int(seconds / 3600)) hours" }
        if seconds >= 3600, seconds.truncatingRemainder(dividingBy: 3600) == 0 { return "an hour" }
        let minutes = max(1, Int((seconds / 60).rounded()))
        return minutes == 1 ? "a minute" : "\(minutes) minutes"
    }

    /// The agent said nothing for too long while a prompt waited on it: it is stopped, so the
    /// conversation isn't left working forever, and the next message starts it again.
    private func stalled(prompt requestID: String, after limit: TimeInterval) {
        AgentLog.logger.error("acp_prompt_stalled provider=\(self.name, privacy: .public) seconds=\(Int(limit), privacy: .public)")
        if let sessionID { try? notify("session/cancel", params: ["sessionId": sessionID]) }
        pending.removeValue(forKey: requestID)
        updates.endTurn(interrupted: false, failed: true)
        fail(AgentTurnFailure(kind: .processCrashed,
                              message: "\(name) stopped responding: nothing came from it for \(Self.duration(limit)), "
                                + "so AgentKit stopped it. Send your message again to start it afresh.",
                              recovery: .retry, code: "stalled"))
    }

    private func finishTurn(_ result: Result<Any, Error>, generation: Int) {
        guard busy, generation == promptGeneration else { return }
        switch result {
        case .success(let value):
            let response = value as? [String: Any] ?? [:]
            let reason = response["stopReason"] as? String ?? "end_turn"
            let cancelled = reason == "cancelled" || interruptRequested
            if cancelled { cancelledAt = Date() }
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
                cancelledAt = Date()
                updates.endTurn(interrupted: true)
                completeTurn()
            } else if let acp = error as? AcpError, !acp.isRateLimit, !acp.isAuthRequired {
                // The agent answered the prompt with an error: the turn failed, not the agent,
                // so it stays running for the next message. A rate limit or a lost sign-in
                // still ends it, as the conversation's recovery for those relaunches it.
                let failure = AgentFailureClassifier.acp(acp, provider: name)
                if retryPrompt(after: failure) { return }
                updates.endTurn(interrupted: false, failed: true)
                antigravityStepBeforePrompt = nil
                // Recorded as the turn's failure, so the conversation shows the turn failed.
                onEvent(.turnFailed(failure))
                completeTurn()
            } else {
                updates.endTurn(interrupted: false, failed: true)
                if let acp = error as? AcpError, acp.isRateLimit {
                    onEvent(.activity(AgentChatActivity(kind: .rateLimited, resumesAt: acp.resetsAt, message: "Usage limit reached")))
                }
                fail(error)
            }
        }
    }

    // MARK: Retrying a prompt

    /// The waits before each automatic retry of a prompt a passing failure ended; tests shorten them.
    var promptRetryDelays: [TimeInterval] = [2, 6]
    /// What the turn's latest prompt sent, instructions included, to send again.
    private var lastPrompt: [[String: Any]]?
    /// The agent wrote or ran something for the turn's prompt, so sending it again could repeat it.
    private var promptProgressed = false
    private var promptRetries = 0
    /// A retry is waiting for its moment, with no prompt out.
    private var retryingPrompt = false

    /// Sends the turn's prompt again, after a pause, when the agent answered it with an
    /// overloaded or network error before it wrote or ran anything, so nothing it did is
    /// repeated; at most `promptRetryDelays.count` times a turn. Says whether it will.
    private func retryPrompt(after failure: AgentTurnFailure) -> Bool {
        guard [.overloaded, .network].contains(failure.kind), !promptProgressed, !promptSettled,
              let last = lastPrompt, promptRetries < promptRetryDelays.count else { return false }
        let delay = promptRetryDelays[promptRetries]
        promptRetries += 1
        retryingPrompt = true
        AgentLog.logger.info("acp_prompt_retry provider=\(self.name, privacy: .public) attempt=\(self.promptRetries, privacy: .public)")
        onEvent(.activity(AgentChatActivity(kind: .retrying, attempt: promptRetries, resumesAt: Date().addingTimeInterval(delay),
                                            message: failure.message, maxAttempts: promptRetryDelays.count)))
        let generation = promptGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.retryingPrompt, self.busy, self.promptGeneration == generation,
                  !self.closed, !self.failed else { return }
            self.retryingPrompt = false
            self.onEvent(.activity(nil))
            do { try self.send(prompt: last, beginTurn: false) }
            catch { self.fail(error) }
        }
        return true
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
        if interrupted { cancelledAt = Date() }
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
        retryingPrompt = false
        holdGeneration += 1
        watchGeneration += 1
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
            if let opening = self.opening {
                // The session is still opening, or the prompt's options are being set: the turn
                // ends now, and the session opens without the prompt.
                self.opening = nil
                self.sendAttempt += 1
                self.cancelledAt = Date()
                self.completeTurn()
                opening.resume()
                return
            }
            if self.retryingPrompt {
                // No prompt is out while a retry waits: the turn ends now, unsent.
                self.retryingPrompt = false
                self.cancelledAt = Date()
                self.onEvent(.activity(nil))
                self.updates.endTurn(interrupted: true)
                self.completeTurn()
                return
            }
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

    var runsOtherProcesses: Bool {
        let leader: Int32? = queue.sync { process.flatMap { $0.isRunning ? $0.processIdentifier : nil } }
        return leader.map(AgentProcessGroup.hasOtherMembers(leader:)) ?? false
    }

    func terminate() {
        let (running, closing): (AgentProcess?, Bool) = queue.sync { (self.process, self.close(promptly: true)) }
        if let running, closing {
            // A short, bounded wait for an agent closing its session to exit by itself.
            let deadline = Date().addingTimeInterval(sessionCloseGrace)
            while running.isRunning, Date() < deadline { usleep(10_000) }
            running.stop()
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
            try request("initialize", params: Self.initializeParams()) { result in
                do {
                    let response = try result.get() as? [String: Any] ?? [:]
                    // An agent answers with the version it speaks; one AgentKit doesn't can't go on.
                    if let version = (response["protocolVersion"] as? NSNumber)?.intValue, version != Self.protocolVersion {
                        throw AgentRuntimeError("\(self.name) speaks Agent Client Protocol version \(version), but AgentKit speaks version "
                                                + "\(Self.protocolVersion). Install a version of \(self.name) that speaks it, or update AgentKit.")
                    }
                    self.initialized = response
                    self.openSession(authenticated: false, completion: finish)
                } catch { finish(.failure(error)) }
            }
        } catch { finish(.failure(error)) }
    }

    private func startProcess() throws {
        // `AgentProcess.environment()` comes without the parent agent's session markers.
        let config = launch.provider ?? .builtIn(provider)
        let base = AgentProcess.environment().merging(launch.inheritedEnvironment) { _, inherited in inherited }
        var environment = AgentProviderLaunch.environment(config, base: base)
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
        let recorder = self.launch.recording.flatMap {
            AgentWireRecorder($0, session: self.launch.session, provider: provider.rawValue, wire: "acp")
        }
        process = try AgentProcess(launch: launch, directory: directory, recorder: recorder, ledger: self.launch.ledger,
                                   onLine: { [weak self] line in
            self?.queue.async { [weak self] in
                guard let self, self.processGeneration == generation else { return }
                self.receive(line)
            }
        }, onExit: { [weak self] code, stderr in
            AgentProviderLaunch.removeScratch(scratch)
            self?.queue.async { [weak self] in
                guard let self, !self.closed, !self.failed, self.processGeneration == generation else { return }
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                self.fail(AgentRuntime.exitFailure(provider: self.name, code: code, stderr: String(detail.suffix(4000))))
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
        let resumes = Self.advertises(sessionCapabilities["resume"])
        let prefersResume = provider == .antigravity && resumes
        if let resumeSession {
            params["sessionId"] = resumeSession
            if capabilities["loadSession"] as? Bool == true, !prefersResume {
                method = "session/load"
            } else if resumes {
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
        if let instructions = launch.instructions, !instructions.isEmpty {
            if Self.advertises(sessionCapabilities["systemPrompt"]) {
                // The protocol's own system prompt, sent again on load and resume as it asks,
                // so the instructions hold however the session comes back.
                params["systemPrompt"] = ["mode": "append", "content": [["type": "text", "text": instructions]]]
                sentInstructions = true
            } else if method == "session/new", appendsSystemPrompt {
                params["_meta"] = ["antigravity": ["systemPrompt": ["append": instructions]]]
                sentInstructions = true
            }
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
                    // Only the answer to loading or resuming says the session is gone.
                    if method != "session/new", let missing = AgentFailureClassifier.acpSessionLoad(error, provider: self.name) {
                        return completion(.failure(AgentFailureError(failure: missing)))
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
                self.lastHeard = Date()
                self.updates.breakOpenChunks()
                if self.promptSettled { self.touchHold() }
            })
        let server = try AcpApplicationMCPServer(transport: transport) { [weak self] data, reply in
            self?.queue.async { [weak self] in
                guard let self, let runner = self.applicationRunner, !self.closed, !self.failed else {
                    reply(nil)
                    return
                }
                // A call to the host's tools is the agent at work.
                self.lastHeard = Date()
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
        } else if accessMode == .fullAccess, launch.permissionPolicy == nil, let full = options.fullAccessMode {
            // With a host policy the agent keeps asking, so the policy can refuse; AgentKit
            // allows the rest, as Full access does.
            mode = full
        } else if provider == .antigravity, accessMode == .standard, launch.permissionPolicy == nil, let auto = options.autoMode {
            mode = auto
        } else {
            mode = initialMode
        }
        promptAsksNothing = !applicationOnly && !planMode && mode != nil
            && (mode == options.fullAccessMode || mode == options.autoMode)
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
                guard let permission = self.permissions[id], self.allowsByGrantOrAccess(permission),
                      let choice = Self.automaticAllow(permission.request) else { continue }
                try self.resolve(id, decision: choice.id, automatic: true)
            }
        }
    }

    // MARK: Permissions

    /// What AgentKit answers when it allows a request by itself, for the host's policy or the
    /// access mode: the agent's one-time allow, never its “always allow”. Always would have
    /// the agent run every later call of that kind without asking, where neither the policy
    /// nor a later change of access mode would see it. An agent that offers no one-time allow
    /// leaves the request to the person.
    static func automaticAllow(_ request: AgentApprovalRequest) -> AgentApprovalDecision? {
        request.decisions.first { $0.kind == .allowOnce }
    }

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

    /// The most entries an approval lists before it counts the rest: one under what
    /// `AgentApprovalRequest` carries, leaving room for the count.
    static let listedLocations = 63
    /// The entry counting locations past `listedLocations`.
    static func unlistedLocations(_ count: Int) -> String {
        "And \(count.formatted()) more \(count == 1 ? "location" : "locations") not listed"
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
        // Every location the call affects is listed, or counted where a request can't carry
        // more, so the approval never shows less than what it allows.
        var unlisted = 0
        for location in tool["locations"] as? [[String: Any]] ?? [] {
            guard let path = location["path"] as? String, !requested.contains("Path: " + path) else { continue }
            if requested.count < Self.listedLocations { requested.append("Path: " + path) } else { unlisted += 1 }
        }
        if unlisted > 0 { requested.append(Self.unlistedLocations(unlisted)) }
        let asked = AgentPermissionRequests.acp(provider: provider, tool: tool, directory: directory)
        let options = params["options"] as? [[String: Any]] ?? []
        let held = Self.heldGrant(for: asked, options: options, policy: launch.permissionPolicy)
        var decisions: [AgentApprovalDecision] = []
        for option in options {
            guard let id = option["optionId"] as? String, !id.isEmpty, decisions.count < 8,
                  !decisions.contains(where: { $0.id == id }) else { continue }
            let label = (option["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            switch option["kind"] as? String {
            case "allow_once":
                decisions.append(.init(id: id, kind: .allowOnce, label: label ?? "Allow once", consequence: "\(name) runs this tool this time."))
            case "allow_always" where launch.permissionPolicy != nil:
                // The agent would keep it and stop asking, out of the policy's sight: AgentKit
                // keeps a grant instead, when it can name one, and answers the agent once.
                guard let held else { continue }
                decisions.append(.init(id: id, kind: .allowSession, label: "Allow in this conversation",
                                       consequence: "Runs it, and allows \(held.summary) without asking for the rest of this conversation; the app's policy is still asked first."))
            case "allow_always":
                let base = "\(name) runs matching tools without asking again."
                decisions.append(.init(id: id, kind: .allowSession, label: label ?? "Always allow",
                                       consequence: Self.securityWarning(option).map { "\(base) Warning: \($0)" } ?? base))
            case "reject_once":
                decisions.append(.init(id: id, kind: .decline, label: label ?? "Decline", consequence: "\(name) skips this tool and carries on."))
            case "reject_always":
                decisions.append(.init(id: id, kind: .declineAlways, label: label ?? "Always decline",
                                       consequence: "\(name) skips matching tools without asking again."))
            default:
                continue
            }
        }
        // Every card can refuse this call alone: without a one-time rejection on offer, a
        // Decline of AgentKit's own answers `cancelled`, which refuses this call only.
        if decisions.contains(where: { $0.kind.allows }), !decisions.contains(where: { $0.kind == .decline }),
           !decisions.contains(where: { $0.id == Self.declineOnce }) {
            decisions.append(.init(id: Self.declineOnce, kind: .decline, label: "Decline",
                                   consequence: "\(name) skips this tool this time, and may ask again."))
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
                                           origin: AgentRequestOrigin(threadID: sessionID),
                                           toolItemID: self.toolItemID(tool["toolCallId"]),
                                           fileChanges: AcpSessionUpdates.approvalFileChanges(tool))
        let row = AgentChatItem(id: key, kind: .approval, text: title, detail: agentRuntimeJSON(tool["rawInput"]), isComplete: false,
                                workContext: .init(providerTurnID: updates.turnID, requestKind: toolKind == "execute" ? "command"
                                                   : ["edit", "delete", "move"].contains(toolKind ?? "") ? "file-change" : "tool"),
                                interaction: request)
        // Settings of agents, git and the shell are the person's to change: see `AgentProtectedPaths`.
        let protectedEdit = AgentPermissionRequests.editsProtectedPath(asked, protecting: launch.permissionPolicy?.protectedPaths ?? .standard)
        permissions[key] = Permission(wireID: wireID, toolKind: toolKind, row: row, request: request, protectedEdit: protectedEdit,
                                      command: toolKind == "execute" ? asked.command : nil, heldGrant: held)
        if let policy = launch.permissionPolicy {
            switch policy.decide(asked) {
            case .ask: break
            case .allow:
                if !protectedEdit, let choice = Self.automaticAllow(request) {
                    try resolve(key, decision: choice.id, automatic: true)
                    return
                }
                // Only “always allow” on offer, or a protected path: the person decides, as for `.ask`.
                onEvent(.item(row))
                onEvent(.status(.waiting))
                return
            case .deny(let reason):
                // The protocol carries no reason; the conversation shows it.
                let words = AgentPermissionRequests.denial(reason)
                if let choice = request.decisions.first(where: { $0.kind == .decline && $0.id != Self.declineOnce }) {
                    try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "selected", "optionId": choice.id]]])
                    permissions.removeValue(forKey: key)
                    settle(Permission(wireID: wireID, toolKind: toolKind, row: row, request: request), text: words, chosen: choice.id, outcome: .automatic)
                } else {
                    // Without a one-time rejection, `cancelled` refuses this call only.
                    try write(["jsonrpc": "2.0", "id": wireID, "result": ["outcome": ["outcome": "cancelled"]]])
                    permissions.removeValue(forKey: key)
                    settle(Permission(wireID: wireID, toolKind: toolKind, row: row, request: request), text: words, chosen: nil, outcome: .automatic)
                }
                lastHeard = Date()
                return
            }
        }
        if let permission = permissions[key], allowsByGrantOrAccess(permission), let choice = Self.automaticAllow(request) {
            try resolve(key, decision: choice.id, automatic: true)
            return
        }
        onEvent(.item(row))
        onEvent(.status(.waiting))
    }

    /// Whether AgentKit allows `permission` itself, after the policy: a grant the person made
    /// covers its command, or the access mode allows its kind. Never a protected path's edit.
    private func allowsByGrantOrAccess(_ permission: Permission) -> Bool {
        guard !permission.protectedEdit else { return false }
        if let command = permission.command,
           approvalGrants.contains(where: { $0.covers(tool: AgentRuntime.codexCommandTool, subject: command) }) {
            return true
        }
        return allowsAutomatically(permission.toolKind)
    }

    /// The grant AgentKit keeps for an “always allow” chosen while the host has `policy`: the
    /// exact command of a call that runs one, when the agent also offers a one-time allow to
    /// answer it with. Nil otherwise, and then “always allow” isn't offered at all.
    private static func heldGrant(for request: AgentPermissionRequest, options: [[String: Any]],
                                  policy: AgentPermissionPolicy?) -> AgentApprovalGrant? {
        guard policy != nil, request.kind == .command, let command = request.command, !command.isEmpty, command.utf8.count <= 4096,
              options.contains(where: { $0["kind"] as? String == "allow_once" }) else { return nil }
        let grant = AgentApprovalGrant.command(command, tool: AgentRuntime.codexCommandTool)
        return grant.covers(tool: AgentRuntime.codexCommandTool, subject: command) ? grant : nil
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
            if !allow, choice == nil, request.decisions.contains(where: { $0.kind == .declineAlways }) {
                // A plain Deny never rejects for good; with no one-time rejection offered, the
                // request is answered `cancelled`, which refuses this call only.
                try self.write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
                self.permissions.removeValue(forKey: id)
                self.lastHeard = Date()
                self.settle(permission, text: "Declined", chosen: nil, outcome: .decided)
                self.onEvent(.status(self.permissions.isEmpty && self.elicitations.isEmpty ? (self.busy ? .working : .idle) : .waiting))
                return
            }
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

    /// The conversation's standing approvals: AgentKit's own command grants, kept while the
    /// host's policy is on; whole-tool grants don't apply to ACP agents.
    func setApprovalGrants(_ grants: [AgentApprovalGrant]) async throws {
        try await perform {
            self.approvalGrants = grants.filter { $0.tool == AgentRuntime.codexCommandTool && $0.rule != nil }
        }
    }

    /// The transcript item of an ACP tool call, by its `toolCallId`.
    private func toolItemID(_ toolCallID: Any?) -> String? {
        guard let id = toolCallID as? String, !id.isEmpty, id.utf8.count <= 1000 else { return nil }
        return updates.itemID(forToolCall: id)
    }

    /// An ACP elicitation, `elicitation/create` or the `session/elicitation` early Antigravity
    /// builds send, such as Antigravity's questions or an MCP server's form: flat fields become
    /// the native question card, an empty form an approval, and a form AgentKit can't show is
    /// dismissed with a notice. A mode AgentKit didn't advertise, such as `url`, is refused
    /// with `-32602`, as the protocol asks.
    private func presentElicitation(wireID: Any, method: String, params: [String: Any]) throws {
        let key = "acp-elicitation:" + agentRuntimeID(wireID)
        let mode = params["mode"] as? String ?? "form"
        guard mode == "form" else {
            try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32602, "message": "AgentKit does not support \(mode) elicitations."]])
            return
        }
        let server = (params["serverName"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let asker = server ?? name
        let message = (params["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(asker) asks for input"
        let parsed: Result<(AgentQuestionnaire?, [String: [String: Any]]), AgentRuntimeError>
        if let schema = params["requestedSchema"] as? [String: Any] {
            parsed = AgentRuntime.elicitationForm(schema)
        } else {
            parsed = .failure(AgentRuntimeError("it sent no form"))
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
        let request = AgentApprovalRequest(method: method, providerRequestID: agentProviderRequestValue(wireID),
                                           summary: message, scope: server.map { "MCP server " + $0 }, decisions: decisions,
                                           origin: AgentRequestOrigin(threadID: sessionID),
                                           toolItemID: self.toolItemID(params["toolCallId"]))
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
        lastHeard = Date()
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

    /// The one-time Decline AgentKit adds when the agent offers no one-time rejection.
    static let declineOnce = "agentkit.declineOnce"

    private func resolve(_ id: String, decision: String, automatic: Bool = false) throws {
        guard let permission = permissions[id], let choice = permission.request.decision(decision) else {
            throw AgentRuntimeError("That option isn't offered for this request.")
        }
        if decision == Self.declineOnce {
            permissions.removeValue(forKey: id)
            try write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "cancelled"]]])
            lastHeard = Date()
            settle(permission, text: "Declined", chosen: choice.id, outcome: automatic ? .automatic : .decided)
            onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
            return
        }
        // While the host has a policy, a standing allow is never sent: the agent is answered
        // once, and a grant, if any, stays in AgentKit, weighed after the policy.
        var sent = decision, held: AgentApprovalGrant?
        if launch.permissionPolicy != nil || permission.heldGrant != nil, choice.kind == .allowSession || choice.kind == .allowAlways {
            guard let once = Self.automaticAllow(permission.request) else {
                throw AgentRuntimeError("While the app's permission policy is on, \(name) can only be allowed once, and it offered no one-time allow.")
            }
            sent = once.id
            held = permission.heldGrant
        }
        permissions.removeValue(forKey: id)
        try write(["jsonrpc": "2.0", "id": permission.wireID, "result": ["outcome": ["outcome": "selected", "optionId": sent]]])
        lastHeard = Date()
        let text = automatic ? "Automatically approved" : AgentRuntime.recorded(choice)
        settle(permission, text: text, chosen: choice.id, outcome: automatic ? .automatic : .decided)
        if let held { try grant(held) }
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
    }

    /// Keeps `grant`, says so, and answers the pending requests it covers.
    private func grant(_ grant: AgentApprovalGrant) throws {
        if !approvalGrants.contains(grant) { approvalGrants.append(grant) }
        onEvent(.approvalGrant(grant))
        onEvent(.item(AgentChatItem(kind: .notice, text: "Allowed \(grant.summary) for the rest of this conversation.")))
        for id in permissions.keys.sorted() {
            guard let permission = permissions[id], allowsByGrantOrAccess(permission),
                  let choice = Self.automaticAllow(permission.request) else { continue }
            try resolve(id, decision: choice.id, automatic: true)
        }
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

    /// The agent withdrew a request it asked, with `$/cancel_request`: its card ends unanswered,
    /// and the request is answered `-32800`, as the protocol asks. Others are ignored.
    private func withdraw(request wireID: Any) throws {
        let id = agentRuntimeID(wireID)
        let cancelled: [String: Any] = ["code": -32800, "message": "Request cancelled"]
        if let permission = permissions.removeValue(forKey: "acp-permission:" + id) {
            try write(["jsonrpc": "2.0", "id": permission.wireID, "error": cancelled])
            settle(permission, text: "No longer pending", chosen: nil, outcome: .expired)
        } else if let elicitation = elicitations.removeValue(forKey: "acp-elicitation:" + id) {
            try write(["jsonrpc": "2.0", "id": elicitation.wireID, "error": cancelled])
            var row = elicitation.row
            row.text = "No longer pending"
            row.isComplete = true
            row.interaction?.outcome = .expired
            if settledRequests.count > 512 { settledRequests.removeAll() }
            settledRequests.insert(row.id)
            onEvent(.item(row))
        } else {
            return
        }
        onEvent(.status(permissions.isEmpty && elicitations.isEmpty ? (busy ? .working : .idle) : .waiting))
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
        // Text an agent damaged, such as half an emoji, is repaired rather than the message lost.
        guard let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                ?? AgentProviderJSON.repaired(data).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) else {
            // Some agents log to stdout before they start; only JSON is protocol. A sign-in link
            // means the agent wants a browser sign-in, which belongs in its own terminal.
            if AcpAuthentication.asksForBrowser(data) {
                let config = launch.provider ?? .builtIn(provider)
                fail("\(name) isn't signed in. \(AgentProviderStore.signInMessage(config))")
            }
            return
        }
        lastHeard = Date()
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
                case "elicitation/create", "session/elicitation":
                    try presentElicitation(wireID: wireID, method: method, params: params)
                default:
                    try write(["jsonrpc": "2.0", "id": wireID, "error": ["code": -32601, "message": "AgentKit does not support \(method)."]])
                }
            } catch { fail("Couldn't answer \(name): \(error.localizedDescription)") }
            return
        }
        switch method {
        case "$/cancel_request":
            guard let requestID = params["requestId"] else { return }
            do { try withdraw(request: requestID) } catch { fail("Couldn't answer \(name): \(error.localizedDescription)") }
            return
        case "elicitation/complete":
            // Completes a URL elicitation, which AgentKit doesn't advertise, so the ID is unknown
            // and ignored, as the protocol asks.
            return
        case "session/update":
            break
        default:
            return
        }
        guard let update = params["update"] as? [String: Any] else { return }
        if let id = params["sessionId"] as? String, let sessionID, id != sessionID { return }
        let kind = update["sessionUpdate"] as? String ?? ""
        if kind == "session_info_update" {
            // Omitted leaves the title alone; null clears it.
            guard update.keys.contains("title") else { return }
            let title = (update["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            onEvent(.sessionTitle(title.flatMap { $0.isEmpty ? nil : String($0.prefix(256)) }))
            return
        }
        // A session being loaded replays its history, which the transcript already holds.
        guard sessionID != nil else { return }
        switch kind {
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
            if !busy {
                if Self.startsWork.contains(kind) {
                    // What trails a stopped prompt, or updates a tool an ended turn settled,
                    // is left over from that turn rather than work the agent began by itself.
                    if updates.isLateUpdate(update) { return }
                    if let cancelledAt, Date().timeIntervalSince(cancelledAt) < cancelGrace { return }
                    beginAgentTurn()
                } else if !Self.showsBetweenTurns.contains(kind) {
                    return
                }
            }
            if busy, ["agent_message_chunk", "tool_call", "tool_call_update"].contains(kind) { promptProgressed = true }
            updates.receive(update)
            if promptSettled { touchHold() }
        }
    }

    /// Updates that mean the agent works, so one arriving between turns begins a turn of its own.
    private static let startsWork: Set<String> = ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update",
                                                  "plan", "plan_update"]
    /// Updates that show between turns without beginning one: live notices, which may come at
    /// any time, compactions and plan removals.
    private static let showsBetweenTurns: Set<String> = ["notice", "compaction_update", "compaction_summary_chunk", "plan_removed"]

    /// The agent left plan mode by itself, as when the user approves its plan.
    private func agentChangedMode() {
        guard let plan = options.planMode, let mode = options.mode else { return }
        let inPlan = mode == plan
        guard inPlan != planMode else { return }
        planMode = inPlan
        onEvent(.planMode(inPlan))
    }

    /// An agent moved into a mode of its own that asks about nothing keeps it for the prompt
    /// under way, as it may not take a new mode mid-prompt, and says so; the next prompt
    /// leaves it, and the policy sees every call the agent asks about from then on.
    func permissionPolicyChanged() {
        queue.async { [self] in
            guard busy, promptAsksNothing, launch.permissionPolicy != nil else { return }
            promptAsksNothing = false
            onEvent(.item(AgentChatItem(kind: .notice, text: AgentPermissionRequests.policyFromNextMessage(name: name))))
        }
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

    /// Sends a request and returns its ID; `timeout` nil waits as long as it takes, as a prompt does.
    @discardableResult
    private func request(_ method: String, params: [String: Any], timeout: TimeInterval? = 0,
                         completion: @escaping (Result<Any, Error>) -> Void) throws -> String {
        sequence += 1
        let id = String(sequence)
        try write(["jsonrpc": "2.0", "id": sequence, "method": method, "params": params])
        pending[id] = completion
        guard let wait = timeout.map({ $0 == 0 ? requestTimeout : $0 }) else { return id }
        queue.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, let completion = self.pending.removeValue(forKey: id) else { return }
            completion(.failure(AgentRuntimeError("\(self.name) timed out responding to \(method). Check that it is signed in and up to date.")))
        }
        return id
    }

    private func resolvePending(_ error: Error) {
        let completions = Array(pending.values)
        pending.removeAll()
        for completion in completions { completion(.failure(error)) }
    }

    /// How long a stopped agent that closes sessions gets to close this one before its process
    /// is stopped; tests shorten it.
    var sessionCloseGrace: TimeInterval = 0.5

    /// Stops the agent. One that advertises `session/close` is told first, so it frees the
    /// session; unless `promptly`, as for a host about to exit, it gets `sessionCloseGrace` to.
    @discardableResult
    private func close(promptly: Bool = false) -> Bool {
        guard !closed else { return false }
        closed = true
        applicationRunner?.cancelAll(stop: true)
        applicationRunner = nil
        applicationServer?.stop()
        applicationServer = nil
        cancelPermissions(reason: "The agent stopped")
        let sessions = (initialized?["agentCapabilities"] as? [String: Any])?["sessionCapabilities"] as? [String: Any]
        var closing = false
        if let sessionID, Self.advertises(sessions?["close"]), let process, process.isRunning {
            // Fire and forget: nothing waits for the answer. The input then closes, which an
            // agent may exit on once it closed the session, and the process stops regardless
            // once the grace is over: here, or for `terminate`, by its caller.
            sequence += 1
            try? process.write(["jsonrpc": "2.0", "id": sequence, "method": "session/close", "params": ["sessionId": sessionID]])
            process.closeInput()
            closing = true
            if !promptly {
                // Kept alive meanwhile: releasing the runtime would stop its process at once.
                queue.asyncAfter(deadline: .now() + sessionCloseGrace) { withExtendedLifetime(self) { process.stop() } }
            }
        } else {
            process?.stop()
        }
        resolvePending(AgentRuntimeError("Agent stopped."))
        onEvent(.status(.closed))
        return closing
    }

    private func fail(_ message: String) {
        fail(AgentFailureClassifier.classify(message, provider: name))
    }

    /// Fails with what the agent's error says, by its code where it has one.
    private func fail(_ error: Error) {
        fail(AgentFailureClassifier.acp(error, provider: name))
    }

    private func fail(_ failure: AgentTurnFailure) {
        guard !failed, !closed else { return }
        applicationRunner?.cancelAll(stop: true)
        applicationRunner = nil
        applicationServer?.stop()
        applicationServer = nil
        cancelPermissions(reason: "The agent stopped")
        failed = true
        busy = false
        process?.stop()
        onEvent(.runtimeFailed(failure))
        onEvent(.status(.failed))
        resolvePending(AgentFailureError(failure: failure))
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
        // Agents put the cause behind a generic message, under `details` or `message`.
        let data = details?["details"] as? String ?? details?["message"] as? String ?? error["data"] as? String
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
