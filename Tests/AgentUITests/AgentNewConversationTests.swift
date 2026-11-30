import AgentCore
import AppKit
import XCTest
@testable import AgentUI

@MainActor
final class AgentNewConversationTests: XCTestCase {
    private let opus = AgentModelDescriptor(id: "opus", title: "Opus 5.5", reasoningEfforts: [.low, .medium, .high],
                                            defaultReasoningEffort: .medium, isDefault: true)
    private let sonnet = AgentModelDescriptor(id: "sonnet", title: "Sonnet 5.5", reasoningEfforts: [.low])

    private func chooser(health: [AgentProviderHealth] = [], preferences: AgentComposerPreferences? = nil) -> AgentNewConversation {
        let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")
        let off = AgentProviderConfig(id: "codex", kind: .codex, enabled: false)
        let state = AgentProvidersState(settings: AgentProviderSettings(providers: [.builtIn(.claude), work, off]), health: health)
        return AgentNewConversation(providers: { state }, models: { [opus, sonnet] config, _ in
            config.id == "claude-work" ? [sonnet] : [opus, sonnet]
        }, preferences: preferences)
    }

    func testItChoosesAProviderModelAndEffortForANewConversation() async {
        let chooser = chooser()
        await chooser.load()
        XCTAssertEqual(chooser.providers.map(\.id), ["claude", "claude-work"], "turned-off providers aren't offered")
        XCTAssertEqual(chooser.preferences?.provider, .claude)
        XCTAssertEqual(chooser.selectedModel?.id, "opus", "the provider's default model")
        XCTAssertEqual(chooser.efforts, [.low, .medium, .high])
        XCTAssertEqual(chooser.title, "Opus 5.5")

        chooser.select(effort: .high)
        XCTAssertEqual(chooser.title, "Opus 5.5 · High")
        chooser.select(effort: AgentReasoningEffort(rawValue: "unheard-of"))
        XCTAssertEqual(chooser.preferences?.effort, .high, "an effort the model lacks isn't chosen")

        chooser.select(provider: "claude-work", model: "sonnet")
        XCTAssertEqual(chooser.preferences?.providerID, "claude-work")
        XCTAssertEqual(chooser.preferences?.model, "sonnet")
        XCTAssertNil(chooser.preferences?.effort, "the effort follows what the new model offers")
    }

    func testTheMenuOffersOnlyModelsAndEffortAndSaysWhyAProviderCantRun() async throws {
        let signedOut = AgentProviderHealth(provider: "claude-work", installed: true, auth: .signedOut, checkedAt: Date(),
                                            status: .error, signInCommand: "claude login")
        let chooser = chooser(health: [signedOut])
        await chooser.load()
        let menu = chooser.makeMenu()
        XCTAssertEqual(menu.items.filter { !$0.isSeparatorItem }.map(\.title), ["Claude Code", "Work", "Effort"])
        let work = try XCTUnwrap(menu.items.first { $0.title == "Work" }?.submenu)
        XCTAssertEqual(work.items.first?.title, "Not signed in")
        XCTAssertFalse(work.items.contains { $0.isEnabled && $0.title == "Sonnet 5.5" }, "a provider that can't run can't be chosen")
        let all = menu.items.flatMap { [$0] + ($0.submenu?.items ?? []) }.map(\.title)
        XCTAssertFalse(all.contains { $0.contains("Settings") || $0.contains("Refresh") || $0.contains("Sign In") })

        let claude = try XCTUnwrap(menu.items.first?.submenu)
        let sonnet = try XCTUnwrap(claude.items.first { $0.title == "Sonnet 5.5" })
        _ = (sonnet.target as? NSObject)?.perform(try XCTUnwrap(sonnet.action), with: sonnet)
        XCTAssertEqual(chooser.preferences?.model, "sonnet")
        XCTAssertEqual(chooser.preferences?.providerID, nil, "a built-in provider is named by its kind")
    }

