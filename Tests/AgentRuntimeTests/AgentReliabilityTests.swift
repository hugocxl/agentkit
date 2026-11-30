import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// A provider that finishes each message at once and counts how often it was stopped.
private final class CountingRuntime: AgentSessionRuntime, @unchecked Sendable {
    let resume: String?
    let canResumeSession: Bool
    let holdsTurns: Bool
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    private let lock = NSLock()
    private var sentTexts: [String] = []
    private var stopCount = 0
    var sent: [String] { lock.withLock { sentTexts } }
    var stops: Int { lock.withLock { stopCount } }

    init(resume: String?, canResume: Bool, holdsTurns: Bool, _ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.resume = resume
        self.canResumeSession = canResume
        self.holdsTurns = holdsTurns
        self.callback = callback
    }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        lock.withLock { sentTexts.append(text) }
        callback(.providerSession(resume ?? "provider-session"))
        guard !holdsTurns else { callback(.status(.working)); return }
        callback(.item(AgentChatItem(id: UUID().uuidString, kind: .assistant, text: "Done: " + text)))
        callback(.status(.idle))
    }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws { callback(.status(.idle)) }
    func stop() { lock.withLock { stopCount += 1 } }
}

private final class CountingRuntimes: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [CountingRuntime] = []
    var canResume = true
    var holdsTurns = false
    var all: [CountingRuntime] { lock.withLock { made } }
    var factory: AgentSessions.Factory {
        { [self] _, _, resume, callback in
            let runtime = CountingRuntime(resume: resume, canResume: canResume, holdsTurns: holdsTurns, callback)
            lock.withLock { made.append(runtime) }
            return runtime
        }
    }
}

private final class ReliabilityLog<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Value] = []
    var values: [Value] { lock.withLock { list } }
    func append(_ value: Value) { lock.withLock { list.append(value) } }
}

/// Idle providers are stopped and started again on demand, retries keep wall-clock time
/// across restarts, and the host hears when agents work.
final class AgentReliabilityTests: XCTestCase {
    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-reliability-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func eventually(timeout: TimeInterval = 5, _ predicate: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Timed out waiting for the condition")
    }

