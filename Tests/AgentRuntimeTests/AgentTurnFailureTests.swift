import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// A runtime that reports what the test tells it to; never a provider process.
private final class ScriptedRuntime: AgentSessionRuntime, @unchecked Sendable {
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    let resume: String?
    private let lock = NSLock()
    var onSend: (@Sendable (String) -> Void)?
    private var sent: [String] = []
    private var stopped: [String] = []
    private var stopCount = 0
    var texts: [String] { lock.withLock { sent } }
    var stoppedTasks: [String] { lock.withLock { stopped } }
    var stops: Int { lock.withLock { stopCount } }

    init(resume: String?, _ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.resume = resume
        self.callback = callback
    }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        lock.withLock { sent.append(text) }
        onSend?(text)
    }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws { callback(.status(.idle)) }
    func stop() { lock.withLock { stopCount += 1 } }
    func stopTask(_ id: String) async throws { lock.withLock { stopped.append(id) } }
}

private final class Runtimes: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ScriptedRuntime] = []
    var list: [ScriptedRuntime] { lock.withLock { all } }
    var last: ScriptedRuntime? { list.last }
    func append(_ runtime: ScriptedRuntime) { lock.withLock { all.append(runtime) } }
}

final class AgentTurnFailureTests: XCTestCase {
    private func sessions(_ configure: @escaping @Sendable (ScriptedRuntime) -> Void) throws -> (AgentSessions, Runtimes) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-failure-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let runtimes = Runtimes()
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path }, factory: { _, _, resume, callback in
            let runtime = ScriptedRuntime(resume: resume, callback)
            configure(runtime)
            runtimes.append(runtime)
            return runtime
        })
        addTeardownBlock { sessions.shutdown() }
        return (sessions, runtimes)
    }

    /// Returns as soon as `predicate` holds; the deadline only bounds a hang, so a loaded
    /// machine running many test processes can't fail a test that would pass.
    private func settle(_ sessions: AgentSessions, _ id: SessionId,
                        until predicate: (AgentChatSnapshot) -> Bool) async throws -> AgentChatSnapshot {
        let deadline = Date().addingTimeInterval(30)
        while true {
            let snapshot = try await sessions.handle(.read(session: id))
            if predicate(snapshot) { return snapshot }
            guard Date() < deadline else { throw AgentRuntimeError("The conversation did not settle") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func submit(_ sessions: AgentSessions, _ id: SessionId, _ texts: [String]) async throws {
        for text in texts {
            _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: text, model: nil, effort: nil, provider: .claude,
                                                                                    planMode: false)))
        }
    }

    func testAThrownFailureIsReadableAsItsType() {
        let failure = AgentFailureClassifier.failure(.sessionNotFound, provider: "Claude Code", detail: "No conversation found with session ID: x")
        XCTAssertEqual(agentTurnFailure(AgentFailureError(failure: failure))?.kind, .sessionNotFound)
        XCTAssertNil(agentTurnFailure(AgentRuntimeError("plain")))
    }

    /// Review 3 L8: a failure that repeats turn after turn, whatever its kind, holds the queue
    /// rather than feed it every prompt it holds.
    func testTheQueueWaitsAfterTwoFailedTurnsInARow() async throws {
        let failure = AgentTurnFailure(kind: .unknown, message: "Claude Code couldn't finish this response: error_during_execution",
                                       recovery: .retry)
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { _ in
                runtime.callback(.turnFailed(failure))
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        try await submit(sessions, id, ["one", "two", "three", "four"])
        // The queue pauses as the second failure arrives, while "two" still shows as delivering
        // until its send returns; it has settled once every prompt left is waiting.
        let held = try await settle(sessions, id) { snapshot in
            snapshot.queuePaused == true && snapshot.status == .idle && snapshot.queuedPrompts?.allSatisfy { $0.state == .queued } == true
        }
        XCTAssertEqual(runtimes.last?.texts, ["one", "two"], "two failures in a row, then the queue waits")
        XCTAssertEqual(held.queuedPrompts?.map(\.text), ["three", "four"])
        XCTAssertTrue(held.items.contains { $0.kind == .notice && $0.text.contains("failed twice in a row") }, "and says why")
    }

    /// The interleaving behind an old flake in the test above, forced: a read between the
    /// second failure and its send returning sees the queue held with the failed prompt still
    /// delivering, never as one waiting to be sent again.
    func testAPromptThatFailedShowsAsDeliveringUntilItsSendReturns() async throws {
        let failure = AgentTurnFailure(kind: .unknown, message: "Claude Code couldn't finish this response.", recovery: .retry)
        let release = DispatchSemaphore(value: 0)
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { text in
                runtime.callback(.turnFailed(failure))
                runtime.callback(.status(.idle))
                if text == "two" { _ = release.wait(timeout: .now() + 30) }
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        try await submit(sessions, id, ["one", "two", "three"])
        let between = try await settle(sessions, id) { $0.queuePaused == true && $0.status == .idle }
        release.signal()
        XCTAssertEqual(between.queuedPrompts?.map(\.text), ["two", "three"])
        XCTAssertEqual(between.queuedPrompts?.map(\.state), [.delivering, .queued])
        let held = try await settle(sessions, id) { $0.queuedPrompts?.map(\.text) == ["three"] }
        XCTAssertEqual(held.queuedPrompts?.first?.state, .queued)
        XCTAssertEqual(held.queuePaused, true)
        XCTAssertEqual(runtimes.last?.texts, ["one", "two"])
    }

    /// When the second failure was the last prompt nothing waits, so no notice says the queue
    /// is held, though the failed prompt still showed as delivering when the failure came.
    func testTwoFailuresWithNothingLeftQueuedSayNothingAboutTheQueue() async throws {
        let failure = AgentTurnFailure(kind: .unknown, message: "Claude Code couldn't finish this response.", recovery: .retry)
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { _ in
                runtime.callback(.turnFailed(failure))
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        try await submit(sessions, id, ["one", "two"])
        let done = try await settle(sessions, id) { ($0.queuedPrompts ?? []).isEmpty && $0.turns?.count == 2 && $0.status == .idle }
        XCTAssertEqual(runtimes.last?.texts, ["one", "two"])
        XCTAssertFalse(done.items.contains { $0.text.contains("failed twice in a row") })
    }

    /// One failure between successes leaves the queue going.
    func testASingleFailedTurnLeavesTheQueueGoing() async throws {
        let failure = AgentTurnFailure(kind: .unknown, message: "Claude Code couldn't finish this response.", recovery: .retry)
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { text in
                if text == "one" || text == "three" { runtime.callback(.turnFailed(failure)) }
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        try await submit(sessions, id, ["one", "two", "three", "four"])
        let done = try await settle(sessions, id) { ($0.queuedPrompts ?? []).isEmpty && $0.turns?.count == 4 && $0.status == .idle }
        XCTAssertEqual(runtimes.last?.texts, ["one", "two", "three", "four"])
        XCTAssertNotEqual(done.queuePaused, true)
    }

    /// Review 3 L6: when the message that found the session missing can't be sent again, it
    /// stays in the conversation for the person to send.
    func testAResendThatFailsKeepsTheMessage() async throws {
        let refuse = AgentLocked(false)
        let (sessions, _) = try sessions { runtime in
            runtime.onSend = { text in
                if runtime.resume != nil {
                    // The folder goes away as the session is found missing.
                    refuse.value = true
                    runtime.callback(.runtimeFailed(AgentRuntime.exitFailure(
                        provider: "Claude Code", code: 1, stderr: "No conversation found with session ID: earlier", resuming: true)))
                    runtime.callback(.status(.failed))
                    return
                }
                runtime.callback(.providerSession("session-1"))
                runtime.callback(.status(.idle))
            }
        }
        sessions.checkDirectory = { _ in if refuse.value { throw AgentRuntimeError("The folder is being removed.") } }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "first", model: nil))
        _ = try await settle(sessions, id) { $0.status == .idle && $0.providerSession != nil }
        _ = try await sessions.handle(.close(session: id))
        _ = try await sessions.library(.reopen(session: id))
        _ = try? await sessions.handle(.send(session: id, text: "second, which matters", model: nil))
        let after = try await settle(sessions, id) { snapshot in snapshot.items.contains { $0.text.contains("wasn't sent again") } }
        XCTAssertEqual(after.items.filter { $0.kind == .user }.map(\.text), ["first", "second, which matters"], "the message is kept")
        XCTAssertNotEqual(after.status, .working)
    }

    func testAFailedTurnEndsFailedButKeepsItsRuntimeAndTheQueueGoing() async throws {
        let failure = AgentTurnFailure(kind: .unknown, message: "Claude Code couldn't finish this response: max turns",
                                       detail: "error_max_turns", recovery: .retry)
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { text in
                if text == "first" { runtime.callback(.turnFailed(failure)) }
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "first", model: nil))
        let failed = try await settle(sessions, id) { $0.status == .idle && $0.turns?.last?.completedAt != nil }
        XCTAssertEqual(failed.turns?.last?.outcome, .failed)
        XCTAssertEqual(failed.turns?.last?.failure, failure)
        let notice = try XCTUnwrap(failed.items.last { $0.failure != nil })
        XCTAssertEqual(notice.text, failure.message)
        XCTAssertEqual(notice.detail, "error_max_turns", "the diagnostic sits behind the message")
        XCTAssertNotEqual(failed.queuePaused, true, "a failure the next prompt needn't meet doesn't hold the queue")
        XCTAssertEqual(failed.attention?.reason, .failed)

        _ = try await sessions.handle(.send(session: id, text: "second", model: nil))
        let next = try await settle(sessions, id) { $0.turns?.count == 2 && $0.turns?.last?.completedAt != nil }
        XCTAssertEqual(next.turns?.last?.outcome, .completed)
        XCTAssertEqual(runtimes.list.count, 1, "the same runtime takes the next message")
        XCTAssertEqual(runtimes.last?.stops, 0)
        XCTAssertEqual(next.attention?.reason, .finished)
    }

    func testAFailureTheNextPromptWouldMeetTooHoldsTheQueue() async throws {
        let (sessions, _) = try sessions { runtime in
            runtime.onSend = { _ in
                runtime.callback(.turnFailed(AgentFailureClassifier.failure(.authenticationRequired, provider: "Claude Code", detail: "401")))
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "hello", model: nil))
        let failed = try await settle(sessions, id) { $0.turns?.last?.completedAt != nil }
        XCTAssertEqual(failed.queuePaused, true)
        XCTAssertEqual(failed.turns?.last?.failure?.recovery, .signIn)
    }

    func testAMissingProviderSessionCarriesTheConversationIntoANewOneAndSendsTheMessageAgain() async throws {
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { text in
                if runtime.resume != nil {
                    // The CLI can't find the session it was asked to resume.
                    runtime.callback(.runtimeFailed(AgentRuntime.exitFailure(
                        provider: "Claude Code", code: 1, stderr: "No conversation found with session ID: earlier", resuming: true)))
                    runtime.callback(.status(.failed))
                    return
                }
                runtime.callback(.providerSession("session-\(runtime.texts.count)-\(text.count)"))
                runtime.callback(.item(AgentChatItem(id: "answer-" + UUID().uuidString, kind: .assistant, text: "Earlier answer")))
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "first", model: nil))
        _ = try await settle(sessions, id) { $0.status == .idle && $0.providerSession != nil }
        // The idle runtime is retired, so the next message resumes the session in a new one.
        _ = try await sessions.handle(.close(session: id))
        let library = try await sessions.library(.reopen(session: id))
        guard case .snapshot = library else { return XCTFail("Not reopened") }
        _ = try await sessions.handle(.send(session: id, text: "second", model: nil))
        let recovered = try await settle(sessions, id) { $0.status == .idle && runtimes.list.count == 3 && $0.turns?.last?.completedAt != nil }

        XCTAssertEqual(runtimes.list.map { $0.resume == nil }, [true, false, true], "the new session starts without a resume")
        let handoff = try XCTUnwrap(runtimes.last?.texts.first)
        XCTAssertTrue(handoff.contains("<conversation_history_") && handoff.contains("Earlier answer"), handoff)
        XCTAssertTrue(handoff.hasSuffix("second"))
        XCTAssertEqual(recovered.items.filter { $0.kind == .user && $0.text == "second" }.count, 1, "the message shows once")
        XCTAssertTrue(recovered.items.contains { $0.text.contains("couldn't reopen its earlier session") })
        XCTAssertFalse(recovered.items.contains { $0.failure != nil }, "a recovered session isn't a failed turn")
        XCTAssertEqual(recovered.turns?.last?.outcome, .completed)
        XCTAssertNotEqual(recovered.queuePaused, true)
    }

    func testStoppingOneBackgroundAgentLeavesTheConversationRunning() async throws {
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { _ in
                runtime.callback(.subagents([AgentSubagent(id: "task-1", description: "Survey", background: true)]))
                runtime.callback(.status(.idle))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "start", model: nil))
        _ = try await settle(sessions, id) { $0.subagents?.count == 1 && $0.status == .idle }
        let reply = try await sessions.conversation(.stopTask(session: id, task: "task-1"))
        guard case .snapshot(let stopping) = reply else { return XCTFail("Unexpected reply") }
        XCTAssertEqual(stopping.subagents?.first?.stopRequested, true)
        XCTAssertEqual(runtimes.last?.stoppedTasks, ["task-1"])
        XCTAssertEqual(runtimes.last?.stops, 0, "the provider keeps running")
        // A progress report before the end keeps the request; the end clears it.
        runtimes.last?.callback(.subagents([AgentSubagent(id: "task-1", description: "Survey", background: true, activity: "Reading")]))
        _ = try await settle(sessions, id) { $0.subagents?.first?.activity == "Reading" && $0.subagents?.first?.stopRequested == true }
        runtimes.last?.callback(.subagents([AgentSubagent(id: "task-1", description: "Survey", background: true, status: .stopped)]))
        let ended = try await settle(sessions, id) { $0.subagents?.first?.status == .stopped }
        XCTAssertNil(ended.subagents?.first?.stopRequested)
        do {
            _ = try await sessions.conversation(.stopTask(session: id, task: "task-1"))
            XCTFail("A finished task can't be stopped")
        } catch {}
    }

    func testAttentionFollowsRequestsAndFinishedTurnsUntilSeen() async throws {
        let (sessions, runtimes) = try sessions { runtime in
            runtime.onSend = { _ in
                runtime.callback(.item(AgentChatItem(id: "bash", kind: .approval, text: "Bash", isComplete: false)))
                runtime.callback(.status(.waiting))
            }
        }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "start", model: nil))
        let waiting = try await settle(sessions, id) { $0.status == .waiting }
        XCTAssertEqual(waiting.attention?.reason, .needsApproval)
        let unchanged = try await sessions.conversation(.markSeen(session: id, revision: waiting.revision))
        guard case .snapshot(let seenWaiting) = unchanged else { return XCTFail("Unexpected reply") }
        XCTAssertEqual(seenWaiting.attention?.reason, .needsApproval, "only an answer ends a request")

        runtimes.last?.callback(.item(AgentChatItem(id: "bash", kind: .approval, text: "Approved")))
        runtimes.last?.callback(.status(.working))
        let working = try await settle(sessions, id) { $0.status == .working }
        XCTAssertNil(working.attention)
        runtimes.last?.callback(.status(.idle))
        let finished = try await settle(sessions, id) { $0.status == .idle }
        XCTAssertEqual(finished.attention?.reason, .finished)
        let stale = try await sessions.conversation(.markSeen(session: id, revision: (finished.attention?.revision ?? 1) - 1))
        guard case .snapshot(let notYet) = stale else { return XCTFail("Unexpected reply") }
        XCTAssertNotNil(notYet.attention, "a host that saw an older revision hasn't seen it")
        let seen = try await sessions.conversation(.markSeen(session: id, revision: finished.revision))
        guard case .snapshot(let cleared) = seen else { return XCTFail("Unexpected reply") }
        XCTAssertNil(cleared.attention)
    }

    func testAttentionAndFailuresDecodeFromRecordsThatPredateThem() throws {
        let item = try JSONDecoder().decode(AgentChatItem.self, from: Data(#"{"id":"n","kind":"notice","text":"Claude exited (1).","isComplete":true}"#.utf8))
        XCTAssertNil(item.failure)
        XCTAssertNil(item.grant)
        let turn = try JSONDecoder().decode(AgentChatTurn.self, from: Data(#"{"userItemID":"u","startedAt":0,"status":"failed","outcome":"failed"}"#.utf8))
        XCTAssertNil(turn.failure)
        // Kinds and recoveries from newer builds round-trip.
        let newer = try JSONDecoder().decode(AgentTurnFailure.self, from: Data(#"{"kind":"quotaPaused","message":"Paused","recovery":"upgrade"}"#.utf8))
        XCTAssertEqual(newer.kind.rawValue, "quotaPaused")
        XCTAssertEqual(try JSONDecoder().decode(AgentTurnFailure.self, from: JSONEncoder().encode(newer)), newer)
    }

    func testFailuresAreClassifiedFromWhatTheProviderSaid() {
        let cases: [(String, Int?, AgentTurnFailure.Kind)] = [
            ("Invalid API key · Please run /login", nil, .authenticationRequired),
            (#"API Error: 529 {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#, 529, .overloaded),
            ("Prompt is too long", nil, .contextTooLong),
            ("Claude AI usage limit reached|1767225600", nil, .usageLimit),
            ("request to https://api.anthropic.com failed, reason: getaddrinfo ENOTFOUND api.anthropic.com", nil, .network),
            // Words alone never mean the session is gone; see `AgentApprovalBoundaryTests`.
            ("No conversation found with session ID: 1234", nil, .unknown),
            ("claude was not found. Install Claude Code with `npm i -g`, sign in, and make sure it is on PATH", nil, .missingCLI),
            ("Something odd", nil, .unknown),
        ]
        for (text, status, kind) in cases {
            XCTAssertEqual(AgentFailureClassifier.classify(text, provider: "Claude Code", status: status).kind, kind, text)
        }
        let overloaded = AgentFailureClassifier.classify(cases[1].0, provider: "Claude Code", status: 529)
        XCTAssertEqual(overloaded.message, "Claude Code's service is overloaded or unavailable right now.")
        XCTAssertFalse(overloaded.message.contains("{"), "raw JSON never heads the transcript")
        let unknown = AgentFailureClassifier.classify(#"API Error: 400 {"error":{"message":"Bad tool schema"}}"#, provider: "Claude Code")
        XCTAssertEqual(unknown.message, "Claude Code couldn't finish this response: Bad tool schema")
        let secret = AgentFailureClassifier.classify("failed with ANTHROPIC_API_KEY=sk-ant-abcdefghijklmnopqrstuvwxyz", provider: "Claude Code")
        XCTAssertFalse(secret.detail?.contains("sk-ant-abcdef") == true, "diagnostics are redacted")
        let codex = AgentFailureClassifier.codexError(["message": "context window exceeded", "codexErrorInfo": "contextWindowExceeded"])
        XCTAssertEqual(codex.kind, .contextTooLong)
        XCTAssertEqual(codex.recovery, .compact)
    }

    func testHandoffKeepsTheFirstRequestAndTheNewestWorkWithinItsBudget() {
        var items = [AgentChatItem(kind: .user, text: "Build the importer")]
        for index in 0..<400 {
            items.append(AgentChatItem(kind: .assistant, text: "Step \(index) " + String(repeating: "x", count: 1000)))
        }
        items.append(AgentChatItem(kind: .user, text: "Now the newest request"))
        let prompt = AgentHandoff.prompt(for: "Continue", previousProvider: "Codex", items: items)
        XCTAssertLessThan(prompt.utf8.count, AgentHandoff.budgetBytes + 2048)
        XCTAssertTrue(prompt.contains("[User]\nBuild the importer"), "the original request stays")
        XCTAssertTrue(prompt.contains("Now the newest request"), "the newest work stays")
        XCTAssertTrue(prompt.contains("Step 399"))
        XCTAssertFalse(prompt.contains("Step 0 "), "the oldest work gives way")
        XCTAssertTrue(prompt.contains("earlier entries left out]"))
        XCTAssertTrue(prompt.hasSuffix("Continue"))
        let short = AgentHandoff.prompt(for: "Hi", previousProvider: "Codex", items: Array(items.prefix(3)))
        XCTAssertFalse(short.contains("left out"), "a short conversation goes whole")
        // One huge newest entry is cut rather than lost.
        let huge = AgentHandoff.prompt(for: "Go", previousProvider: "Codex",
                                       items: [AgentChatItem(kind: .assistant, text: String(repeating: "y", count: 200_000))])
        XCTAssertTrue(huge.contains("[…cut]"))
        XCTAssertLessThan(huge.utf8.count, AgentHandoff.budgetBytes + 2048)
    }
}
