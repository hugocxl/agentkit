import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

final class AgentApplicationToolsTests: XCTestCase {
    private let definition = AgentToolDefinition(name: "edit", description: "An undoable application edit",
        inputSchema: ["type": "object", "properties": ["value": ["type": "string"]], "required": ["value"]])

    func testClaudeDiscoversCallsAndDeduplicatesApplicationTools() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"list","request":{"subtype":"mcp_message","server_name":"agentkit","message":{"jsonrpc":"2.0","id":1,"method":"tools/list"}}}'
        take
        emit '{"type":"control_request","request_id":"call","request":{"subtype":"mcp_message","message":{"id":2,"method":"tools/call","params":{"name":"edit","arguments":{"value":"one"},"_meta":{"claudecode/toolUseId":"edit-1"}}}}}'
        take
        emit '{"type":"control_request","request_id":"retry","request":{"subtype":"mcp_message","message":{"id":3,"method":"tools/call","params":{"name":"edit","arguments":{"value":"one"},"_meta":{"claudecode/toolUseId":"edit-1"}}}}}'
        take
        emit '{"type":"control_request","request_id":"shell","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"touch forbidden"}}}'
        take
        emit '{"type":"result","subtype":"success","result":"Done"}'
        hold
        """)
        defer { fixture.remove() }
        let calls = ToolCalls(), recorder = AgentRuntimeRecorder()
        let completed = expectation(description: "finished")
        recorder.observe = { if case .status(.idle) = $0 { completed.fulfill() } }
        let runtime = fixture.runtime(.claude, recorder: recorder, tools: .init([definition]) { call in
            await calls.append(call)
            return .init(text: "Edited", images: [.init(name: "frame.png", mimeType: "image/png", data: Data([1, 2, 3]))])
        })
        defer { runtime.stop() }
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "edit", model: nil)
        await fulfillment(of: [completed], timeout: 5)
        let count = await calls.count
        XCTAssertEqual(count, 1)
        let sent = try fixture.messages()
        let initialize = try XCTUnwrap(sent.first?["request"] as? [String: Any])
        XCTAssertEqual(initialize["sdkMcpServers"] as? [String], ["agentkit"])
        let list = try XCTUnwrap((sent[2]["response"] as? [String: Any])?["response"] as? [String: Any])
        let mcp = try XCTUnwrap(list["mcp_response"] as? [String: Any])
        XCTAssertEqual(((mcp["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.first?["name"] as? String, "edit")
        for index in [3, 4] {
            let response = try XCTUnwrap((sent[index]["response"] as? [String: Any])?["response"] as? [String: Any])
            let payload = try XCTUnwrap((response["mcp_response"] as? [String: Any])?["result"] as? [String: Any])
            XCTAssertEqual((payload["content"] as? [[String: Any]])?.count, 2)
            XCTAssertEqual(payload["isError"] as? Bool, false)
        }
        let permission = (sent[5]["response"] as? [String: Any])?["response"] as? [String: Any]
        XCTAssertEqual(permission?["behavior"] as? String, "deny")
        XCTAssertEqual(recorder.transcript["edit-1"]?.tool?.status, .completed)
        XCTAssertEqual(recorder.transcript["edit-1"]?.attachments?.count, 1)
        XCTAssertTrue(try fixture.launches()[0].contains("--tools\n\n"))
    }

    func testCodexRegistersToolsRejectsUnknownCallsAndKeepsReadOnlyOnEveryTurn() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"turn"}}}'
        emit '{"id":40,"method":"item/tool/call","params":{"callId":"edit-1","tool":"edit","arguments":{"value":"one"}}}'
        take
        emit '{"id":41,"method":"item/tool/call","params":{"callId":"bad","tool":"unknown","arguments":{}}}'
        take
        emit '{"id":42,"method":"item/fileChange/requestApproval","params":{}}'
        take
        emit '{"method":"turn/completed","params":{"turn":{"id":"turn","status":"completed"}}}'
        hold
        """)
        defer { fixture.remove() }
        let calls = ToolCalls(), recorder = AgentRuntimeRecorder(), completed = expectation(description: "finished")
        recorder.observe = { if case .status(.idle) = $0 { completed.fulfill() } }
        let runtime = fixture.runtime(.codex, recorder: recorder, tools: .init([definition]) { call in
            await calls.append(call); return .init(text: "Edited")
        })
        defer { runtime.stop() }
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "edit", model: nil)
        await fulfillment(of: [completed], timeout: 5)
        let sent = try fixture.messages()
        let thread = try XCTUnwrap(sent.first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any])
        XCTAssertEqual(thread["sandbox"] as? String, "read-only")
        XCTAssertEqual((thread["dynamicTools"] as? [[String: Any]])?.first?["name"] as? String, "edit")
        let turn = try XCTUnwrap(sent.first { $0["method"] as? String == "turn/start" }?["params"] as? [String: Any])
        XCTAssertEqual(turn["approvalPolicy"] as? String, "never")
        XCTAssertEqual((turn["sandboxPolicy"] as? [String: Any])?["type"] as? String, "readOnly")
        XCTAssertEqual((sent.first { $0["id"] as? Int == 40 }?["result"] as? [String: Any])?["success"] as? Bool, true)
        XCTAssertEqual((sent.first { $0["id"] as? Int == 41 }?["result"] as? [String: Any])?["success"] as? Bool, false)
        XCTAssertEqual((sent.first { $0["id"] as? Int == 42 }?["result"] as? [String: Any])?["decision"] as? String, "decline")
        let count = await calls.count
        XCTAssertEqual(count, 1)
        XCTAssertTrue(try fixture.launches()[0].contains("features.shell_tool=false"))
    }

    func testStopCancelsApplicationHandlerAndDiscardsLateResults() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"call","request":{"subtype":"mcp_message","message":{"id":2,"method":"tools/call","params":{"name":"edit","arguments":{},"_meta":{"claudecode/toolUseId":"slow"}}}}}'
        hold
        """)
        defer { fixture.remove() }
        let started = expectation(description: "started"), cancelled = expectation(description: "cancelled"), closed = expectation(description: "closed")
        let recorder = AgentRuntimeRecorder()
        recorder.observe = { if case .status(.closed) = $0 { closed.fulfill() } }
        let runtime = fixture.runtime(.claude, recorder: recorder, tools: .init([definition]) { _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(60)) }
            catch { cancelled.fulfill() }
            return .init(text: "A late result must not overwrite interrupted state")
        })
        try await runtime.send(text: "slow", model: nil)
        await fulfillment(of: [started], timeout: 3)
        runtime.stop()
        await fulfillment(of: [cancelled, closed], timeout: 3)
        XCTAssertEqual(recorder.transcript["slow"]?.tool?.status, .interrupted)
        XCTAssertFalse(recorder.transcript["slow"]?.tool?.output?.contains("late result") == true)
    }

    func testClaudeEmitsToolAnnotationsHandlesPingAndRunsPredicateConcurrentCallsInParallel() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"ping","request":{"subtype":"mcp_message","server_name":"agentkit","message":{"jsonrpc":"2.0","id":1,"method":"ping"}}}'
        take
        emit '{"type":"control_request","request_id":"list","request":{"subtype":"mcp_message","server_name":"agentkit","message":{"jsonrpc":"2.0","id":2,"method":"tools/list"}}}'
        take
        emit '{"type":"control_request","request_id":"c1","request":{"subtype":"mcp_message","message":{"id":3,"method":"tools/call","params":{"name":"run_tool","arguments":{"name":"read_a"},"_meta":{"claudecode/toolUseId":"run-1"}}}}}'
        emit '{"type":"control_request","request_id":"c2","request":{"subtype":"mcp_message","message":{"id":4,"method":"tools/call","params":{"name":"run_tool","arguments":{"name":"read_b"},"_meta":{"claudecode/toolUseId":"run-2"}}}}}'
        take
        take
        emit '{"type":"result","subtype":"success","result":"Done"}'
        hold
        """)
        defer { fixture.remove() }
        let readTool = AgentToolDefinition(
            name: "read_state", description: "Reads state",
            inputSchema: ["type": "object", "properties": [:]])
        let editTool = AgentToolDefinition(
            name: "delete_item", description: "Deletes an item",
            inputSchema: ["type": "object", "properties": [:]],
            annotations: AgentToolAnnotations(readOnlyHint: false, destructiveHint: true, idempotentHint: false, openWorldHint: false))
        let metaTool = AgentToolDefinition(
            name: "run_tool", description: "Meta dispatcher",
            inputSchema: ["type": "object", "properties": ["name": ["type": "string"]]])
        let overlap = ConcurrencyProbe()
        let recorder = AgentRuntimeRecorder(), completed = expectation(description: "finished")
        recorder.observe = { if case .status(.idle) = $0 { completed.fulfill() } }
        let config = AgentToolConfiguration(
            [readTool, editTool, metaTool],
            concurrentTools: ["read_state"],
            isConcurrent: { call in
                call.name == "run_tool" && (call.arguments["name"]?.string?.hasPrefix("read_") == true)
            }
        ) { _ in
            await overlap.enterAndWaitForPeer()
            return .init(text: "ok")
        }
        let runtime = fixture.runtime(.claude, recorder: recorder, tools: config)
        defer { runtime.stop() }
        try await runtime.send(text: "check", model: nil)
        await fulfillment(of: [completed], timeout: 5)
        let maxConcurrent = await overlap.maxInFlight
        XCTAssertEqual(maxConcurrent, 2)
        let sent = try fixture.messages()
        let pingResponse = try XCTUnwrap(((sent[2]["response"] as? [String: Any])?["response"] as? [String: Any])?["mcp_response"] as? [String: Any])
        XCTAssertNotNil(pingResponse["result"] as? [String: Any])
        let listResponse = try XCTUnwrap(((sent[3]["response"] as? [String: Any])?["response"] as? [String: Any])?["mcp_response"] as? [String: Any])
        let listed = try XCTUnwrap((listResponse["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        let readAnnotations = try XCTUnwrap(listed.first { $0["name"] as? String == "read_state" }?["annotations"] as? [String: Any])
        XCTAssertEqual(readAnnotations["readOnlyHint"] as? Bool, true)
        XCTAssertEqual(readAnnotations["openWorldHint"] as? Bool, false)
        let deleteAnnotations = try XCTUnwrap(listed.first { $0["name"] as? String == "delete_item" }?["annotations"] as? [String: Any])
        XCTAssertEqual(deleteAnnotations["destructiveHint"] as? Bool, true)
        XCTAssertEqual(deleteAnnotations["readOnlyHint"] as? Bool, false)
    }

    func testCodexDisablesCodeModeAndEncodesDeferLoading() async throws {
        let fixture = try AgentRuntimeFixture("""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"turn"}}}'
        emit '{"method":"turn/completed","params":{"turn":{"id":"turn","status":"completed"}}}'
        hold
        """)
        defer { fixture.remove() }
        let deferred = AgentToolDefinition(
            name: "optional_tool", description: "Optional tool",
            inputSchema: ["type": "object", "properties": [:]],
            deferLoading: true)
        let recorder = AgentRuntimeRecorder(), completed = expectation(description: "finished")
        recorder.observe = { if case .status(.idle) = $0 { completed.fulfill() } }
        let runtime = fixture.runtime(.codex, recorder: recorder, tools: .init([definition, deferred]) { _ in .init(text: "ok") })
        defer { runtime.stop() }
        try await runtime.send(text: "hi", model: nil)
        await fulfillment(of: [completed], timeout: 5)
        let launchArgs = try fixture.launches()[0]
        XCTAssertTrue(launchArgs.contains("features.code_mode.enabled=false"))
        XCTAssertTrue(launchArgs.contains("features.code_mode_host=false"))
        XCTAssertTrue(launchArgs.contains("features.code_mode_only=false"))
        XCTAssertTrue(launchArgs.contains(#"features.code_mode.direct_only_tool_namespaces=["functions"]"#))
        let sent = try fixture.messages()
        let thread = try XCTUnwrap(sent.first { $0["method"] as? String == "thread/start" }?["params"] as? [String: Any])
        let dynamicTools = try XCTUnwrap(thread["dynamicTools"] as? [[String: Any]])
        let opt = try XCTUnwrap(dynamicTools.first { $0["name"] as? String == "optional_tool" })
        XCTAssertEqual(opt["deferLoading"] as? Bool, true)
        let primary = try XCTUnwrap(dynamicTools.first { $0["name"] as? String == "edit" })
        XCTAssertNil(primary["deferLoading"])
    }

    func testTurnContextPrependsLiveStateWithoutChangingVisibleUserMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-turn-context-\(UUID().uuidString)", isDirectory: true)
        let workDir = root.appendingPathComponent("work", isDirectory: true)
        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let captured = CapturedPrompts()
        let sessions = try AgentSessions(
            root: storeDir,
            projectDirectory: { _ in workDir.path },
            factory: { _, _, _, onEvent in
                StubContextRuntime(captured: captured, onEvent: onEvent)
            })
        defer { sessions.shutdown() }
        sessions.turnContext = { _ in "playhead: 00:04.200\nselection: clip-1" }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "Tighten this cut", model: nil))
        let wire = await captured.prompts.first
        XCTAssertEqual(wire, "<context>\nplayhead: 00:04.200\nselection: clip-1\n</context>\n\nTighten this cut")
        let snapshot = try await sessions.handle(.read(session: session))
        let visibleUser = snapshot.items.first { $0.kind == .user }?.text
        XCTAssertEqual(visibleUser, "Tighten this cut")
    }
}

