import AppKit
import XCTest
import AgentCore
@testable import AgentUI

/// Model and effort changes apply in place on every provider, so agents running in the
/// background carry on without a question; a change that restarts the provider, which
/// stops them, still asks first.
@MainActor
final class AgentRestartConfirmationTests: XCTestCase {
    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    private func pane(provider: AgentChatProvider, effort: AgentReasoningEffort? = nil) async throws -> AgentPaneController {
        _ = NSApplication.shared
        let session = SessionId(), project = ProjectId()
        var snapshot = AgentChatSnapshot(session: session, project: project, provider: provider, providerSession: "thread",
                                         reasoningEffort: effort, status: .idle, revision: 2,
                                         items: [AgentChatItem(kind: .user, text: "Audit the fixtures")])
        snapshot.subagents = [AgentSubagent(id: "task", description: "Audit fixtures", background: true)]
        let pane = AgentPaneController(session: session, project: project, provider: provider) { [snapshot] _ in snapshot }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        return pane
    }

    func testModelChangesWhileAgentsRunDontAskOnAnyProvider() async throws {
        for provider in [AgentChatProvider.claude, .codex, .openCode] {
            let pane = try await pane(provider: provider)
            defer { pane.dispose() }
            var asked = 0
            pane.confirmAgentRestart = { _ in asked += 1; return false }
            pane.selectModel(provider: provider, model: "another-model")
            try await wait { pane.selection.model == "another-model" }
            XCTAssertEqual(asked, 0, "\(provider.name) changes model in place")
        }
    }

    func testAnotherProviderTakingOverWhileAgentsRunAsksFirst() async throws {
        let pane = try await pane(provider: .codex)
        defer { pane.dispose() }
        pane.confirmProviderHandoff = { _ in true }
        var running: [Int] = []
        var answer = false
        pane.confirmAgentRestart = { count in running.append(count); return answer }
        pane.selectModel(provider: .claude, model: "claude-opus-5-5")
        try await wait { running == [1] }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(pane.selection.provider, .codex, "Cancelling keeps the running agents")
        answer = true
        pane.selectModel(provider: .claude, model: "claude-opus-5-5")
        try await wait { pane.selection.provider == .claude }
    }

    func testClearingClaudesEffortWhileAgentsRunAsksFirst() async throws {
        let pane = try await pane(provider: .claude, effort: .high)
        defer { pane.dispose() }
        try XCTSkipUnless(pane.surface.effort.isEnabled, "This pane offers no effort without a model catalog")
        XCTAssertEqual(pane.reasoningEffort, .high)
        var asked = 0
        pane.confirmAgentRestart = { _ in asked += 1; return false }
        pane.selectEffort(nil)
        try await wait { asked == 1 }
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(pane.reasoningEffort, .high, "Back to the default restarts Claude, so it asked and kept the choice")
    }
}
