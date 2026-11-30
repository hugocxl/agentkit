import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// A backend's providers held in memory, recording what agent settings ask of it.
private final class FakeProviders: @unchecked Sendable {
    private let lock = NSLock()
    private var settings: AgentProviderSettings
    private var health: [AgentProviderHealth]
    private(set) var writes: [AgentProviderSettings] = []
    private(set) var maintained: [String] = []
    private(set) var modelRefreshes: [Bool] = []
    var failWrites = false

    init(_ settings: AgentProviderSettings, health: [AgentProviderHealth] = []) {
        self.settings = settings
        self.health = health
    }

    var state: AgentProvidersState { lock.withLock { AgentProvidersState(settings: settings, health: health) } }
    var writeCount: Int { lock.withLock { writes.count } }

    var management: AgentProviderManagement {
        AgentProviderManagement(
            state: { [self] in state },
            check: { [self] in state },
            write: { [self] next in
                try lock.withLock {
                    if failWrites { throw ModelError("The backend refused.") }
                    settings = next
                    writes.append(next)
                }
                return state
            },
            maintain: { [self] id, _ in
                lock.withLock { maintained.append(id) }
                return state
            },
            probe: { config in
                AgentProviderHealth(provider: config.id, installed: true, version: "2.1.400", auth: .signedIn,
                                    email: "me@example.com", checkedAt: Date(), executablePath: "/opt/homebrew/bin/\(config.kind.spec.executable ?? "agent")")
            },
            models: { [self] config, refresh in
                lock.withLock { modelRefreshes.append(refresh) }
                return config.models.arrange([AgentModelDescriptor(id: "\(config.id)-fast", title: "Fast", reasoningEfforts: [], isDefault: true),
                                              AgentModelDescriptor(id: "\(config.id)-deep", title: "Deep", reasoningEfforts: [.high])])
            })
    }
}

