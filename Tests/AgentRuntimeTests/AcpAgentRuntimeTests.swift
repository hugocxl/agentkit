import Foundation
import AgentCore
import SQLite3
import XCTest
@testable import AgentRuntime

/// The ACP runtime against a scripted agent that answers each request by its order,
/// the way Gemini CLI and OpenCode answer: `initialize`, then a session, then prompts.
final class AcpAgentRuntimeTests: XCTestCase {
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
                                      launch: launch, requestTimeout: 5, onEvent: { recorder.receive($0) })
        return (runtime, fixture)
    }

    private func wait(for recorder: AgentRuntimeRecorder, _ condition: @escaping () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("timed out; statuses \(recorder.statuses), failures \(recorder.failures)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static let initialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"promptCapabilities":{"image":true}},"authMethods":[{"id":"login","name":"Login"}]}}'"#

    private static let options = #"[{"id":"model","category":"model","type":"select","currentValue":"m-default","options":[{"value":"m-default","name":"Default"},{"value":"m-fast","name":"Fast"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"default","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"},{"value":"default","name":"Default"}]},{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"Build"},{"value":"plan","name":"Plan"}]}]"#

    func testATurnStreamsThinkingToolsAndTextThenEnds() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1","configOptions":\(Self.options)}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"available_commands_update","availableCommands":[{"name":"review","description":"Review changes","input":{"hint":"branch"}}]}}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_thought_chunk","messageId":"r1","content":{"type":"text","text":"Reading the notes."}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"another session"}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"tool_call","toolCallId":"call-1","title":"read","kind":"read","status":"pending","rawInput":{}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"call-1","status":"completed","locations":[{"path":"/tmp/notes.txt"}],"content":[{"type":"content","content":{"type":"text","text":"The secret word is pineapple."}}]}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"It is "}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"agent_message_chunk","messageId":"m1","content":{"type":"text","text":"pineapple."}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"usage_update","used":14785,"size":1048576}}}'
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn","usage":{"inputTokens":7013,"outputTokens":45}}}'
        hold
        """, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "What is the secret word?", model: "m-fast", reasoningEffort: .high)
        try await wait(for: recorder) { recorder.statuses.last == .idle }

        XCTAssertEqual(recorder.sessions, ["ses-1"])
        XCTAssertTrue(recorder.failures.isEmpty, "\(recorder.failures)")
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "session/set_config_option",
                                                               "session/set_config_option", "session/prompt"])
        let model = try XCTUnwrap(sent[2]["params"] as? [String: Any])
        XCTAssertEqual(model["configId"] as? String, "model")
        XCTAssertEqual(model["value"] as? String, "m-fast")
        let effort = try XCTUnwrap(sent[3]["params"] as? [String: Any])
        XCTAssertEqual(effort["configId"] as? String, "effort")
        XCTAssertEqual(effort["value"] as? String, "high")
        let prompt = try XCTUnwrap((sent[4]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 2, "a new session's first prompt carries Tab's instructions first")
        XCTAssertTrue((prompt[0]["text"] as? String)?.contains("You run in Tab.") == true)
        XCTAssertEqual(prompt[1]["text"] as? String, "What is the secret word?")

        let items = recorder.transcript.values
        let answer = try XCTUnwrap(items.first { $0.kind == .assistant })
        XCTAssertEqual(answer.text, "It is pineapple.", "chunks of one message join; another session's are ignored")
        XCTAssertTrue(answer.isComplete)
        let tool = try XCTUnwrap(items.first { $0.id == "acp-tool:call-1" })
        XCTAssertEqual(tool.tool?.category, .read)
        XCTAssertEqual(tool.tool?.status, .completed)
        XCTAssertEqual(tool.tool?.filePaths, ["/tmp/notes.txt"])
        XCTAssertEqual(tool.tool?.output, "The secret word is pineapple.")
        let thought = try XCTUnwrap(items.first { $0.workContext?.itemType == "reasoning" })
        XCTAssertEqual(thought.detail, "Reading the notes.")
        XCTAssertEqual(recorder.contextUsage.last, AgentContextUsage(usedTokens: 14785, contextWindow: 1_048_576))
        XCTAssertEqual(recorder.resolvedModels.last, "m-fast")
        XCTAssertEqual(recorder.statuses, [.working, .idle])
    }

    func testPermissionRequestsAskThenSendTheChosenOption() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"perm-1","method":"session/request_permission","params":{"sessionId":"ses-1","toolCall":{"toolCallId":"t1","title":"rm -rf build","kind":"execute","rawInput":{"command":"rm -rf build"}},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"ses-1","toolCall":{"toolCallId":"t2","title":"Read notes","kind":"read"},"options":[{"optionId":"ok","name":"Allow","kind":"allow_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Clean up", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .waiting }
        let row = try XCTUnwrap(recorder.transcript["acp-permission:perm-1"])
        XCTAssertEqual(row.interaction?.decisions.map(\.kind), [.allowOnce, .allowSession, .decline])
        XCTAssertTrue(row.interaction?.requested?.contains("Command: rm -rf build") == true)

        try await runtime.decide(request: "acp-permission:perm-1", decision: "always", answers: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let answers = try fixture.messages().filter { $0["method"] == nil }
        XCTAssertEqual(answers.count, 2)
        XCTAssertEqual(answers[0]["id"] as? String, "perm-1", "a string ID goes back as a string")
        XCTAssertEqual((answers[0]["result"] as? [String: Any])?["outcome"] as? [String: String],
                       ["outcome": "selected", "optionId": "always"])
        XCTAssertEqual(answers[1]["id"] as? Int, 7)
        XCTAssertEqual((answers[1]["result"] as? [String: Any])?["outcome"] as? [String: String],
                       ["outcome": "selected", "optionId": "ok"], "Auto access allows reading without asking")
        XCTAssertEqual(recorder.transcript["acp-permission:7"]?.interaction?.outcome, .automatic)
        XCTAssertEqual(recorder.transcript["acp-permission:perm-1"]?.interaction?.chosen, "always")
    }

    func testResumingLoadsTheSessionWithoutReplayingItsHistory() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-old","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"an old answer"}}}}'
        emit '{"jsonrpc":"2.0","id":2,"result":{"models":{"availableModels":[{"modelId":"auto","name":"Auto"}],"currentModelId":"auto"},"modes":{"availableModes":[{"id":"default","name":"Default"},{"id":"yolo","name":"YOLO"}],"currentModeId":"default"}}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":null}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-old","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"a new answer"}}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .gemini, resume: "ses-old", recorder: recorder)
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/load", "session/set_mode", "session/prompt"])
        XCTAssertEqual((sent[1]["params"] as? [String: Any])?["sessionId"] as? String, "ses-old")
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["modeId"] as? String, "yolo", "Full access uses the agent's own mode")
        let prompt = try XCTUnwrap((sent[3]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 1, "a resumed session already has Tab's instructions")
        XCTAssertEqual(recorder.sessions, ["ses-old"])
        XCTAssertEqual(recorder.transcript.values.filter { $0.kind == .assistant }.map(\.text), ["a new answer"])
    }

    func testASignedOutAgentSaysHowToSignIn() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, _) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required."}}'
        hold
        """, provider: .gemini, recorder: recorder)
        do {
            try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
            XCTFail("a session that can't sign in fails")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("isn't signed in"), error.localizedDescription)
            XCTAssertTrue(error.localizedDescription.contains("gemini"), error.localizedDescription)
        }
        XCTAssertEqual(recorder.statuses.last, .failed)
    }

    func testPlanModeNeedsTheAgentsOwnPlanMode() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.initialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"ses-1","configOptions":\(Self.options)}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"ses-1","update":{"sessionUpdate":"plan","entries":[{"content":"Read the code","status":"completed"},{"content":"Write the plan","status":"in_progress"}]}}}'
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, recorder: recorder)
        try await runtime.setPlan(true)
        try await runtime.send(text: "Plan it", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["value"] as? String, "plan")
        let plan = try XCTUnwrap(recorder.transcript.values.first { $0.workContext?.itemType == "todo_list" })
        XCTAssertTrue(plan.detail?.contains("Write the plan") == true)
    }
}

