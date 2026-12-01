import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

private actor AcpToolGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuation = $0 }
    }
    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor AcpToolCallLog {
    private var calls: [AgentToolCall] = []
    var all: [AgentToolCall] { calls }
    var count: Int { calls.count }
    func append(_ call: AgentToolCall) { calls.append(call) }
}

final class AcpApplicationToolsTests: XCTestCase {
    private static let antigravityInit = #"emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"sessionCapabilities":{"resume":{},"load":{}},"_meta":{"antigravity":{"systemPrompt":{"append":true}}}}}}'"#

    private let filmatteDefinitions: [AgentToolDefinition] = [
        .init(name: "get_project", description: "Read current project state",
              inputSchema: ["type": "object", "properties": ["includeAssets": ["type": "boolean"]]]),
        .init(name: "load_toolset", description: "Load a domain toolset",
              inputSchema: ["type": "object", "properties": ["name": ["type": "string"]], "required": ["name"]]),
        .init(name: "run_tool", description: "Run an application mutation",
              inputSchema: ["type": "object", "properties": ["op": ["type": "string"]], "required": ["op"]]),
    ]

    private func makeRuntime(_ body: String, provider: AgentChatProvider = .antigravity,
                             resume: String? = nil, tools: AgentToolConfiguration?,
                             recorder: AgentRuntimeRecorder) throws -> (AcpAgentRuntime, AgentRuntimeFixture) {
        let fixture = try AgentRuntimeFixture(body)
        let launch = AgentProcess.Launch(executable: URL(fileURLWithPath: "/bin/sh"),
                                         arguments: [fixture.script.path, fixture.log.path],
                                         environment: AgentProcess.environment())
        let runtime = AcpAgentRuntime(provider: provider, directory: fixture.directory.path,
                                      resumeSession: resume, launch: launch, requestTimeout: 5,
                                      tools: tools, onEvent: { recorder.receive($0) })
        return (runtime, fixture)
    }

    private func wait(until condition: @escaping () -> Bool, timeout: TimeInterval = 5,
                      message: String = "timed out") async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                XCTFail(message)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func httpEndpoint(from sessionMessage: [String: Any]) throws -> (URL, String) {
        let params = try XCTUnwrap(sessionMessage["params"] as? [String: Any])
        let servers = try XCTUnwrap(params["mcpServers"] as? [[String: Any]])
        let server = try XCTUnwrap(servers.first)
        XCTAssertEqual(server["type"] as? String, "http")
        XCTAssertEqual(server["name"] as? String, "agentkit")
        let url = try XCTUnwrap((server["url"] as? String).flatMap(URL.init(string:)))
        let headers = try XCTUnwrap(server["headers"] as? [[String: Any]])
        let auth = try XCTUnwrap(headers.first { ($0["name"] as? String)?.lowercased() == "authorization" }?["value"] as? String)
        return (url, auth)
    }