@MainActor
final class AgentSettingsWindowTests: XCTestCase {
    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Agent settings did not settle")
    }

    func testTheModelSavesChangesInOrderAndArrangesModels() async throws {
        let claude = AgentProviderConfig.builtIn(.claude)
        let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work", home: "~/.claude-work")
        let backend = FakeProviders(AgentProviderSettings(providers: [claude, work]))
        let model = AgentProvidersModel(backend.management)
        await model.reload()
        XCTAssertEqual(model.providers.map(\.id), ["claude", "claude-work"])

        model.update("claude-work", .name) { $0.name = "Office" }
        model.setArguments("--chrome 'two words'", for: "claude-work")
        XCTAssertEqual(model.provider("claude-work")?.name, "Office", "a change shows before the backend answers")
        try await wait { backend.writeCount == 2 }
        XCTAssertEqual(backend.state.settings.provider("claude-work")?.arguments, ["--chrome", "two words"])

        model.setArguments("--x 'open", for: "claude-work")
        XCTAssertEqual(model.errors[.arguments], "Close the quote in the launch arguments.")
        model.setAutoCompact("50", for: "claude")
        XCTAssertEqual(model.errors[.autoCompact], "Enter a number from 100,000 to 1,000,000.")
        XCTAssertFalse(model.setVariable("1BAD", value: "x", for: "claude"))
        XCTAssertTrue(model.setVariable("ANTHROPIC_BASE_URL", value: "https://example.com", for: "claude"))

        model.loadModels("claude-work")
        try await wait { model.models["claude-work"]?.count == 2 }
        XCTAssertFalse(model.canMove("claude-work-fast", by: -1, for: "claude-work"))
        model.move("claude-work-deep", by: -1, for: "claude-work")
        XCTAssertEqual(model.models["claude-work"]?.map(\.id), ["claude-work-deep", "claude-work-fast"], "the list follows at once")
        model.setFavorite(true, model: "claude-work-fast", for: "claude-work")
        XCTAssertEqual(model.models["claude-work"]?.first?.id, "claude-work-fast", "favorites come first")
        XCTAssertFalse(model.canMove("claude-work-deep", by: -1, for: "claude-work"), "a model moves only among its own group")
        model.setShown(false, model: "claude-work-deep", for: "claude-work")
        XCTAssertTrue(model.addCustomModel("claude-next", for: "claude-work"))
        XCTAssertFalse(model.addCustomModel("claude-next", for: "claude-work"))
        XCTAssertEqual(model.errors[.customModel], "claude-next is already listed.")
        try await wait { backend.state.settings.provider("claude-work")?.models.custom.map(\.id) == ["claude-next"] }
        let saved = try XCTUnwrap(backend.state.settings.provider("claude-work")?.models)
        XCTAssertEqual(saved.favorites, ["claude-work-fast"])
        XCTAssertEqual(saved.hidden, ["claude-work-deep"])
        model.removeCustomModel("claude-next", for: "claude-work")
        XCTAssertFalse(model.models["claude-work"]?.contains { $0.id == "claude-next" } ?? true)

        let reloaded = expectation(forNotification: .agentProviderSettingsDidChange, object: nil)
        model.loadModels("claude", refresh: true)
        await fulfillment(of: [reloaded], timeout: 5)
        XCTAssertEqual(backend.modelRefreshes.last, true)
    }

    func testAFailedSaveShowsTheBackendsProvidersAgainWithTheReason() async throws {
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.codex)]))
        let model = AgentProvidersModel(backend.management)
        await model.reload()
        backend.failWrites = true
        model.update("codex", .executable) { $0.executable = "/nowhere/codex" }
        try await wait { model.errors[.executable] == "The backend refused." && model.provider("codex")?.executable == nil }
        model.clearErrors()
        XCTAssertNil(model.errors[.executable])
        XCTAssertFalse(model.add(.builtIn(.codex)), "an ID is never added twice")
        XCTAssertEqual(model.errors[.providers], "Another provider has the ID “codex”.")
    }

    func testTheAddProviderFormWalksThroughProviderIdentityAndConfig() async throws {
        _ = NSApplication.shared
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude)]))
        var added: AgentProviderConfig?
        let form = AgentAddProviderSheet(state: backend.state, theme: .shared, probe: backend.management.probe.map { probe in { await probe($0) } },
                                         detected: [.codex: "/Users/me/.nvm/versions/node/v22/bin/codex"]) { added = $0 }
        defer { form.dismiss() }
        XCTAssertEqual(form.step, .provider)
        XCTAssertEqual(form.draft.kind, .codex, "a found CLI not added yet comes first")
        XCTAssertEqual(form.draft.executable, "codex", "a path pinned to one Node version keeps only its name")
        XCTAssertEqual(form.tiles.count, backend.state.kinds.count)
        try await wait { form.tiles[.claude]?.detail == "Added · 2.1.400 · me@example.com" }

        form.choose(.claude)
        XCTAssertEqual(form.tiles[.claude]?.isSelected, true)
        form.next()
        XCTAssertEqual(form.step, .identity)
        form.next()
        XCTAssertEqual(form.step, .identity, "a second account needs a label")
        form.labelField?.stringValue = "Work"
        form.labelField?.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        XCTAssertEqual(form.idField?.stringValue, "claude-work")
        form.chooseAccent("#1F6FEB")
        form.next()
        XCTAssertEqual(form.step, .config)
        XCTAssertEqual(form.draft.home, "~/.claude-work", "another account signs in from a folder of its own")
        form.back()
        XCTAssertEqual(form.step, .identity)
        form.next()
        form.next()
        let config = try XCTUnwrap(added)
        XCTAssertEqual(config.id, "claude-work")
        XCTAssertEqual(config.name, "Work")
        XCTAssertEqual(config.accentColor, "#1F6FEB")
        XCTAssertEqual(config.home, "~/.claude-work")
    }

    func testTheWindowShowsABackendsProvidersAndOpensPages() async throws {
        _ = NSApplication.shared
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude), AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")]))
        let settings = AgentSettingsWindowController.show(backend.management, provider: "claude-work")
        defer { settings.close() }
        let first = try XCTUnwrap(settings.model)
        try await wait { first.state != nil }
        XCTAssertEqual(settings.navigation.path, ["claude-work"])
        XCTAssertEqual(settings.window?.isVisible, true)

        let other = FakeProviders(AgentProviderSettings())
        let reopened = AgentSettingsWindowController.show(other.management, addProvider: true)
        XCTAssertTrue(reopened === settings, "one window serves every backend")
        XCTAssertFalse(reopened.model === first, "another backend's providers never show")
        XCTAssertEqual(reopened.navigation.path, [])
        try await wait { reopened.model?.state != nil }
        XCTAssertEqual(reopened.model?.providers, [])
    }

    func testAConversationOpensItsBackendsSettings() async throws {
        _ = NSApplication.shared
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude)]))
        let session = SessionId(), project = ProjectId()
        var connection = AgentConnection(session: session, project: project, provider: .claude, request: { request in
            AgentChatSnapshot(session: session, project: project, provider: .claude, status: .idle, revision: 1)
        }, observe: { AsyncStream { $0.finish() } })
        connection.providers = { backend.state }
        connection.providerManagement = backend.management
        let conversation = AgentConversationViewController(connection: connection)
        defer { conversation.dispose() }
        XCTAssertTrue(conversation.showAgentSettings(provider: "claude"))
        try await wait { NSApp.windows.contains { $0.title == "Agents" || $0.title == "Claude Code" } }
        NSApp.windows.first { $0.windowController is AgentSettingsWindowController }?.close()
    }
}