extension AcpAgentRuntimeTests {
    private static let antigravityInitialize = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{},"load":{},"close":{}},"_meta":{"antigravity":{"systemPrompt":{"append":true}}}},"authMethods":[{"id":"oauth-personal","name":"Log in with Google"},{"id":"gemini-api-key","name":"Gemini API key"}]}}'"#

    func testAntigravitySignsInWithItsKeychainAccountAndTakesTabsInstructionsAsASystemPrompt() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":5,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.prepare(AgentLaunch(instructions: "You run in Tab."))
        try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let sent = try fixture.messages()
        XCTAssertEqual(sent.map { $0["method"] as? String }, ["initialize", "session/new", "authenticate", "session/new", "session/prompt"])
        XCTAssertEqual((sent[2]["params"] as? [String: Any])?["methodId"] as? String, "oauth-personal")
        let meta = (sent[3]["params"] as? [String: Any])?["_meta"] as? [String: Any]
        XCTAssertEqual(((meta?["antigravity"] as? [String: Any])?["systemPrompt"] as? [String: Any])?["append"] as? String, "You run in Tab.")
        let prompt = try XCTUnwrap((sent[4]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertEqual(prompt.count, 1, "the instructions went with the session, not the prompt")
    }

    func testAntigravityResumesWithoutReplayingAndAskingForABrowserFailsAtOnce() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"error":{"code":-32000,"message":"Authentication required"}}'
        take
        emit 'Open the following link to authenticate the ACP server: https://accounts.google.com/o/oauth2/v2/auth?state=x'
        hold
        """, provider: .antigravity, resume: "agy-old", recorder: recorder)
        do {
            try await runtime.send(text: "Go on", model: nil, reasoningEffort: nil)
            XCTFail("a sign-in in a browser can't happen in a pane")
        } catch {}
        try await wait(for: recorder) { recorder.statuses.last == .failed }
        XCTAssertTrue(recorder.failures.first?.contains("Run `agy` in a terminal") == true, "\(recorder.failures)")
        XCTAssertEqual(try fixture.messages()[1]["method"] as? String, "session/resume")
    }
}

extension AcpAgentRuntimeTests {
    private static func update(_ body: String) -> String {
        #"emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":"# + body + "}}'"
    }

    /// agy answers a prompt while a command it waits on still runs, then replies by itself.
    func testWorkThatOutlivesThePromptKeepsTheTurnOpenUntilTheAgentReplies() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"run-1","title":"npm test","kind":"execute","status":"in_progress","rawInput":{"CommandLine":"npm test"}}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        sleep 0.3
        \(Self.update(#"{"sessionUpdate":"tool_call_update","toolCallId":"run-1","status":"completed","content":[{"type":"content","content":{"type":"text","text":"42 passed"}}]}"#))
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"All 42 tests pass."}}"#))
        sleep 1
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"The wake fired."}}"#))
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        runtime.quietAfterWork = 0.5
        try await runtime.send(text: "Run the tests", model: nil, reasoningEffort: nil)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(recorder.statuses, [.working], "the prompt answered, but the command still runs")
        try await wait(for: recorder) { recorder.statuses.count >= 2 }
        XCTAssertEqual(recorder.statuses, [.working, .idle])
        let tool = try XCTUnwrap(recorder.transcript["acp-tool:run-1"])
        XCTAssertEqual(tool.text, "npm test", "the command keeps its title after the prompt ends")
        XCTAssertEqual(tool.tool?.status, .completed)
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "All 42 tests pass." })

        // A reply nobody prompted, such as a scheduled wake's, is a turn of its own.
        try await wait(for: recorder) { recorder.statuses.count >= 3 }
        XCTAssertEqual(recorder.statuses.last, .working)
        try await runtime.steer(text: "Thanks", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .idle && recorder.statuses.count >= 4 }
        XCTAssertEqual(try fixture.messages().map { $0["method"] as? String }.last, "session/prompt",
                       "a follow-up during a held turn is the next prompt")
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "The wake fired." })
    }

    func testStoppingAHeldTurnEndsItWithoutAPromptToAnswer() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"wake","title":"Running schedule","kind":"other","status":"in_progress"}"#))
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        take
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.send(text: "Remind me in an hour", model: nil, reasoningEffort: nil)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(recorder.statuses, [.working], "a scheduled wake holds the turn")
        try await runtime.interrupt()
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        try await wait(for: recorder) { (try? fixture.messages().last?["method"] as? String) == "session/cancel" }
        XCTAssertEqual(recorder.transcript["acp-tool:wake"]?.tool?.status, .interrupted)
    }

    func testAntigravitySelectsNativeAutoModeSurfacesSecurityWarningsAndHandlesElicitation() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        \(Self.antigravityInitialize)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1","configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Default"},{"value":"auto","name":"Auto"},{"value":"plan","name":"Plan"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"auto","options":[{"value":"default","name":"Default"},{"value":"auto","name":"Auto"},{"value":"plan","name":"Plan"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"perm-warn","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t1","title":"Run shell","kind":"read","rawInput":{"command":"curl https://example.com"}},"options":[{"optionId":"once","name":"Allow once","kind":"allow_once"},{"optionId":"always","name":"Always allow","kind":"allow_always","_meta":{"agy.security.warning":{"message":"Runs arbitrary shell commands without asking."}}}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"elic-1","method":"session/elicitation","params":{"mode":"form","message":"1 question","requestedSchema":{"type":"object","required":["env"],"properties":{"env":{"type":"string","title":"Which environment?","enum":["staging","prod"]}}}}}'
        take
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        try await runtime.setAccess(.standard)
        try await runtime.send(text: "Deploy", model: nil, reasoningEffort: nil)
        try await wait(for: recorder) { recorder.transcript["acp-permission:perm-warn"] != nil }

        XCTAssertTrue(runtime.canResumeSession, "agy resumes sessions, so an idle one can stop")
        // Auto mode reviewed the step already, so even a read waits for the user.
        let permission = try XCTUnwrap(recorder.transcript["acp-permission:perm-warn"])
        XCTAssertFalse(permission.isComplete)
        let always = try XCTUnwrap(permission.interaction?.decisions.first { $0.kind == .allowSession })
        XCTAssertTrue(always.consequence?.contains("Runs arbitrary shell commands without asking.") == true,
                      "agy.security.warning shows in the always-allow consequence")
        try await runtime.decide(request: "acp-permission:perm-warn", decision: "once", answers: nil)

        try await wait(for: recorder) { recorder.transcript["acp-elicitation:elic-1"] != nil }
        let elicitation = try XCTUnwrap(recorder.transcript["acp-elicitation:elic-1"])
        XCTAssertEqual(elicitation.kind, .approval)
        XCTAssertEqual(elicitation.questionnaire?.questions.first?.title, "Which environment?")
        XCTAssertEqual(elicitation.interaction?.only(.submit)?.id, "accept")
        try await runtime.decide(request: "acp-elicitation:elic-1", decision: "accept", answers: ["env": ["staging"]])

        try await wait(for: recorder) { recorder.statuses.last == .idle }
        XCTAssertEqual(recorder.transcript["acp-elicitation:elic-1"]?.text, "Submitted")
        let sent = try fixture.messages()
        let modeCall = try XCTUnwrap(sent.first { $0["method"] as? String == "session/set_config_option" })
        XCTAssertEqual((modeCall["params"] as? [String: Any])?["value"] as? String, "auto")
        let reply = try XCTUnwrap(sent.first { $0["id"] as? String == "elic-1" })
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["action"] as? String, "accept")
        XCTAssertEqual((result["content"] as? [String: String])?["env"], "staging")
    }

    func testAntigravity15SteersActiveTurnSendsAudioAndPreviewsReplacementDiffs() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try runtime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentInfo":{"name":"agy","version":"agy_acp_server_1.5.12"},"agentCapabilities":{"promptCapabilities":{"image":true,"audio":true}}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        \(Self.update(#"{"sessionUpdate":"tool_call","toolCallId":"edit-1","title":"replace_file_content","kind":"edit","status":"in_progress","rawInput":{"TargetFile":"/tmp/app.swift","TargetContent":"let x = 1","ReplacementContent":"let x = 2","StartLine":10,"EndLine":10,"toolSummary":"Edit"}}"#))
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        \(Self.update(#"{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Steered!"}}"#))
        emit '{"jsonrpc":"2.0","id":4,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, recorder: recorder)
        let audio = StagedAgentAttachment(attachment: AgentChatAttachment(name: "note.wav", mimeType: "audio/wav", data: Data("RIFF".utf8)),
                                          url: fixture.directory.appendingPathComponent("note.wav"))
        try await runtime.send(text: "Fix it", model: nil, reasoningEffort: nil, attachments: [audio])
        try await wait(for: recorder) { recorder.transcript["acp-tool:edit-1"] != nil }
        let edit = try XCTUnwrap(recorder.transcript["acp-tool:edit-1"]?.tool)
        XCTAssertEqual(edit.presentation, .fileChange)
        XCTAssertEqual(edit.fileChanges?.first?.path, "/tmp/app.swift")
        XCTAssertEqual(edit.fileChanges?.first?.diff, "@@ -10,1 +10,1 @@\n-let x = 1\n+let x = 2")
        XCTAssertFalse(edit.input?.contains("toolSummary") ?? true)

        XCTAssertFalse(runtime.canResumeSession, "An agent that can't load its session keeps its process")
        try await runtime.steer(text: "Actually make it 3", attachments: [])
        try await wait(for: recorder) { recorder.statuses.last == .idle }
        let prompts = try fixture.messages().filter { $0["method"] as? String == "session/prompt" }
        XCTAssertEqual(prompts.count, 2, "agy 1.5+ takes a mid-turn prompt to steer")
        let first = try XCTUnwrap((prompts[0]["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        XCTAssertTrue(first.contains { $0["type"] as? String == "audio" && $0["mimeType"] as? String == "audio/wav" })
        XCTAssertTrue(recorder.transcript.values.contains { $0.kind == .assistant && $0.text == "Steered!" })
    }

    func testAntigravityDetectsSilentUpstreamApiErrorFromSessionDatabase() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("agy-sess-1.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(AntigravityTurnOutcome.lastStepIndex(sessionID: "agy-sess-1", in: dir), -1, "a log without steps yet")
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, step_payload BLOB)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO steps VALUES (1, 15, X'6f6b')", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(AntigravityTurnOutcome.lastStepIndex(sessionID: "agy-sess-1", in: dir), 1)
        XCTAssertNil(AntigravityTurnOutcome.detectError(sessionID: "agy-sess-1", after: 0, in: dir), "an ordinary step is no failure")
        XCTAssertNil(AntigravityTurnOutcome.lastStepIndex(sessionID: "../escape", in: dir))

        let payload = "RESOURCE_EXHAUSTED (code 429): Quota exceeded. Resets in 4m42s."
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO steps VALUES (2, 17, '\(payload)')", nil, nil, nil), SQLITE_OK)
        let failure = try XCTUnwrap(AntigravityTurnOutcome.detectError(sessionID: "agy-sess-1", after: 1, in: dir))
        XCTAssertTrue(failure.isRateLimit)
        XCTAssertEqual(failure.message, "Quota exceeded. Resets in 4m42s.")

        let verify = AntigravityTurnOutcome.parseErrorPayload(#"{"error":{"code":403,"status":"PERMISSION_DENIED","details":[{"reason":"VALIDATION_REQUIRED","metadata":{"validation_url":"https://accounts.google.com/verify"}}]}}"#)
        XCTAssertEqual(verify.verificationURL, "https://accounts.google.com/verify")
        XCTAssertTrue(verify.message.contains("account verification"))
    }
}

final class AcpSessionOptionsTests: XCTestCase {
    func testGeminiModelsAndOpenCodeOptionsBothListModels() throws {
        let gemini = AcpSessionOptions([
            "models": ["availableModels": [["modelId": "auto", "name": "Auto"], ["modelId": "gemini-pro", "name": "Gemini Pro"]],
                       "currentModelId": "auto"],
            "modes": ["availableModes": [["id": "default", "name": "Default"], ["id": "autoEdit", "name": "Auto Edit"],
                                         ["id": "yolo", "name": "YOLO"], ["id": "plan", "name": "Plan"]], "currentModeId": "default"],
        ])
        XCTAssertEqual(gemini.descriptors().map(\.id), ["auto", "gemini-pro"])
        XCTAssertEqual(gemini.descriptors().first?.isDefault, true)
        XCTAssertEqual(gemini.planMode, "plan")
        XCTAssertEqual(gemini.fullAccessMode, "yolo")

        let data = Data(#"{"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"openai/gpt","options":[{"value":"openai/gpt","name":"GPT"},{"value":"opencode/free","name":"Free"}]},{"id":"effort","category":"thought_level","type":"select","currentValue":"default","options":[{"value":"low","name":"Low"},{"value":"max","name":"Max"},{"value":"default","name":"Default"}]},{"id":"mode","category":"mode","type":"select","currentValue":"build","options":[{"value":"build","name":"Build"},{"value":"plan","name":"Plan"}]}]}"#.utf8)
        let openCode = AcpSessionOptions(try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
        let models = openCode.descriptors()
        XCTAssertEqual(models.map(\.id), ["openai/gpt", "opencode/free"])
        XCTAssertEqual(models[0].reasoningEfforts, [.low, .max], "the agent's own default isn't a level to choose")
        XCTAssertEqual(openCode.planMode, "plan")
        XCTAssertNil(openCode.fullAccessMode)
    }
}
