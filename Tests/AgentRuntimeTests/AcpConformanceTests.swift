import Foundation
import AgentCore
import XCTest
@testable import AgentRuntime

/// Examples from the Agent Client Protocol's own documentation (`docs/protocol/v1/*.mdx`, schema
/// 1.35), kept verbatim, so a change in how AgentKit reads the protocol shows against the spec.
enum AcpSpecExamples {
    /// `elicitation.mdx`, "Form mode".
    static let elicitationForm = """
    {
      "jsonrpc": "2.0",
      "id": 43,
      "method": "elicitation/create",
      "params": {
        "sessionId": "sess_abc123",
        "mode": "form",
        "message": "How should I approach this refactoring?",
        "requestedSchema": {
          "type": "object",
          "properties": {
            "strategy": {
              "type": "string",
              "enum": ["conservative", "balanced", "aggressive"]
            }
          },
          "required": ["strategy"]
        }
      }
    }
    """

    /// `elicitation.mdx`, "URL mode".
    static let elicitationURL = """
    {
      "jsonrpc": "2.0",
      "id": 44,
      "method": "elicitation/create",
      "params": {
        "requestId": 12,
        "mode": "url",
        "elicitationId": "github-oauth-001",
        "url": "https://agent.example.com/connect?elicitationId=github-oauth-001",
        "message": "Please authorize access to your repositories."
      }
    }
    """

    /// `agent-plan.mdx`, "Creating plans".
    static let plan = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "plan",
          "entries": [
            {
              "content": "Analyze the existing codebase structure",
              "priority": "high",
              "status": "pending"
            },
            {
              "content": "Identify components that need refactoring",
              "priority": "high",
              "status": "pending"
            },
            {
              "content": "Create unit tests for critical functions",
              "priority": "medium",
              "status": "pending"
            }
          ]
        }
      }
    }
    """

    /// `agent-plan.mdx`, "Item-based plans".
    static let planUpdateItems = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "plan_update",
          "plan": {
            "type": "items",
            "planId": "plan-1",
            "entries": [
              {
                "content": "Analyze the existing codebase structure",
                "priority": "high",
                "status": "pending"
              }
            ]
          }
        }
      }
    }
    """

    /// `agent-plan.mdx`, "Markdown plans".
    static let planUpdateMarkdown = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "plan_update",
          "plan": {
            "type": "markdown",
            "planId": "implementation-plan",
            "content": "## Steps\\n- [ ] Refactor module\\n- [ ] Add tests",
            "path": "/home/user/project/PLAN.md"
          }
        }
      }
    }
    """

    /// `agent-plan.mdx`, "Removing plans".
    static let planRemoved = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "plan_removed",
          "planId": "plan-1"
        }
      }
    }
    """

    /// `prompt-turn.mdx`, "Session notices".
    static let notice = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "notice",
          "severity": "warning",
          "title": "MCP server unavailable",
          "description": "Continuing without it."
        }
      }
    }
    """

    /// `prompt-turn.mdx`, "Session compaction": started, a summary chunk, then completed.
    static let compactionStarted = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "compaction_update",
          "compactionId": "cmp_001",
          "status": "in_progress"
        }
      }
    }
    """

    static let compactionSummaryChunk = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "compaction_summary_chunk",
          "compactionId": "cmp_001",
          "content": {
            "type": "text",
            "text": "## Retained context\\n\\n"
          }
        }
      }
    }
    """

    static let compactionCompleted = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "compaction_update",
          "compactionId": "cmp_001",
          "status": "completed",
          "summary": [
            {
              "type": "text",
              "text": "## Retained context\\n\\nThe user is updating the ACP schema."
            }
          ]
        }
      }
    }
    """

    /// `session-list.mdx`, "Updating session metadata".
    static let sessionInfoUpdate = """
    {
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "sess_abc123def456",
        "update": {
          "sessionUpdate": "session_info_update",
          "title": "Implement user authentication",
          "_meta": {
            "tags": ["feature", "auth"],
            "priority": "high"
          }
        }
      }
    }
    """

    /// `tool-calls.mdx`, "Diffs": a content block a permission request's tool call carries.
    static let diff = """
    {
      "type": "diff",
      "path": "/home/user/project/src/config.json",
      "oldText": "{\\n  \\"debug\\": false\\n}",
      "newText": "{\\n  \\"debug\\": true\\n}"
    }
    """

    /// One line of JSON for the fake agent to print: the example without its layout.
    static func line(_ json: String) throws -> String {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
        let line = String(decoding: data, as: UTF8.self)
        guard !line.contains("'") else { throw AgentRuntimeError("a fixture line can't hold a single quote") }
        return line
    }

    static func emit(_ json: String) throws -> String { "emit '\(try line(json))'" }
}