    private func postMCP(url: URL, auth: String?, body: [String: Any]) async throws -> (Int, [String: Any]?) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let auth { request.setValue(auth, forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = try XCTUnwrap((response as? HTTPURLResponse)?.statusCode)
        let json = data.isEmpty ? nil : try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (status, json)
    }

    // MARK: - HTTP MCP Bridging (Antigravity)

    func testAntigravityBridgesApplicationToolsOverHTTPWithAuthDeduplicationAndImages() async throws {
        let recorder = AgentRuntimeRecorder()
        let callLog = AcpToolCallLog()
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        while [ ! -f "$log.finish" ]; do sleep 0.02; done
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":{"sessionUpdate":"tool_call","toolCallId":"acp-dup-1","name":"mcp_agentkit_get_project","title":"Run mcp_agentkit_get_project","kind":"other","status":"in_progress","rawInput":{"includeAssets":true}}}}'
        emit '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-1","update":{"sessionUpdate":"tool_call_update","toolCallId":"acp-dup-1","status":"completed"}}}'
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: .init(filmatteDefinitions) { call in
            await callLog.append(call)
            return .init(text: #"{"project":"Filmatte","tool":"\#(call.name)"}"#,
                         images: [.init(name: "frame.png", mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))])
        }, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Inspect the project", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 }, message: "expected initialize, session/new, session/prompt")

        let sent = try fixture.messages()
        XCTAssertEqual(sent[1]["method"] as? String, "session/new")
        let (mcpURL, auth) = try httpEndpoint(from: sent[1])
        XCTAssertEqual(mcpURL.host, "127.0.0.1")
        XCTAssertEqual(mcpURL.path, "/mcp")
        XCTAssertTrue(auth.hasPrefix("Bearer "))

        // Unauthorized requests are rejected.
        let (unauthStatus, _) = try await postMCP(url: mcpURL, auth: nil, body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        XCTAssertEqual(unauthStatus, 401)
        let (wrongAuthStatus, _) = try await postMCP(url: mcpURL, auth: "Bearer wrong", body: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        XCTAssertEqual(wrongAuthStatus, 401)

        // GET /mcp -> 405; unknown path -> 404 (matches Antigravity's OAuth discovery probe).
        var getMCP = URLRequest(url: mcpURL)
        getMCP.httpMethod = "GET"
        let (_, getMCPResp) = try await URLSession.shared.data(for: getMCP)
        XCTAssertEqual((getMCPResp as? HTTPURLResponse)?.statusCode, 405)

        let wellKnownURL = try XCTUnwrap(URL(string: "/.well-known/oauth-protected-resource", relativeTo: mcpURL))
        let (_, wellKnownResp) = try await URLSession.shared.data(from: wellKnownURL)
        XCTAssertEqual((wellKnownResp as? HTTPURLResponse)?.statusCode, 404)

        // server/discover -> -32601 (Method not found), then initialize -> ok.
        let (discoverStatus, discoverJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 1, "method": "server/discover", "params": [:],
        ])
        XCTAssertEqual(discoverStatus, 200)
        XCTAssertEqual((discoverJSON?["error"] as? [String: Any])?["code"] as? Int, -32601)

        let (initStatus, initJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 2, "method": "initialize", "params": ["protocolVersion": "2025-11-25"],
        ])
        XCTAssertEqual(initStatus, 200)
        let initResult = try XCTUnwrap(initJSON?["result"] as? [String: Any])
        XCTAssertEqual(initResult["protocolVersion"] as? String, "2025-11-25")
        XCTAssertEqual((initResult["serverInfo"] as? [String: Any])?["name"] as? String, "agentkit")

        // Notification -> 202 Accepted with empty body.
        let (notifStatus, notifJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "method": "notifications/initialized", "params": [:],
        ])
        XCTAssertEqual(notifStatus, 202)
        XCTAssertNil(notifJSON)