private actor ToolCalls {
    private var calls: [AgentToolCall] = []
    var count: Int { calls.count }
    func append(_ call: AgentToolCall) { calls.append(call) }
}

private actor ConcurrencyProbe {
    private var inFlight = 0
    private(set) var maxInFlight = 0
    private var waiter: CheckedContinuation<Void, Never>?

    func enterAndWaitForPeer() async {
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        if inFlight >= 2 {
            waiter?.resume()
            waiter = nil
        } else {
            await withCheckedContinuation { continuation in
                waiter = continuation
            }
        }
        inFlight -= 1
    }
}

private actor CapturedPrompts {
    private(set) var prompts: [String] = []
    func record(_ text: String) { prompts.append(text) }
}

private final class StubContextRuntime: AgentSessionRuntime, @unchecked Sendable {
    let captured: CapturedPrompts
    let onEvent: @Sendable (AgentRuntimeEvent) -> Void
    init(captured: CapturedPrompts, onEvent: @escaping @Sendable (AgentRuntimeEvent) -> Void) {
        self.captured = captured; self.onEvent = onEvent
    }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        await captured.record(text)
        onEvent(.item(AgentChatItem(kind: .assistant, text: "Done", isComplete: true)))
        onEvent(.status(.idle))
    }
    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?, attachments: [StagedAgentAttachment]) async throws {
        try await send(text: text, model: model, reasoningEffort: reasoningEffort)
    }
    func approve(request: String, allow: Bool) async throws {}
    func approve(request: String, allow: Bool, always: Bool, reason: String?) async throws {}
    func setAlwaysAllowed(_ tools: Set<String>) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {}
    func interrupt() async throws {}
    func stop() {}
}