    func testAHostsSavedChoiceIsKeptWhileItsProviderCanStartOne() async {
        let saved = AgentComposerPreferences(provider: .claude, providerID: "claude-work", model: "sonnet", effort: .low, access: .standard)
        let chooser = chooser(preferences: saved)
        await chooser.load()
        XCTAssertEqual(chooser.preferences, saved)
        let gone = AgentComposerPreferences(provider: .claude, providerID: "claude-gone", model: "opus", effort: nil, access: nil)
        let fallback = self.chooser(preferences: gone)
        await fallback.load()
        XCTAssertEqual(fallback.preferences?.providerID, nil)
        XCTAssertEqual(fallback.preferences?.provider, .claude)
    }

    func testTheHistoryListsKeptThenProviderConversationsAndContinuesThem() async throws {
        let project = ProjectId(), current = SessionId()
        let kept = AgentSavedConversation(session: SessionId(), project: project, provider: .codex, title: "Old work",
                                          origin: .closed, closedAt: Date(), messages: 4)
        let mine = AgentSavedConversation(session: current, project: project, provider: .claude, title: "This one",
                                          origin: .closed, closedAt: Date(), messages: 1)
        let saved = AgentHistoryEntry(provider: .claude, providerSession: "abc-123", title: "Fix the build", updatedAt: Date(), providerID: "claude-work")
        var deleted: [SessionId] = []
        var imported: [(AgentHistoryEntry, SessionId)] = []
        let history = AgentConversationHistory(
            project: project, excluding: current,
            providers: { [AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")] },
            history: { AgentHistoryReply(entries: [saved]) },
            importHistory: { entry, session in
                imported.append((entry, session))
                return AgentChatSnapshot(session: session, project: project, provider: .claude, revision: 1)
            },
            library: { request in
                switch request {
                case .list: return .list([kept, mine])
                case .delete(let session, _): deleted.append(session); return .deleted(session)
                case .reopen(let session): return .snapshot(AgentChatSnapshot(session: session, project: project, provider: .codex, revision: 1))
                default: throw ModelError("unexpected")
                }
            })
        try await history.load()
        XCTAssertEqual(history.entries.map(\.title), ["Old work", "Fix the build"], "the conversation showing it is left out")
        XCTAssertTrue(history.entries[1].detail.hasPrefix("Claude Code · Work · "))
        XCTAssertEqual(history.search("fix build").map(\.title), ["Fix the build"])
        XCTAssertEqual(history.search("codex").map(\.title), ["Old work"])
        XCTAssertTrue(history.entries[0].canDelete)
        XCTAssertFalse(history.entries[1].canDelete)

        let target = SessionId()
        let snapshot = try await history.continue(history.entries[1], in: target)
        XCTAssertEqual(snapshot.session, target)
        XCTAssertEqual(imported.first?.0, saved)

        try await history.delete(history.entries[0])
        XCTAssertEqual(deleted, [kept.session])
        XCTAssertEqual(history.entries.map(\.title), ["Fix the build"])
        do {
            try await history.delete(history.entries[0])
            XCTFail("a provider's conversation can't be deleted")
        } catch {}
    }

    func testAHostShowsTheHistoryInItsOwnView() async throws {
        let session = SessionId(), project = ProjectId()
        var connection = AgentConnection(session: session, project: project, provider: .claude, request: { _ in
            AgentChatSnapshot(session: session, project: project, provider: .claude, status: .idle, revision: 1)
        }, observe: { AsyncStream { $0.finish() } })
        connection.history = { AgentHistoryReply(entries: [AgentHistoryEntry(provider: .claude, providerSession: "s1", title: "Earlier", updatedAt: Date())]) }
        var shown: AgentConversationHistory?
        var host = AgentHostServices()
        host.presentHistory = { history, _ in shown = history }
        let conversation = AgentConversationViewController(connection: connection, host: host)
        defer { conversation.dispose() }
        XCTAssertTrue(conversation.showHistory())
        let history = try XCTUnwrap(shown, "the host's view replaces AgentKit's picker")
        try await history.load()
        XCTAssertEqual(history.entries.map(\.title), ["Earlier"])
        XCTAssertEqual(conversation.newConversationPreferences.provider, .claude)
    }
}