        // Ping -> empty result.
        let (pingStatus, pingJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 3, "method": "ping", "params": [:],
        ])
        XCTAssertEqual(pingStatus, 200)
        XCTAssertNotNil(pingJSON?["result"] as? [String: Any])

        // tools/list returns all registered Filmatte tools.
        let (listStatus, listJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 4, "method": "tools/list", "params": [:],
        ])
        XCTAssertEqual(listStatus, 200)
        let listed = try XCTUnwrap((listJSON?["result"] as? [String: Any])?["tools"] as? [[String: Any]])
        XCTAssertEqual(listed.map { $0["name"] as? String }, ["get_project", "load_toolset", "run_tool"])

        // tools/call invokes host handler, returns text + base64 image, and emits authoritative item.
        let (callStatus, callJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "get_project", "arguments": ["includeAssets": true], "_meta": ["toolCallId": "proj-1"]],
        ])
        XCTAssertEqual(callStatus, 200)
        let callResult = try XCTUnwrap(callJSON?["result"] as? [String: Any])
        XCTAssertEqual(callResult["isError"] as? Bool, false)
        let content = try XCTUnwrap(callResult["content"] as? [[String: Any]])
        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "text")
        XCTAssertTrue((content[0]["text"] as? String)?.contains("Filmatte") == true)
        XCTAssertEqual(content[1]["type"] as? String, "image")
        XCTAssertEqual(content[1]["mimeType"] as? String, "image/png")

        // Retrying the same call ID with identical arguments reuses the cached result without re-running.
        let (retryStatus, retryJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": ["name": "get_project", "arguments": ["includeAssets": true], "_meta": ["toolCallId": "proj-1"]],
        ])
        XCTAssertEqual(retryStatus, 200)
        XCTAssertEqual((retryJSON?["result"] as? [String: Any])?["isError"] as? Bool, false)
        let countAfterRetry = await callLog.count
        XCTAssertEqual(countAfterRetry, 1)

        // Reusing the same call ID with different arguments fails.
        let (_, mismatchJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": ["name": "get_project", "arguments": ["includeAssets": false], "_meta": ["toolCallId": "proj-1"]],
        ])
        XCTAssertEqual((mismatchJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)

        // Unknown tool fails cleanly.
        let (_, unknownJSON) = try await postMCP(url: mcpURL, auth: auth, body: [
            "jsonrpc": "2.0", "id": 8, "method": "tools/call",
            "params": ["name": "does_not_exist", "arguments": [:]],
        ])
        XCTAssertEqual((unknownJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)

        // Complete the turn and verify duplicate provider-side tool_call update was suppressed.
        try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
        try await wait(until: { recorder.statuses.last == .idle })

        let item = try XCTUnwrap(recorder.transcript["proj-1"])
        XCTAssertEqual(item.tool?.isApplicationTool, true)
        XCTAssertEqual(item.tool?.status, .completed)
        XCTAssertEqual(item.attachments?.count, 1)
        XCTAssertNil(recorder.transcript["acp-tool:acp-dup-1"],
                     "Provider-side ACP tool_call for registered agentkit MCP tool must be deduplicated")

        // Stopping the runtime shuts down the HTTP MCP listener.
        runtime.stop()
        try await wait(until: { recorder.statuses.last == .closed })
        do {
            _ = try await postMCP(url: mcpURL, auth: auth, body: ["jsonrpc": "2.0", "id": 9, "method": "ping"])
            XCTFail("MCP server should stop accepting connections after runtime.stop()")
        } catch {
            // Expected connection refused / failure.
        }
    }

    // MARK: - session/resume & session/load

    func testAntigravitySessionResumeAndAcpLoadPassApplicationMCPServers() async throws {
        // 1. Antigravity session/resume
        do {
            let recorder = AgentRuntimeRecorder()
            let (runtime, fixture) = try makeRuntime("""
            take
            \(Self.antigravityInit)
            take
            emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-resumed"}}'
            take
            while [ ! -f "$log.finish" ]; do sleep 0.02; done
            emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
            hold
            """, provider: .antigravity, resume: "agy-resumed", tools: .init(filmatteDefinitions) { call in
                .init(text: "resumed:\(call.name)")
            }, recorder: recorder)
            defer { runtime.stop(); fixture.remove() }

            try await runtime.send(text: "Continue", model: nil, reasoningEffort: nil)
            try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })
            let sent = try fixture.messages()
            XCTAssertEqual(sent[1]["method"] as? String, "session/resume")
            let (url, auth) = try httpEndpoint(from: sent[1])
            let (status, json) = try await postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "load_toolset", "arguments": ["name": "color"]],
            ])
            XCTAssertEqual(status, 200)
            let text = (((json?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"] as? String
            XCTAssertEqual(text, "resumed:load_toolset")
            try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
            try await wait(until: { recorder.statuses.last == .idle })
        }

        // 2. Non-Antigravity ACP agent with loadSession + mcpCapabilities.http
        do {
            let recorder = AgentRuntimeRecorder()
            let (runtime, fixture) = try makeRuntime("""
            take
            emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{"loadSession":true,"mcpCapabilities":{"http":true}}}}'
            take
            emit '{"jsonrpc":"2.0","id":2,"result":{}}'
            take
            emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
            hold
            """, provider: .gemini, resume: "gem-old", tools: .init(filmatteDefinitions) { _ in .init(text: "ok") },
            recorder: recorder)
            defer { runtime.stop(); fixture.remove() }

            try await runtime.send(text: "Continue", model: nil, reasoningEffort: nil)
            try await wait(until: { recorder.statuses.last == .idle })
            let sent = try fixture.messages()
            XCTAssertEqual(sent[1]["method"] as? String, "session/load")
            _ = try httpEndpoint(from: sent[1])
        }
    }

    // MARK: - Stdio fallback for ACP agents without HTTP MCP capability

    func testStdioFallbackBridgesApplicationToolsOverPrivateUnixSocket() async throws {
        let recorder = AgentRuntimeRecorder()
        let (runtime, fixture) = try makeRuntime("""
        take
        emit '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}'
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"oc-1"}}'
        take
        while [ ! -f "$log.finish" ]; do sleep 0.02; done
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .openCode, tools: .init(filmatteDefinitions) { call in
            .init(text: "stdio:\(call.name)")
        }, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Hello", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })

        let sent = try fixture.messages()
        let params = try XCTUnwrap(sent[1]["params"] as? [String: Any])
        let servers = try XCTUnwrap(params["mcpServers"] as? [[String: Any]])
        let server = try XCTUnwrap(servers.first)
        XCTAssertNil(server["type"], "ACP McpServerStdio omits the type discriminator")
        XCTAssertEqual(server["name"] as? String, "agentkit")
        let command = try XCTUnwrap(server["command"] as? String)
        let args = try XCTUnwrap(server["args"] as? [String])
        XCTAssertEqual(command, "/usr/bin/nc")
        XCTAssertEqual(args.first, "-U")
        let socketPath = try XCTUnwrap(args.last)
        let socketDir = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        let attrs = try FileManager.default.attributesOfItem(atPath: socketDir.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // Drive the actual stdio command (`/usr/bin/nc -U <socketPath>`) with JSON-RPC lines.
        let bridge = Process()
        bridge.executableURL = URL(fileURLWithPath: command)
        bridge.arguments = args
        let stdinPipe = Pipe(), stdoutPipe = Pipe()
        bridge.standardInput = stdinPipe
        bridge.standardOutput = stdoutPipe
        try bridge.run()

        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized","params":{}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_tool","arguments":{"op":"cut"}}}"#,
        ].joined(separator: "\n") + "\n"
        stdinPipe.fileHandleForWriting.write(Data(requests.utf8))
        try stdinPipe.fileHandleForWriting.close()

        let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        bridge.waitUntilExit()
        XCTAssertEqual(bridge.terminationStatus, 0)

        let lines = String(decoding: outputData, as: UTF8.self)
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        XCTAssertEqual(lines.count, 3, "Notification produces no output line; 3 requests produce 3 replies")
        XCTAssertEqual(((lines[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.count, 3)
        let callText = ((((lines[2]["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first)?["text"]) as? String
        XCTAssertEqual(callText, "stdio:run_tool")

        try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
        try await wait(until: { recorder.statuses.last == .idle })

        runtime.stop()
        try await wait(until: { recorder.statuses.last == .closed })
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketDir.path),
                       "Stopping runtime removes the private Unix socket directory")
    }

    // MARK: - Permissions & applicationOnly

    func testApplicationOnlyPermissionsAutoApproveRegisteredToolsDeclineBuiltInsAndAvoidAutoMode() async throws {
        let recorder = AgentRuntimeRecorder()
        let tools = AgentToolConfiguration([
            .init(name: "edit", description: "App edit", inputSchema: ["type": "object"]),
        ], access: .applicationOnly) { _ in .init(text: "ok") }

        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1","configOptions":[{"id":"mode","category":"mode","type":"select","currentValue":"default","options":[{"value":"default","name":"Default"},{"value":"auto","name":"Auto"},{"value":"yolo","name":"YOLO"}]}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-app","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t1","name":"mcp_agentkit_edit","title":"Run mcp_agentkit_edit","kind":"other"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-title","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t2","title":"Run mcp_agentkit_edit","kind":"other"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-bare","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t3","name":"edit","title":"edit","kind":"edit"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-shell","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t4","name":"run_command","title":"rm -rf /tmp/x","kind":"execute"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-foreign","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t5","name":"mcp_other_edit","title":"Run mcp_other_edit","kind":"other"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-unknown","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t6","name":"mcp_agentkit_unknown","title":"Run mcp_agentkit_unknown","kind":"other"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Edit", model: nil, reasoningEffort: nil)
        try await wait(until: { recorder.statuses.last == .idle })

        let sent = try fixture.messages()
        XCTAssertFalse(sent.contains { $0["method"] as? String == "session/set_config_option" },
                       "applicationOnly must not switch Antigravity into auto or yolo mode")
        XCTAssertFalse(recorder.statuses.contains(.waiting), "No user approval prompts should be shown")
        XCTAssertTrue(recorder.transcript.values.filter { $0.kind == .approval }.isEmpty)

        func decision(for id: String) -> String? {
            let reply = sent.first { $0["id"] as? String == id }
            return ((reply?["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String
        }
        XCTAssertEqual(decision(for: "p-app"), "allow")
        XCTAssertEqual(decision(for: "p-title"), "allow")
        XCTAssertEqual(decision(for: "p-bare"), "deny", "Bare built-in tool name must NOT be treated as an agentkit MCP tool")
        XCTAssertEqual(decision(for: "p-shell"), "deny")
        XCTAssertEqual(decision(for: "p-foreign"), "deny")
        XCTAssertEqual(decision(for: "p-unknown"), "deny")
    }

    func testProviderToolsModeAutoApprovesApplicationToolsWhilePromptingForBuiltIns() async throws {
        let recorder = AgentRuntimeRecorder()
        let tools = AgentToolConfiguration(filmatteDefinitions, access: .providerTools) { _ in .init(text: "ok") }
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-app","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t1","name":"mcp_agentkit_get_project","title":"Run mcp_agentkit_get_project","kind":"other"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":"p-shell","method":"session/request_permission","params":{"sessionId":"agy-1","toolCall":{"toolCallId":"t2","name":"run_command","title":"ls","kind":"execute"},"options":[{"optionId":"allow","name":"Allow","kind":"allow_once"},{"optionId":"deny","name":"Deny","kind":"reject_once"}]}}'
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Check", model: nil, reasoningEffort: nil)
        try await wait(until: { recorder.statuses.last == .waiting })

        XCTAssertNotNil(recorder.transcript["acp-permission:p-shell"])
        XCTAssertNil(recorder.transcript["acp-permission:p-app"])
        try await runtime.decide(request: "acp-permission:p-shell", decision: "allow", answers: nil)
        try await wait(until: { recorder.statuses.last == .idle })

        let sent = try fixture.messages()
        let appReply = sent.first { $0["id"] as? String == "p-app" }
        XCTAssertEqual(((appReply?["result"] as? [String: Any])?["outcome"] as? [String: Any])?["optionId"] as? String, "allow")
    }

    // MARK: - Concurrency, Timeout, Interrupt, Turn-end & Oversized Results

    func testConcurrentToolsBypassBlockedSerialMutationAndTimeoutDrainsQueue() async throws {
        let recorder = AgentRuntimeRecorder()
        let slowGate = AcpToolGate()
        let definitions = ["slow", "edit", "read"].map {
            AgentToolDefinition(name: $0, description: $0, inputSchema: ["type": "object"])
        }
        let slowStarted = expectation(description: "slow started")
        let contextRevoked = expectation(description: "slow context revoked")
        let tools = AgentToolConfiguration(definitions, access: .applicationOnly,
                                           concurrentTools: ["read"], executionTimeout: 0.25) { call in
            if call.name == "slow" {
                let context = AgentToolExecutionContext.current
                slowStarted.fulfill()
                await slowGate.wait()
                do {
                    try context?.withCommit { XCTFail("Revoked context must not commit") }
                    XCTFail("Expected revoked error")
                } catch {
                    contextRevoked.fulfill()
                }
                return .init(text: "late")
            }
            return .init(text: "done:\(call.name)")
        }
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        while [ ! -f "$log.finish" ]; do sleep 0.02; done
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Work", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })
        let (url, auth) = try httpEndpoint(from: try fixture.messages()[1])

        // Start serial `slow` call; do not await yet.
        let slowTask = Task {
            try await self.postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": ["name": "slow", "arguments": [:], "_meta": ["toolCallId": "slow-1"]],
            ])
        }
        await fulfillment(of: [slowStarted], timeout: 3)

        // Queue serial `edit` behind `slow`.
        let editTask = Task {
            try await self.postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": ["name": "edit", "arguments": [:], "_meta": ["toolCallId": "edit-1"]],
            ])
        }

        // Concurrent `read` bypasses blocked `slow` immediately.
        let (readStatus, readJSON) = try await postMCP(url: url, auth: auth, body: [
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": ["name": "read", "arguments": [:], "_meta": ["toolCallId": "read-1"]],
        ])
        XCTAssertEqual(readStatus, 200)
        XCTAssertEqual((readJSON?["result"] as? [String: Any])?["isError"] as? Bool, false)

        // `slow` times out after 0.25s and drains `edit` from the serial queue.
        let (_, slowJSON) = try await slowTask.value
        let (_, editJSON) = try await editTask.value
        XCTAssertEqual((slowJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual((editJSON?["result"] as? [String: Any])?["isError"] as? Bool, false)
        XCTAssertEqual(recorder.transcript["slow-1"]?.tool?.status, .timedOut)
        XCTAssertEqual(recorder.transcript["edit-1"]?.tool?.status, .completed)
        XCTAssertEqual(recorder.transcript["read-1"]?.tool?.status, .completed)

        await slowGate.release()
        await fulfillment(of: [contextRevoked], timeout: 3)
        try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
        try await wait(until: { recorder.statuses.last == .idle })
    }

    func testInterruptCancelsRunningApplicationToolAndDiscardsLateResult() async throws {
        let recorder = AgentRuntimeRecorder()
        let gate = AcpToolGate()
        let started = expectation(description: "tool started")
        let cancelled = expectation(description: "tool task cancelled")
        let tools = AgentToolConfiguration(filmatteDefinitions) { _ in
            started.fulfill()
            do { try await Task.sleep(for: .seconds(30)) } catch { cancelled.fulfill() }
            await gate.wait()
            return .init(text: "Late result must not appear")
        }
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        take
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"cancelled"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Slow work", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })
        let (url, auth) = try httpEndpoint(from: try fixture.messages()[1])

        let callTask = Task {
            try await self.postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "run_tool", "arguments": ["op": "render"], "_meta": ["toolCallId": "render-1"]],
            ])
        }
        await fulfillment(of: [started], timeout: 3)

        try await runtime.interrupt()
        await fulfillment(of: [cancelled], timeout: 3)

        let (_, callJSON) = try await callTask.value
        XCTAssertEqual((callJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)
        try await wait(until: { recorder.statuses.last == .idle })
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(recorder.transcript["render-1"]?.tool?.status, .interrupted)
        XCTAssertFalse(recorder.transcript["render-1"]?.tool?.output?.contains("Late result") == true)
    }

    func testOversizedResultPreservesFullOutputAndSendsBoundedSummary() async throws {
        let recorder = AgentRuntimeRecorder()
        let huge = AgentJSONValue.object([
            "mutation": "committed",
            "revision": "rev-99",
            "payload": .string(String(repeating: "a", count: 1_100_000)),
        ]).text
        let tools = AgentToolConfiguration(filmatteDefinitions) { _ in .init(text: huge) }
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        while [ ! -f "$log.finish" ]; do sleep 0.02; done
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Big payload", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })
        let (url, auth) = try httpEndpoint(from: try fixture.messages()[1])

        let (status, json) = try await postMCP(url: url, auth: auth, body: [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "run_tool", "arguments": ["op": "export"], "_meta": ["toolCallId": "big-1"]],
        ])
        XCTAssertEqual(status, 200)
        let result = try XCTUnwrap(json?["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, false)
        let text = try XCTUnwrap(((result["content"] as? [[String: Any]])?.first)?["text"] as? String)
        let summary = try AgentJSONValue.decode(Data(text.utf8))
        XCTAssertEqual(summary["mutation"]?.string, "committed")
        XCTAssertEqual(summary["revision"]?.string, "rev-99")
        XCTAssertEqual(recorder.transcript["big-1"]?.tool?.output, huge)

        try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
        try await wait(until: { recorder.statuses.last == .idle })
    }

    func testCompletedTurnRevokesRunningAndQueuedApplicationTools() async throws {
        let recorder = AgentRuntimeRecorder()
        let gate = AcpToolGate()
        let started = expectation(description: "first mutation started")
        let retired = expectation(description: "lease revoked after turn end")
        let tools = AgentToolConfiguration(filmatteDefinitions) { call in
            if call.name == "run_tool" {
                let context = AgentToolExecutionContext.current
                started.fulfill()
                await gate.wait()
                do {
                    try context?.withCommit { XCTFail("Late commit must fail") }
                    XCTFail("Expected lease revocation error")
                } catch {
                    retired.fulfill()
                }
                return .init(text: "late")
            }
            XCTFail("Queued mutation \(call.name) must not run after turn completion")
            return .init(text: "unexpected")
        }
        let (runtime, fixture) = try makeRuntime("""
        take
        \(Self.antigravityInit)
        take
        emit '{"jsonrpc":"2.0","id":2,"result":{"sessionId":"agy-1"}}'
        take
        while [ ! -f "$log.finish" ]; do sleep 0.02; done
        emit '{"jsonrpc":"2.0","id":3,"result":{"stopReason":"end_turn"}}'
        hold
        """, provider: .antigravity, tools: tools, recorder: recorder)
        defer { runtime.stop(); fixture.remove() }

        try await runtime.send(text: "Run mutations", model: nil, reasoningEffort: nil)
        try await wait(until: { (try? fixture.messages().count) ?? 0 >= 3 })
        let (url, auth) = try httpEndpoint(from: try fixture.messages()[1])

        let firstCall = Task {
            try await self.postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "run_tool", "arguments": ["op": "one"], "_meta": ["toolCallId": "m-1"]],
            ])
        }
        await fulfillment(of: [started], timeout: 3)

        let queuedCall = Task {
            try await self.postMCP(url: url, auth: auth, body: [
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": ["name": "load_toolset", "arguments": ["name": "audio"], "_meta": ["toolCallId": "m-2"]],
            ])
        }
        try await wait(until: { recorder.transcript["m-2"]?.tool?.status == .queued })

        // End the turn while m-1 is running and m-2 is queued.
        try Data().write(to: URL(fileURLWithPath: fixture.log.path + ".finish"))
        try await wait(until: { recorder.statuses.last == .idle })

        let (_, firstJSON) = try await firstCall.value
        let (_, queuedJSON) = try await queuedCall.value
        XCTAssertEqual((firstJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual((queuedJSON?["result"] as? [String: Any])?["isError"] as? Bool, true)
        XCTAssertEqual(recorder.transcript["m-1"]?.tool?.status, .interrupted)
        XCTAssertEqual(recorder.transcript["m-2"]?.tool?.status, .interrupted)

        await gate.release()
        await fulfillment(of: [retired], timeout: 3)
    }

    func testHTTPServerHandlesChunkedTransferEncodingAndKeepAlive() async throws {
        let server = try AcpApplicationMCPServer(transport: .http) { data, reply in
            reply(data)
        }
        defer { server.stop() }
        let url = try XCTUnwrap(server.httpURL)
        let port = try XCTUnwrap(url.port)
        let token = try XCTUnwrap(server.authToken)

        // Open one raw TCP connection and send two keep-alive requests, the first chunked.
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(connected, 0)

        let req1 = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n{\"a\"\r\n3\r\n:1}\r\n0\r\n\r\n"
        let req2 = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer \(token)\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"b\":2}"
        let combined = Data((req1 + req2).utf8)
        _ = combined.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, combined.count) }

        var response = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            response.append(contentsOf: buf[0 ..< n])
        }
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.contains("{\"a\":1}"), "Expected chunked body echo in: \(text)")
        XCTAssertTrue(text.contains("{\"b\":2}"), "Expected second keep-alive body echo in: \(text)")
    }

    // MARK: - End-to-End through AgentRuntimeService

    func testAgentRuntimeServiceBridgesApplicationToolsToAntigravity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("acp-service-tools-\(UUID().uuidString)")
        let workspaceDir = root.appendingPathComponent("project", isDirectory: true)
        let storageDir = root.appendingPathComponent("storage", isDirectory: true)
        try FileManager.default.createDirectory(at: workspaceDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Fake `agy` executable that parses `mcpServers` from `session/new` and calls `tools/list` + `tools/call` via Python.
        let fakeAgy = root.appendingPathComponent("fake-agy")
        let script = """
        #!/usr/bin/env python3
        import json, sys, urllib.request

        def emit(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        mcp_url = None
        mcp_auth = None
        for line in sys.stdin:
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                emit({"jsonrpc": "2.0", "id": mid, "result": {
                    "protocolVersion": 1,
                    "agentCapabilities": {"loadSession": True, "sessionCapabilities": {"resume": {}}}
                }})
            elif method == "session/new":
                servers = msg["params"].get("mcpServers", [])
                if servers:
                    mcp_url = servers[0]["url"]
                    for h in servers[0].get("headers", []):
                        if h["name"].lower() == "authorization":
                            mcp_auth = h["value"]
                emit({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-svc-1"}})
            elif method == "session/prompt":
                def rpc(payload):
                    req = urllib.request.Request(mcp_url, data=json.dumps(payload).encode(), headers={
                        "Content-Type": "application/json",
                        "Authorization": mcp_auth,
                    })
                    with urllib.request.urlopen(req, timeout=5) as resp:
                        return json.loads(resp.read().decode())
                listed = rpc({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {}})
                names = [t["name"] for t in listed["result"]["tools"]]
                called = rpc({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {
                    "name": "get_project", "arguments": {"includeAssets": True}, "_meta": {"toolCallId": "svc-call-1"}
                }})
                reply_text = called["result"]["content"][0]["text"]
                emit({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "sessionId": "agy-svc-1",
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"{','.join(names)}|{reply_text}"}}
                }})
                emit({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        try script.write(to: fakeAgy, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let project = ProjectId()
        let session = SessionId()
        let tools = AgentToolConfiguration(filmatteDefinitions, access: .applicationOnly) { call in
            .init(text: "FilmatteProject:\(call.name)",
                  images: [.init(name: "preview.png", mimeType: "image/png", data: Data([0x89, 0x50, 0x4E, 0x47]))])
        }
        let service = try AgentRuntimeService(
            storageDirectory: storageDir,
            executables: [.antigravity: fakeAgy],
            tools: tools,
            projectDirectory: { _ in workspaceDir })
        defer { service.shutdown() }

        _ = try await service.handle(.create(session: session, project: project, provider: .antigravity))
        _ = try await service.handle(.send(session: session, text: "Inspect", model: nil,
                                           reasoningEffort: nil, provider: .antigravity, attachments: nil))

        var finalSnapshot: AgentChatSnapshot?
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let snap = try await service.handle(.read(session: session))
            if snap.status == .idle {
                finalSnapshot = snap
                break
            }
            if snap.status == .failed {
                XCTFail("Conversation failed: \(snap.items)")
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        let snapshot = try XCTUnwrap(finalSnapshot)
        let assistant = try XCTUnwrap(snapshot.items.first { $0.kind == .assistant })
        XCTAssertEqual(assistant.text, "get_project,load_toolset,run_tool|FilmatteProject:get_project")
        let toolItem = try XCTUnwrap(snapshot.items.first { $0.id == "svc-call-1" })
        XCTAssertEqual(toolItem.tool?.isApplicationTool, true)
        XCTAssertEqual(toolItem.tool?.status, .completed)
        XCTAssertEqual(toolItem.attachments?.count, 1)
    }
}
