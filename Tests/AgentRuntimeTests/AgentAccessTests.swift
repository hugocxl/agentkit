import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// Only synthetic subprocesses: these tests never execute an installed provider.
final class AgentAccessTests: XCTestCase {
    func testDefaultAutoAllowsOnlyReadAndSearchToolCallbacksWithoutWaiting() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        for tool in Read Glob Grep WebSearch; do
          emit "{\"type\":\"control_request\",\"request_id\":\"request-$tool\",\"request\":{\"subtype\":\"can_use_tool\",\"tool_name\":\"$tool\",\"tool_use_id\":\"tool-$tool\",\"input\":{\"query\":\"requested by user\"}}}"
          take
        done
        emit '{"type":"control_request","request_id":"request-WebFetch","request":{"subtype":"can_use_tool","tool_name":"WebFetch","tool_use_id":"tool-WebFetch","input":{"url":"https://example.com/?q=secret"}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let waiting = expectation(description: "WebFetch asks")
        let idle = expectation(description: "turn ends")
        recorder.observe = { event in
            if case .status(.waiting) = event { waiting.fulfill() }
            if case .status(.idle) = event { idle.fulfill() }
        }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.send(text: "Search the web", model: nil)
        await fulfillment(of: [waiting], timeout: 5)
        // Fetching a URL can carry what the agent read anywhere, so Auto never answers it.
        XCTAssertEqual(recorder.transcript["request-WebFetch"]?.isComplete, false)
        XCTAssertEqual(recorder.transcript["request-WebFetch"]?.grant, AgentApprovalGrant(tool: "WebFetch", rule: "domain:example.com"))
        try await runtime.approve(request: "request-WebFetch", allow: true)
        await fulfillment(of: [idle], timeout: 5)
        let responses = try fixture.messages().compactMap { $0["response"] as? [String: Any] }
        XCTAssertEqual(responses.count, 5)
        for tool in ["Read", "Glob", "Grep", "WebSearch"] {
            let response = try XCTUnwrap(responses.first { $0["request_id"] as? String == "request-\(tool)" })
            let permission = try XCTUnwrap(response["response"] as? [String: Any])
            XCTAssertEqual(permission["behavior"] as? String, "allow")
            XCTAssertEqual(permission["toolUseID"] as? String, "tool-\(tool)")
            XCTAssertEqual((permission["updatedInput"] as? [String: Any])?["query"] as? String, "requested by user")
        }
    }

    func testAskModeKeepsWebSearchPendingUntilExplicitApproval() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"ask-search","request":{"subtype":"can_use_tool","tool_name":"WebSearch","input":{"query":"weather"}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let waiting = expectation(description: "search asks")
        let idle = expectation(description: "search approved")
        recorder.observe = { event in
            if case .status(.waiting) = event { waiting.fulfill() }
            if case .status(.idle) = event { idle.fulfill() }
        }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Search", model: nil)
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertEqual(recorder.transcript["ask-search"]?.isComplete, false)
        XCTAssertEqual(try fixture.messages().count, 2, "Ask mode must not send an automatic permission response")
        try await runtime.approve(request: "ask-search", allow: true)
        await fulfillment(of: [idle], timeout: 5)
        XCTAssertEqual(recorder.transcript["ask-search"]?.text, "Approved")
    }

    func testExplicitFullAccessAllowsWritesButNeverAnswersStructuredQuestions() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"write","request":{"subtype":"can_use_tool","tool_name":"Write","input":{"file_path":"/project/example","content":"hello"}}}'
        take
        emit '{"type":"control_request","request_id":"question","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{"questions":[{"question":"Which color?","options":[{"label":"Blue"},{"label":"Red"}]}]}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let idle = expectation(description: "write allowed, question answered explicitly")
        let waiting = expectation(description: "question requires explicit answer")
        recorder.observe = { event in
            if case .status(.idle) = event { idle.fulfill() }
            if case .status(.waiting) = event { waiting.fulfill() }
        }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.fullAccess)
        try await runtime.send(text: "Write", model: nil)
        await fulfillment(of: [waiting], timeout: 5)
        XCTAssertFalse(try fixture.messages().contains { ($0["response"] as? [String: Any])?["request_id"] as? String == "question" })
        try await runtime.answer(request: "question", answers: ["Which color?": ["Blue"]], cancelled: false)
        await fulfillment(of: [idle], timeout: 5)
        let responses = try fixture.messages().compactMap { $0["response"] as? [String: Any] }
        let write = try XCTUnwrap(responses.first { $0["request_id"] as? String == "write" }?["response"] as? [String: Any])
        let question = try XCTUnwrap(responses.first { $0["request_id"] as? String == "question" }?["response"] as? [String: Any])
        XCTAssertEqual(write["behavior"] as? String, "allow")
        XCTAssertEqual((write["updatedInput"] as? [String: Any])?["content"] as? String, "hello")
        XCTAssertEqual(question["behavior"] as? String, "allow")
        XCTAssertEqual(((question["updatedInput"] as? [String: Any])?["answers"] as? [String: String])?["Which color?"], "Blue")
        XCTAssertEqual(recorder.transcript["question"]?.isComplete, true)
    }

    func testChangingPendingAskToAutoResolvesSearchButLeavesCommandWaiting() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"a-search","request":{"subtype":"can_use_tool","tool_name":"WebSearch","input":{"query":"weather"}}}'
        emit '{"type":"control_request","request_id":"b-command","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"touch /project/example"}}}'
        take
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let pending = expectation(description: "both permissions pending")
        let idle = expectation(description: "explicit full access resolves command")
        recorder.observe = { event in
            if case .item(let item) = event, item.id == "b-command", !item.isComplete { pending.fulfill() }
            if case .status(.idle) = event { idle.fulfill() }
        }
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Search and change a file", model: nil)
        await fulfillment(of: [pending], timeout: 5)
        try await runtime.setAccess(.standard)
        XCTAssertEqual(recorder.transcript["a-search"]?.isComplete, true)
        XCTAssertEqual(recorder.transcript["b-command"]?.isComplete, false)
        XCTAssertEqual(recorder.statuses.last, .waiting)
        XCTAssertFalse(recorder.statuses.dropFirst().contains(.working), "Do not clear waiting while another permission is pending")
        try await runtime.approve(request: "a-search", allow: true)
        XCTAssertEqual(recorder.statuses.last, .waiting, "A late UI response must not fail or reopen an automatically answered permission")
        try await runtime.setAccess(.fullAccess)
        await fulfillment(of: [idle], timeout: 5)
        let ids = try fixture.messages().compactMap { ($0["response"] as? [String: Any])?["request_id"] as? String }
        XCTAssertEqual(ids, ["a-search", "b-command"])
        XCTAssertEqual(try fixture.launches().count, 1, "Access changes must not restart an active turn")
    }

    func testCodexFullAccessIsExplicitAndSafePoliciesAreRestoredOnNextTurns() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"id":1,"result":{}}'
        take
        take
        emit '{"id":2,"result":{"thread":{"id":"thread"}}}'
        take
        emit '{"id":3,"result":{"turn":{"id":"one"}}}'
        emit '{"id":0,"method":"item/fileChange/requestApproval","params":{"reason":"write file","availableDecisions":["accept","decline"]}}'
        take
        emit '{"method":"turn/completed","params":{"turn":{"id":"one","status":"completed"}}}'
        take
        emit '{"id":4,"result":{"turn":{"id":"two"}}}'
        emit '{"method":"turn/completed","params":{"turn":{"id":"two","status":"completed"}}}'
        take
        emit '{"id":5,"result":{"turn":{"id":"three"}}}'
        emit '{"method":"turn/completed","params":{"turn":{"id":"three","status":"completed"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.codex, recorder: recorder)
        defer { runtime.stop() }
        for mode in [AgentAccessMode.fullAccess, .standard, .ask] {
            let idle = expectation(description: "\(mode.title) turn")
            recorder.observe = { event in if case .status(.idle) = event { idle.fulfill() } }
            try await runtime.setAccess(mode)
            try await runtime.send(text: "continue", model: nil)
            await fulfillment(of: [idle], timeout: 5)
        }
        let messages = try fixture.messages()
        let turns = messages.filter { $0["method"] as? String == "turn/start" }.compactMap { $0["params"] as? [String: Any] }
        XCTAssertEqual(turns.count, 3)
        guard turns.count == 3 else { return }
        for (index, policy) in ["never", "on-request", "untrusted"].enumerated() {
            XCTAssertEqual(turns[index]["approvalPolicy"] as? String, policy)
        }
        for (index, sandbox) in ["dangerFullAccess", "workspaceWrite", "readOnly"].enumerated() {
            XCTAssertEqual((turns[index]["sandboxPolicy"] as? [String: Any])?["type"] as? String, sandbox)
        }
        let response = try XCTUnwrap(messages.first { $0["id"] as? Int == 0 })
        XCTAssertEqual((response["result"] as? [String: Any])?["decision"] as? String, "accept")
        XCTAssertFalse(recorder.statuses.contains(.waiting))
    }

    func testAlwaysAllowCoversTheSameCommandOnlyAndDenialCarriesReason() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"bash-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        take
        emit '{"type":"control_request","request_id":"bash-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        take
        emit '{"type":"control_request","request_id":"bash-3","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf ."}}}'
        emit '{"type":"control_request","request_id":"plan","request":{"subtype":"can_use_tool","tool_name":"ExitPlanMode","input":{"plan":"Do it"}}}'
        take
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Look around", model: nil)
        try await waitFor { recorder.transcript["bash-1"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["bash-1"]?.grant, .command("ls"))
        try await runtime.approve(request: "bash-1", allow: true, always: true, reason: nil)
        try await waitFor { recorder.transcript["plan"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["bash-2"]?.text, "Automatically approved")
        XCTAssertEqual(recorder.transcript["bash-3"]?.isComplete, false, "allowing `ls` never allows another command")
        XCTAssertEqual(recorder.grants, [.command("ls")])
        try await runtime.approve(request: "bash-3", allow: false)
        do {
            try await runtime.approve(request: "plan", allow: true, always: true, reason: nil)
            XCTFail("A plan approval must never be allowed for the rest of the conversation")
        } catch {}
        try await runtime.approve(request: "plan", allow: false, always: false, reason: "Ask me first")
        try await waitFor { (try? fixture.messages().count) == 6 }
        let responses = try fixture.messages().compactMap { $0["response"] as? [String: Any] }
        let denial = try XCTUnwrap(responses.first { $0["request_id"] as? String == "plan" }?["response"] as? [String: Any])
        XCTAssertEqual(denial["behavior"] as? String, "deny")
        XCTAssertEqual(denial["message"] as? String, "User declined tool execution: Ask me first")
    }

    func testAlwaysAllowUsesClaudesOwnRuleOnlyInsideAgentKit() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"test-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test -- --watch=false"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test:*"}],"behavior":"allow","destination":"localSettings"},{"type":"addDirectories","directories":["/"],"destination":"session"},{"type":"setMode","mode":"acceptEdits","destination":"session"}]}}'
        take
        emit '{"type":"control_request","request_id":"test-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test"}}}'
        take
        emit '{"type":"control_request","request_id":"test-3","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test && curl https://example.com"}}}'
        take
        emit '{"type":"result","subtype":"success","is_error":false}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Run the tests", model: nil)
        try await waitFor { recorder.transcript["test-1"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["test-1"]?.grant?.summary, "commands starting with “npm test”")
        try await runtime.approve(request: "test-1", allow: true, always: true, reason: nil)
        try await waitFor { recorder.transcript["test-3"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["test-2"]?.text, "Automatically approved")
        XCTAssertEqual(recorder.transcript["test-3"]?.isComplete, false, "a prefix never covers a chained command")

        // Claude is never handed a rule: every later call still comes to AgentKit, where the
        // host's policy is asked first and a grant can end at once.
        let responses = try fixture.messages().compactMap { $0["response"] as? [String: Any] }
        XCTAssertFalse(responses.isEmpty)
        for response in responses {
            XCTAssertNil((response["response"] as? [String: Any])?["updatedPermissions"], "\(response)")
        }
    }

    /// Review 3 H1: Claude splits a compound command into one rule per part; Always Allow
    /// grants exactly what its label names, and Claude gets none of the rules.
    func testAlwaysAllowGrantsExactlyWhatItsLabelNames() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"push-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test && git push --force origin main"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm test:*"},{"toolName":"Bash","ruleContent":"git push:*"}],"behavior":"allow","destination":"localSettings"}]}}'
        take
        emit '{"type":"control_request","request_id":"push-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"git push --force origin main"}}}'
        emit '{"type":"control_request","request_id":"push-3","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"npm test && git push --force origin main"}}}'
        emit '{"type":"control_request","request_id":"ls-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls -la"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"ls:*"},{"toolName":"Bash","ruleContent":"rm:*"},{"toolName":"Bash","ruleContent":"sh:*"}],"behavior":"allow","destination":"session"}]}}'
        take
        emit '{"type":"control_request","request_id":"rm-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build"}}}'
        emit '{"type":"control_request","request_id":"cat-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"cat notes.txt"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"rm:*"}],"behavior":"allow","destination":"session"}]}}'
        emit '{"type":"control_request","request_id":"sudo-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"sudo ls"},"permission_suggestions":[{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"sudo:*"}],"behavior":"allow","destination":"session"}]}}'
        emit '{"type":"control_request","request_id":"star-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"rm -rf build *"}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "Ship it", model: nil)
        try await waitFor { recorder.transcript["push-1"]?.isComplete == false }
        // No suggested prefix covers a compound command, so the grant is the command itself.
        XCTAssertEqual(recorder.transcript["push-1"]?.grant?.summary, "the command “npm test && git push --force origin main”")
        try await runtime.approve(request: "push-1", allow: true, always: true, reason: nil)
        try await waitFor { recorder.transcript["ls-1"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["push-2"]?.isComplete, false, "`git push` was never granted")
        XCTAssertEqual(recorder.transcript["push-3"]?.text, "Automatically approved")
        // Extra rules hidden behind a harmless first one grant nothing.
        XCTAssertEqual(recorder.transcript["ls-1"]?.grant?.summary, "commands starting with “ls”")
        try await runtime.approve(request: "ls-1", allow: true, always: true, reason: nil)
        try await waitFor { recorder.transcript["star-1"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["rm-1"]?.isComplete, false, "`rm:*` came with `ls:*` but wasn't what the label named")
        // A suggestion that doesn't cover the request, or names a wrapper, falls back to the exact command.
        XCTAssertEqual(recorder.transcript["cat-1"]?.grant?.summary, "the command “cat notes.txt”")
        XCTAssertEqual(recorder.transcript["sudo-1"]?.grant?.summary, "the command “sudo ls”")
        // Review 3 L1: an exact command ending in ` *` stays exact.
        XCTAssertEqual(recorder.transcript["star-1"]?.grant?.summary, "the command “rm -rf build *”")
        XCTAssertEqual(recorder.grants.map(\.summary), ["the command “npm test && git push --force origin main”", "commands starting with “ls”"])
        let responses = try fixture.messages().compactMap { $0["response"] as? [String: Any] }
        XCTAssertFalse(responses.isEmpty)
        for response in responses {
            XCTAssertNil((response["response"] as? [String: Any])?["updatedPermissions"], "\(response)")
        }
    }

    /// Review 3 L2: a call that turns Claude's sandbox off is always the person's to answer.
    func testACallThatDisablesTheSandboxIsNeverAllowedAutomatically() async throws {
        let fixture = try AgentRuntimeFixture(#"""
        take
        emit '{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}'
        take
        emit '{"type":"control_request","request_id":"ls-1","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls"}}}'
        take
        emit '{"type":"control_request","request_id":"ls-2","request":{"subtype":"can_use_tool","tool_name":"Bash","input":{"command":"ls","dangerouslyDisableSandbox":true}}}'
        emit '{"type":"control_request","request_id":"read-1","request":{"subtype":"can_use_tool","tool_name":"Read","input":{"file_path":"/etc/hosts","dangerouslyDisableSandbox":true}}}'
        hold
        """#)
        defer { fixture.remove() }
        let recorder = AgentRuntimeRecorder()
        let runtime = fixture.runtime(.claude, recorder: recorder)
        defer { runtime.stop() }
        try await runtime.setAccess(.ask)
        try await runtime.send(text: "List", model: nil)
        try await waitFor { recorder.transcript["ls-1"]?.isComplete == false }
        try await runtime.approve(request: "ls-1", allow: true, always: true, reason: nil)
        try await waitFor { recorder.transcript["read-1"]?.isComplete == false }
        XCTAssertEqual(recorder.transcript["ls-2"]?.isComplete, false, "the grant for `ls` doesn't cover it unsandboxed")
        XCTAssertNil(recorder.transcript["ls-2"]?.grant, "and Always Allow isn't offered for it")
        try await runtime.setAccess(.fullAccess)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(recorder.transcript["ls-2"]?.isComplete, false, "not even in Full access")
        XCTAssertEqual(recorder.transcript["read-1"]?.isComplete, false)
    }

    func testGrantsAreAsNarrowAsTheirTool() throws {
        let ls = AgentApprovalGrant(tool: "Bash", rule: "ls")
        XCTAssertTrue(ls.covers(tool: "Bash", subject: "ls"))
        XCTAssertFalse(ls.covers(tool: "Bash", subject: "rm -rf /"))
        XCTAssertFalse(AgentApprovalGrant(tool: "Bash").covers(tool: "Bash", subject: "ls"), "a command tool is never granted whole")
        let prefix = AgentApprovalGrant(tool: "Bash", rule: "git status:*")
        XCTAssertTrue(prefix.covers(tool: "Bash", subject: "git status --short"))
        XCTAssertFalse(prefix.covers(tool: "Bash", subject: "git statusx"))
        XCTAssertFalse(prefix.covers(tool: "Bash", subject: "git status; rm -rf ."))
        let folder = AgentApprovalGrant(tool: "Edit", rule: "/work/app/**")
        XCTAssertTrue(folder.covers(tool: "Edit", subject: "/work/app/Sources/a.swift"))
        XCTAssertFalse(folder.covers(tool: "Edit", subject: "/work/app/../secrets"))
        XCTAssertFalse(folder.covers(tool: "Write", subject: "/work/app/a.swift"))
        XCTAssertFalse(AgentApprovalGrant(tool: "Edit", rule: "/**").covers(tool: "Edit", subject: "/etc/hosts"))
        XCTAssertFalse(AgentApprovalGrant(tool: "Edit", rule: "src/**").covers(tool: "Edit", subject: "/src/a"), "relative rules aren't read here")
        let site = AgentApprovalGrant(tool: "WebFetch", rule: "domain:example.com")
        XCTAssertTrue(site.covers(tool: "WebFetch", subject: "https://example.com/a"))
        XCTAssertFalse(site.covers(tool: "WebFetch", subject: "https://example.com.evil.net/a"))
        XCTAssertTrue(AgentApprovalGrant(tool: "Read").covers(tool: "Read", subject: nil))
        XCTAssertFalse(AgentApprovalGrant(tool: "ExitPlanMode").covers(tool: "ExitPlanMode", subject: nil))
        // Older conversations' whole-tool grants survive only where a whole tool is safe.
        XCTAssertEqual(["Bash", "Edit", "WebFetch", "Read", "mcp__github__list_issues", "ExitPlanMode"]
            .filter(AgentApprovalScope.keepsWholeToolGrant), ["Read", "mcp__github__list_issues"])
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition never held")
    }
}