    private func sessions(_ root: URL, _ runtimes: CountingRuntimes, idle: TimeInterval) throws -> AgentSessions {
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path }, idleRuntimeTimeout: idle, factory: runtimes.factory)
        sessions.capturesCheckpoints = false
        return sessions
    }

    func testAnIdleProviderStopsAndTheNextMessageResumesItsConversation() async throws {
        let root = try temporary(), runtimes = CountingRuntimes()
        let sessions = try sessions(root, runtimes, idle: 0.15)
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))
        try await eventually { runtimes.all.first?.stops ?? 0 > 0 }
        let idle = try await sessions.handle(.read(session: id))
        XCTAssertEqual(idle.status, .idle)
        XCTAssertEqual(idle.providerSession, "provider-session")

        _ = try await sessions.handle(.send(session: id, text: "Second", model: nil))
        try await eventually { runtimes.all.count == 2 && runtimes.all.last?.sent == ["Second"] }
        XCTAssertEqual(runtimes.all.last?.resume, "provider-session", "A fresh process resumes the conversation")
    }

    func testAProviderThatCantResumeOrStillWorksIsKept() async throws {
        let root = try temporary(), runtimes = CountingRuntimes()
        runtimes.canResume = false
        let sessions = try sessions(root, runtimes, idle: 0.1)
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "First", model: nil))

        runtimes.canResume = true
        runtimes.holdsTurns = true
        let working = SessionId()
        _ = try await sessions.handle(.create(session: working, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: working, text: "Long job", model: nil))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(runtimes.all.map(\.stops), [0, 0])
    }

    func testTheHostHearsWhenAgentsStartAndStopWorking() async throws {
        let root = try temporary(), runtimes = CountingRuntimes()
        runtimes.holdsTurns = true
        let sessions = try sessions(root, runtimes, idle: 0)
        let changes = ReliabilityLog<Bool>()
        sessions.activeWorkChanged = { changes.append($0) }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: id, text: "Work", model: nil))
        try await eventually { changes.values == [true] }
        sessions.shutdown()
        try await eventually { changes.values == [true, false] }
    }

    func testTheServiceKeepsTheMacAwakeOnlyWhileAgentsWorkAndAsked() throws {
        let root = try temporary()
        let service = try AgentRuntimeService(storageDirectory: root, checkpoints: AgentCheckpointStore(), projectDirectory: { _ in root })
        defer { service.shutdown() }
        XCTAssertFalse(service.sleepAssertion.isHeld)
        service.sessions.activeWorkChanged(true)
        XCTAssertTrue(service.sleepAssertion.isHeld)
        service.keepsMacAwakeWhileWorking = false
        XCTAssertFalse(service.sleepAssertion.isHeld)
        service.keepsMacAwakeWhileWorking = true
        XCTAssertTrue(service.sleepAssertion.isHeld)
        service.sessions.activeWorkChanged(false)
        XCTAssertFalse(service.sleepAssertion.isHeld)
    }

    /// A retry scheduled for a usage limit's reset survives a restart and fires on its own
    /// when the time comes.
    func testAScheduledRetryFiresByItselfAfterARestart() async throws {
        let root = try temporary()
        let repo = try GitTestRepo(commit: true)
        let runtimes = AgentScriptedRuntimes()
        let reset = Date().addingTimeInterval(1)
        let limited = ReliabilityLog<Bool>()
        runtimes.script = { text in
            guard limited.values.isEmpty else { return [.status(.idle)] }
            limited.append(true)
            return [.activity(AgentChatActivity(kind: .rateLimited, resumesAt: reset, message: "Usage limit reached")),
                    .failure("You've hit your usage limit."), .status(.failed)]
        }
        func open() throws -> AgentSessions {
            let sessions = try AgentSessions(root: root, projectDirectory: { _ in repo.path }, idleRuntimeTimeout: 0, factory: runtimes.factory)
            sessions.capturesCheckpoints = false
            return sessions
        }
        var sessions = try open()
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .codex))
        _ = try await sessions.handle(.submit(session: id, prompt: AgentPrompt(text: "build it", model: nil, effort: nil, provider: .codex, planMode: false)))
        var turn: String?
        for _ in 0..<300 {
            let snapshot = try await sessions.handle(.read(session: id))
            if snapshot.status == .failed, let limit = snapshot.turns?.last, limit.rateLimit != nil { turn = limit.userItemID; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        _ = try await sessions.handle(.scheduleRetry(session: id, turn: try XCTUnwrap(turn), enabled: true))
        sessions.shutdown()
        sessions = try open()
        defer { sessions.shutdown() }
        try await eventually { runtimes.all.flatMap(\.sent).filter { $0 == "build it" }.count == 2 }
    }

    func testAnACPErrorSaysWhenItsRateLimitResets() {
        let reset = Date(timeIntervalSince1970: 1_900_000_000)
        let error = AcpError(["code": 429, "message": "RESOURCE_EXHAUSTED",
                              "data": ["details": "Quota exceeded", "resetsAt": reset.timeIntervalSince1970]])
        XCTAssertTrue(error.isRateLimit)
        XCTAssertEqual(error.resetsAt?.timeIntervalSince1970 ?? 0, reset.timeIntervalSince1970, accuracy: 0.5)
        let iso = AcpError(["code": -32001, "message": "Usage limit reached", "data": ["reset_at": "2030-01-01T12:00:00Z"]])
        XCTAssertTrue(iso.isRateLimit)
        XCTAssertNotNil(iso.resetsAt)
        let now = Date()
        XCTAssertEqual(AcpError(["code": 429, "message": "Too many requests", "retryAfter": 30], now: now).resetsAt, now.addingTimeInterval(30))
        XCTAssertFalse(AcpError(["code": -32603, "message": "Internal error"]).isRateLimit)
    }
}