/// The ACP runtime against a scripted agent that sends the protocol's own examples.
final class AcpConformanceTests: XCTestCase {
    private var fixture: AgentRuntimeFixture?

    override func tearDown() {
        fixture?.remove()
        fixture = nil
        super.tearDown()
    }

    private func runtime(_ body: String, provider: AgentChatProvider = .openCode, resume: String? = nil,
                         recorder: AgentRuntimeRecorder) throws -> (AcpAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        self.fixture = fixture
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: [fixture.script.path, fixture.log.path], environment: AgentProcess.environment())
        let runtime = AcpAgentRuntime(provider: provider, directory: fixture.directory.path, resumeSession: resume,
                                      launch: launch, requestTimeout: 30, onEvent: { recorder.receive($0) })
        return (runtime, fixture)
    }

    /// Returns as soon as `condition` holds; the deadline only bounds a hang, so a loaded
    /// machine running many test processes can't fail a test that would pass.
    private func wait(for recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static let initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}}'"#

    private static func session(_ id: String) -> String {
        #"emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":""# + id + #""}}'"#
    }

    private static func update(_ session: String, _ body: String) -> String {
        #"emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":""# + session + #"","update":"# + body + "}}'"
    }

    private static func replies(_ fixture: AgentRuntimeFixture) throws -> [[String: Any]] {
        try fixture.messages().filter { $0["method"] == nil }
    }

    // MARK: Initialization and session updates

    func testInitializeAdvertisesWhatAgentKitHandlesAndTheSessionUpdatesItReceives() async throws {
        let recorder = AgentRuntimeRecorder()
        let titles = SeenTitles()
        recorder.observe = { if case .sessionTitle(let title) = $0 { titles.append(title) } }
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"sessionCapabilities":{"systemPrompt":{},"resume":null}}}}'
        take
        \(Self.session("sess_abc123def456"))
        take
        \(try AcpSpecExamples.emit(AcpSpecExamples.plan))
        \(try AcpSpecExamples.emit(AcpSpecExamples.planUpdateItems))
        \(try AcpSpecExamples.emit(AcpSpecExamples.planUpdateMarkdown))
        \(try AcpSpecExamples.emit(AcpSpecExamples.notice))
        \(try AcpSpecExamples.emit(AcpSpecExamples.compactionStarted))
        \(try AcpSpecExamples.emit(AcpSpecExamples.compactionSummaryChunk))
        \(try AcpSpecExamples.emit(AcpSpecExamples.compactionCompleted))
        \(try AcpSpecExamples.emit(AcpSpecExamples.sessionInfoUpdate))
        \(try AcpSpecExamples.emit(AcpSpecExamples.planRemoved))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        \(try AcpSpecExamples.emit(AcpSpecExamples.notice))
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess_abc123def456","update":{"sessionUpdate":"session_info_update","title":null}}}'
        hold
        """, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in a host app."))
        try await runtime.send(text: "Refactor it", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { titles.values.count == 2 }

        let sent = try fixture.messages()
        let capabilities = try XCTUnwrap((sent[0]["params"] as? [String: Any])?["clientCapabilities"] as? [String: Any])
        let session = try XCTUnwrap(capabilities["session"] as? [String: Any])
        XCTAssertNotNil(session["notices"] as? [String: Any])
        XCTAssertNotNil(session["compaction"] as? [String: Any])
        XCTAssertNil(session["configOptions"], "boolean options have no control yet, so they aren't advertised")
        XCTAssertNotNil(capabilities["plan"] as? [String: Any])
        XCTAssertNotNil((capabilities["elicitation"] as? [String: Any])?["form"] as? [String: Any])
        XCTAssertNil((capabilities["elicitation"] as? [String: Any])?["url"], "URL elicitations aren't handled")
        XCTAssertNil(capabilities["subagents"])

        let newSession = try XCTUnwrap(sent[1]["params"] as? [String: Any])
        let systemPrompt = try XCTUnwrap(newSession["systemPrompt"] as? [String: Any])
        XCTAssertEqual(systemPrompt["mode"] as? String, "append")
        XCTAssertEqual(systemPrompt["content"] as? [[String: String]], [["type": "text", "text": "You run in a host app."]])
        let prompt = try XCTUnwrap((sent[2]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 1, "the instructions went as the system prompt, not in the first prompt")

        let items = recorder.transcript
        let legacy = try XCTUnwrap(items.values.first { $0.id.hasPrefix("turn-plan:") })
        XCTAssertTrue(legacy.detail?.contains("\"priority\":\"medium\"") == true, "\(legacy.detail ?? "")")
        let removed = try XCTUnwrap(items["acp-plan:plan-1"])
        XCTAssertEqual(removed.workContext?.itemType, "todo_list")
        XCTAssertEqual(removed.workContext?.planStatus, "superseded", "plan_removed retires the plan with that ID")
        let markdown = try XCTUnwrap(items["acp-plan:implementation-plan"])
        XCTAssertEqual(markdown.workContext?.itemType, "proposed_plan")
        XCTAssertEqual(markdown.workContext?.planStatus, "active")
        XCTAssertEqual(markdown.detail, "## Steps\n- [ ] Refactor module\n- [ ] Add tests")

        let notices = items.values.filter { $0.kind == .notice }
        XCTAssertEqual(notices.count, 2, "a notice shows during a turn and between turns")
        XCTAssertTrue(notices.allSatisfy { $0.text == "MCP server unavailable: Continuing without it." && $0.workContext?.sourceStatus == "warning" })
        let compaction = try XCTUnwrap(items["acp-compaction:cmp_001"])
        XCTAssertTrue(compaction.isComplete)
        XCTAssertEqual(compaction.text, "Context compacted")
        XCTAssertEqual(compaction.detail, "## Retained context\n\nThe user is updating the ACP schema.", "a summary replaces the streamed chunks")
        XCTAssertEqual(titles.values, ["Implement user authentication", nil])
        XCTAssertEqual(recorder.statuses, [.working, .idle], "a notice between turns doesn't begin one")
    }

    func testLoadingASessionSendsTheSystemPromptAgain() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"systemPrompt":{}}}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, resume: "ses-old", recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in a host app."))
        try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent[1]["method"] as? String, "session/load")
        let systemPrompt = try XCTUnwrap((sent[1]["params"] as? [String: Any])?["systemPrompt"] as? [String: Any])
        XCTAssertEqual(systemPrompt["mode"] as? String, "append")
    }

    func testAnAgentThatSpeaksAnotherProtocolVersionFailsClearly() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2,"agentCapabilities":{}}}'
        hold
        """, recorder: recorder)
        do {
            try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
            XCTFail("AgentKit can't speak another protocol version")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("version 2"), error.localizedDescription)
        }
        XCTAssertEqual(recorder.statuses.last, .failed)
    }

    // MARK: Elicitation

    func testElicitationCreateIsAnsweredAndAnUnadvertisedModeIsRefused() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("sess_abc123"))
        take
        \(try AcpSpecExamples.emit(AcpSpecExamples.elicitationForm))
        take
        \(try AcpSpecExamples.emit(AcpSpecExamples.elicitationURL))
        take
        emit '{"jsonrpc":"2.0","method":"elicitation/complete","params":{"elicitationId":"github-oauth-001"}}'
        emit '{"jsonrpc":"2.0","id":45,"method":"elicitation/create","params":{"sessionId":"sess_abc123","toolCallId":"call_001","mode":"form","message":"Go ahead?","requestedSchema":{"type":"object","properties":{}}}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Refactor it", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-elicitation:43"] != nil }
        let form = try XCTUnwrap(recorder.transcript["acp-elicitation:43"])
        XCTAssertEqual(form.text, "How should I approach this refactoring?")
        XCTAssertEqual(form.interaction?.method, "elicitation/create")
        XCTAssertEqual(form.questionnaire?.questions.first?.id, "strategy")
        try await runtime.decide(request: "acp-elicitation:43", decision: "accept", answers: ["strategy": ["balanced"]])

        try await wait(for: recorder) { recorder.transcript["acp-elicitation:45"] != nil }
        let scoped = try XCTUnwrap(recorder.transcript["acp-elicitation:45"])
        XCTAssertEqual(scoped.interaction?.toolItemID, "acp-tool:call_001", "a tool call's elicitation names its tool row")
        XCTAssertNil(recorder.transcript["acp-elicitation:44"], "a URL elicitation never shows a card")
        try await runtime.decide(request: "acp-elicitation:45", decision: "accept", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }

        let replies = try Self.replies(fixture)
        XCTAssertEqual(replies.map { $0["id"] as? Int }, [43, 44, 45], "the completion notification gets no reply")
        let accepted = try XCTUnwrap(replies[0]["result"] as? [String: Any])
        XCTAssertEqual(accepted["action"] as? String, "accept")
        XCTAssertEqual(accepted["content"] as? [String: String], ["strategy": "balanced"])
        XCTAssertEqual((replies[1]["error"] as? [String: Any])?["code"] as? Int, -32602, "a mode AgentKit didn't advertise is invalid params")
        XCTAssertEqual((replies[2]["result"] as? [String: Any])?["action"] as? String, "accept")
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
    }

    // MARK: Permissions

    func testPlainDenyRejectsOnceWhateverTheOrderAndPermissionCardsCarryTheDiff() async throws {
        let recorder = AgentRuntimeRecorder()
        let diff = try AcpSpecExamples.line(AcpSpecExamples.diff)
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("sess_abc123def456"))
        take
        emit '{"jsonrpc":"2.0","id":5,"method":"session/request_permission","params":{"sessionId":"sess_abc123def456","toolCall":{"toolCallId":"call_001","title":"Edit config.json","kind":"edit","content":[\(diff)]},"options":[{"optionId":"reject-always","name":"Never","kind":"reject_always"},{"optionId":"reject-once","name":"Reject","kind":"reject_once"},{"optionId":"allow-always","name":"Always","kind":"allow_always"},{"optionId":"allow-once","name":"Allow once","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":6,"method":"session/request_permission","params":{"sessionId":"sess_abc123def456","toolCall":{"toolCallId":"call_002","title":"rm -rf build","kind":"execute"},"options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"},{"optionId":"reject-always","name":"Never","kind":"reject_always"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"sess_abc123def456","toolCall":{"toolCallId":"call_003","title":"curl","kind":"execute"},"options":[{"optionId":"allow-once","name":"Allow once","kind":"allow_once"}]}}'
        emit '{"jsonrpc":"2.0","method":"$/cancel_request","params":{"requestId":7}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Turn debugging on", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:5"] != nil }
        let edit = try XCTUnwrap(recorder.transcript["acp-permission:5"]?.interaction)
        XCTAssertEqual(edit.decisions.map(\.kind), [.declineAlways, .decline, .allowSession, .allowOnce])
        XCTAssertEqual(edit.toolItemID, "acp-tool:call_001")
        let change = try XCTUnwrap(edit.fileChanges?.first)
        XCTAssertEqual(change.path, "/home/user/project/src/config.json")
        XCTAssertEqual(change.diff, "-{\n-  \"debug\": false\n-}\n+{\n+  \"debug\": true\n+}")
        XCTAssertEqual(change.kind, "update")
        XCTAssertNoThrow(try edit.validate())
        try await runtime.approve(request: "acp-permission:5", allow: false)

        try await wait(for: recorder) { recorder.transcript["acp-permission:6"] != nil }
        try await runtime.approve(request: "acp-permission:6", allow: false)

        try await wait(for: recorder) { recorder.transcript["acp-permission:7"]?.isComplete == true }
        let withdrawn = try XCTUnwrap(recorder.transcript["acp-permission:7"])
        XCTAssertEqual(withdrawn.interaction?.outcome, .expired, "the agent withdrew it with $/cancel_request")
        try await wait(for: recorder) { recorder.statuses.last == .idle }

        let replies = try Self.replies(fixture)
        XCTAssertEqual(replies.map { $0["id"] as? Int }, [5, 6, 7])
        XCTAssertEqual((replies[0]["result"] as? [String: Any])?["outcome"] as? [String: String],
                       ["outcome": "selected", "optionId": "reject-once"], "Deny never rejects for good")
        XCTAssertEqual((replies[1]["result"] as? [String: Any])?["outcome"] as? [String: String], ["outcome": "cancelled"],
                       "with only a lasting rejection offered, Deny refuses this call alone")
        XCTAssertEqual(recorder.transcript["acp-permission:6"]?.text, "Declined")
        XCTAssertEqual((replies[2]["error"] as? [String: Any])?["code"] as? Int, -32800)
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
    }

    // MARK: Turns

    func testAToolUpdateAfterAStoppedTurnDoesNotStartAPhantomTurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call","toolCallId":"call-1","title":"npm test","kind":"execute","status":"in_progress"}"#))
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"failed"}"#))
        \(Self.update("ses-1", #"{"sessionUpdate":"usage_update","used":10,"size":100}"#))
        hold
        """, recorder: recorder)
        runtime.cancelGrace = 0
        try await runtime.send(text: "Run the tests", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-tool:call-1"] != nil }
        try await runtime.interrupt()
        try await wait(for: recorder) { !recorder.contextUsage.isEmpty }
        XCTAssertEqual(recorder.statuses, [.working, .idle], "the stopped tool's late update is the stopped turn's, not new work")
        XCTAssertEqual(recorder.transcript["acp-tool:call-1"]?.tool?.status, .interrupted)
    }

    func testTextTrailingAStoppedPromptDoesNotStartAPhantomTurn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'
        \(Self.update("ses-1", #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"...and then"}}"#))
        \(Self.update("ses-1", #"{"sessionUpdate":"usage_update","used":10,"size":100}"#))
        hold
        """, recorder: recorder)
        try await runtime.send(text: "Write an essay", model: nil, reasoningEffort: nil)
        try await runtime.interrupt()
        try await wait(for: recorder) { !recorder.contextUsage.isEmpty }
        XCTAssertEqual(recorder.statuses, [.working, .idle])
        XCTAssertFalse(recorder.transcript.values.contains { $0.kind == .assistant })
    }

    func testStoppingWhileTheSessionOpensEndsTheTurnAndOpensWithoutPrompting() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        sleep 1
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        let send = Task { try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil) }
        try await wait(for: recorder) { (try? fixture.messages().count) == 1 }
        try await runtime.interrupt()
        try await send.value
        XCTAssertEqual(recorder.statuses, [.working, .idle], "the stop takes effect at once")

        try await wait(for: recorder) { recorder.sessions == ["ses-1"] }
        XCTAssertEqual(try fixture.messages().map { $0["method"] as? String }, ["initialize", "session/new"],
                       "the session opened, but the stopped prompt never went")
        try await runtime.send(text: "Hello again", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.count == 4 }
        XCTAssertEqual(recorder.statuses, [.working, .idle, .working, .idle])
        XCTAssertEqual(try fixture.messages().last?["method"] as? String, "session/prompt")
    }

    func testATurnErrorEndsTheTurnAndKeepsTheAgentRunning() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        emit '{"jsonrpc":"2.0","id":3,"error":{"code":-32603,"message":"Internal error","data":{"details":"model overloaded"}}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        // Without automatic retries, which `AgentReplayTests` covers.
        runtime.promptRetryDelays = []
        try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertTrue(recorder.runtimeFailures.isEmpty, "\(recorder.failures)")
        // Reported as the turn's failure, typed, so the conversation records the turn failed.
        let failure = try XCTUnwrap(recorder.turnFailures.first)
        XCTAssertEqual(failure.kind, .overloaded)
        XCTAssertEqual(failure.detail, "Internal error: model overloaded")
        XCTAssertEqual(failure.code, "-32603")

        try await runtime.send(text: "Try again", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.count == 4 }
        XCTAssertEqual(recorder.statuses, [.working, .idle, .working, .idle])
        XCTAssertEqual(try fixture.messages().compactMap { $0["method"] as? String },
                       ["initialize", "session/new", "session/prompt", "session/prompt"], "the same process takes the next prompt")
    }

    func testASilentPromptGetsANoticeFirstAndIsStoppedOnlyAtTheHardLimit() async throws {
        let quiet = AgentRuntimeRecorder()
        let (stuck, stuckFixture) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        \(Self.update("ses-1", #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Thinking"}}"#))
        hold
        """, recorder: quiet)
        // The notice comes after 0.2 s of silence; the stop only 15 times later.
        var launch = AgentLaunch()
        launch.stallLimits = AgentStallLimits(noticeAfter: 0.2, noticeAfterWhileToolsRun: 60, stopAfter: 3, stopAfterWhileToolsRun: nil)
        stuck.prepare(launch)
        try await stuck.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(for: quiet) { quiet.transcript.values.contains { $0.kind == .notice && $0.text.contains("hasn't responded") } }
        XCTAssertTrue(quiet.failures.isEmpty, "the notice leaves the turn running: \(quiet.failures)")
        XCTAssertEqual(quiet.statuses.last, .working)
        let notices = quiet.transcript.values.filter { $0.text.contains("hasn't responded") }
        XCTAssertEqual(notices.count, 1, "one notice per silence")
        XCTAssertTrue(notices.first?.text.contains("press Stop") == true, notices.first?.text ?? "")
        try await wait(for: quiet) { quiet.statuses.last == .failed }
        XCTAssertTrue(quiet.failures.first?.contains("stopped responding") == true, "\(quiet.failures)")
        XCTAssertEqual(quiet.transcript.values.filter { $0.text.contains("hasn't responded") }.count, 1)
        stuckFixture.remove()

        let busy = AgentRuntimeRecorder()
        let (working, _) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        \(Self.update("ses-1", #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"One"}}"#))
        sleep 0.1
        \(Self.update("ses-1", #"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":" two"}}"#))
        sleep 0.1
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call","toolCallId":"build","title":"Build","kind":"other","status":"in_progress"}"#))
        sleep 0.3
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call_update","toolCallId":"build","status":"completed"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: busy)
        // Gaps of 0.1 s between words against a 10 s limit, and a 0.3 s tool against 60 s: far
        // apart, so a loaded machine slow to run the script's steps never reads as a stall.
        working.stallLimits = AgentStallLimits(noticeAfter: 10, noticeAfterWhileToolsRun: 60, stopAfter: 15, stopAfterWhileToolsRun: nil)
        try await working.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(for: busy) { busy.statuses.last == .idle }
        XCTAssertTrue(busy.failures.isEmpty, "a turn that keeps talking, or runs a tool, isn't stuck: \(busy.failures)")
        XCTAssertFalse(busy.transcript.values.contains { $0.text.contains("hasn't responded") })
        XCTAssertEqual(busy.statuses, [.working, .idle])
    }

    func testStallDurationsReadAsWordsAndLongToolsAreNeverStoppedByDefault() {
        XCTAssertEqual(AcpAgentRuntime.duration(60), "a minute")
        XCTAssertEqual(AcpAgentRuntime.duration(600), "10 minutes")
        XCTAssertEqual(AcpAgentRuntime.duration(3600), "an hour")
        XCTAssertEqual(AcpAgentRuntime.duration(7200), "2 hours")
        XCTAssertNil(AgentStallLimits().stopAfterWhileToolsRun)
        XCTAssertEqual(AgentStallLimits().noticeAfter, 600)
    }

    func testAToolCallIDReusedInALaterTurnGetsItsOwnItemAndUpdates() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        \(Self.session("ses-1"))
        take
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call","toolCallId":"call_0","title":"List files","kind":"read","status":"in_progress"}"#))
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call_update","toolCallId":"call_0","status":"completed"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call","toolCallId":"call_0","title":"Run tests","kind":"execute","status":"in_progress"}"#))
        \(Self.update("ses-1", #"{"sessionUpdate":"tool_call_update","toolCallId":"call_0","status":"failed"}"#))
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.send(text: "One", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.count == 2 }
        try await runtime.send(text: "Two", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.count == 4 }
        let tools = recorder.transcript.values.filter { $0.tool != nil }
        XCTAssertEqual(tools.count, 2, "each turn's call has an item of its own: \(tools.map(\.id))")
        let first = try XCTUnwrap(tools.first { $0.id == "acp-tool:call_0" })
        let second = try XCTUnwrap(tools.first { $0.id != "acp-tool:call_0" })
        XCTAssertEqual(first.text, "List files", "the earlier card stays as it was")
        XCTAssertEqual(first.tool?.status, .completed)
        XCTAssertEqual(second.text, "Run tests")
        XCTAssertEqual(second.tool?.status, .failed, "the later call's updates reach it")
    }
}

/// Session titles a test saw, in order.
private final class SeenTitles: @unchecked Sendable {
    private let lock = NSLock()
    private var titles: [String?] = []
    func append(_ title: String?) { lock.withLock { titles.append(title) } }
    var values: [String?] { lock.withLock { titles } }
}

final class AgentTitlesRecordTests: XCTestCase {
    func testATitleTheProviderReportsIsKeptForItsSession() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-titles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let history = AgentHistory(claude: root.appendingPathComponent("claude"), codex: root.appendingPathComponent("codex"))
        let titles = AgentTitles(history: history)
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .openCode)
        titles.record("Untracked", for: snapshot)
        XCTAssertNil(titles.title(for: snapshot, directory: root.path), "a conversation without a provider session has no title")
        snapshot.providerSession = "ses-1"
        titles.record("Implement user authentication", for: snapshot)
        XCTAssertEqual(titles.title(for: snapshot, directory: root.path), "Implement user authentication")
        titles.record(nil, for: snapshot)
        XCTAssertNil(titles.title(for: snapshot, directory: root.path))
    }
}

final class AgentApprovalRequestCompatibilityTests: XCTestCase {
    func testARequestSavedBeforeDiffPreviewsDecodesAndANewOneRoundTrips() throws {
        let saved = Data(#"{"method":"session/request_permission","decisions":[{"id":"no","kind":"decline","label":"Reject"}]}"#.utf8)
        let old = try JSONDecoder().decode(AgentApprovalRequest.self, from: saved)
        XCTAssertNil(old.fileChanges)
        XCTAssertNil(old.toolItemID)

        let request = AgentApprovalRequest(decisions: [.init(id: "never", kind: .declineAlways, label: "Never")],
                                           toolItemID: "acp-tool:call_001",
                                           fileChanges: [.init(path: "/tmp/a.json", diff: "-a\n+b", kind: "update")])
        XCTAssertNoThrow(try request.validate())
        let decoded = try JSONDecoder().decode(AgentApprovalRequest.self, from: try JSONEncoder().encode(request))
        XCTAssertEqual(decoded, request)
        XCTAssertFalse(AgentApprovalDecision.Kind.declineAlways.allows)
        XCTAssertGreaterThan(request.transcriptByteCount, AgentApprovalRequest(decisions: request.decisions).transcriptByteCount)
    }
}
