import AgentCore
import AppKit
import SwiftUI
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
    private(set) var reads = 0
    private(set) var checkedIDs: [Set<String>] = []
    private var followers: [AsyncStream<Void>.Continuation] = []
    var failWrites = false
    /// Whether the backend tells its changes, as `AgentProviderStore` does.
    var tellsChanges = false

    init(_ settings: AgentProviderSettings, health: [AgentProviderHealth] = []) {
        self.settings = settings
        self.health = health
    }

    var state: AgentProvidersState { lock.withLock { AgentProvidersState(settings: settings, health: health) } }

    /// What a check finds from now on, told to followers as a sign-in landing would be.
    func setHealth(_ next: [AgentProviderHealth], tell: Bool = true) {
        let told = lock.withLock { () -> [AsyncStream<Void>.Continuation] in
            health = next
            return followers
        }
        if tell { told.forEach { $0.yield() } }
    }
    var writeCount: Int { lock.withLock { writes.count } }

    private func read() -> AgentProvidersState {
        lock.withLock { reads += 1 }
        return state
    }

    private func check(_ ids: Set<String>) -> AgentProvidersState {
        lock.withLock { checkedIDs.append(ids) }
        return state
    }

    /// A stream told each time `setHealth` changes what checks find.
    func follow() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        lock.withLock { followers.append(continuation) }
        return stream
    }

    var management: AgentProviderManagement {
        var changes: (@Sendable () -> AsyncStream<Void>)?
        if tellsChanges { changes = { [self] in follow() } }
        return AgentProviderManagement(
            state: { [self] in read() },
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
            },
            checkProviders: { [self] ids in check(ids) },
            changes: changes)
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
                                         detected: [.codex: "/Users/me/.nvm/versions/node/v22/bin/codex"]) { added = $0; return true }
        defer { form.dismiss() }
        XCTAssertEqual(form.step, .provider)
        XCTAssertEqual(form.draft.kind, .codex, "a found CLI not added yet comes first")
        XCTAssertEqual(form.draft.executable, "codex", "a path pinned to one Node version keeps only its name")
        XCTAssertEqual(form.kinds.count, backend.state.kinds.count)
        try await wait { form.kindDetail(.claude) == "Added · 2.1.400 · me@example.com" }

        form.choose(.claude)
        XCTAssertEqual(form.draft.kind, .claude)
        XCTAssertEqual(form.shownSteps, [.provider, .identity, .config], "a second account has a name step, so the sheet counts three")
        form.next()
        XCTAssertEqual(form.step, .identity)
        form.next()
        XCTAssertEqual(form.step, .identity, "a second account needs a label")
        XCTAssertNotNil(form.error)
        form.setLabel("Work")
        XCTAssertNil(form.error, "typing clears the step's error")
        XCTAssertEqual(form.draft.id, "claude-work")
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
        XCTAssertEqual(form.step, .done, "adding shows the result instead of closing")
        var finished: AgentProviderConfig?
        form.finished = { finished = $0 }
        form.next()
        XCTAssertEqual(finished?.id, "claude-work", "Done opens the provider")
    }

    /// Adds `kind` through the form with `probe` as the backend's check, waiting for the check before adding.
    private func addOutcome(_ kind: AgentChatProvider, probe: @escaping AgentAddProviderSheet.Probe,
                            command: String? = nil) async throws -> AgentAddProviderSheet {
        _ = NSApplication.shared
        let form = AgentAddProviderSheet(state: AgentProvidersState(settings: AgentProviderSettings()), theme: .shared, probe: probe,
                                         detected: [:]) { _ in true }
        form.choose(kind)
        form.next()
        if kind == .acp {
            XCTAssertEqual(form.step, .identity, "a custom agent asks for its name")
            form.setLabel("Qwen Code")
            form.next()
        } else {
            XCTAssertEqual(form.step, .config, "the first provider of a kind needs no name, so that step is skipped")
        }
        if let command {
            form.setExecutable(command)
        }
        try await Task.sleep(for: .milliseconds(700))
        form.next()
        XCTAssertEqual(form.step, .done)
        return form
    }

    func testTheAddProviderResultSaysWhetherItIsReadyAndWhatToDoNext() async throws {
        let ready = try await addOutcome(.claude) { config in
            AgentProviderHealth(provider: config.id, installed: true, version: "2.1.400", auth: .signedIn, email: "me@example.com", checkedAt: Date())
        }
        defer { ready.dismiss() }
        XCTAssertEqual(ready.resultTitle, "Claude Code is ready")
        XCTAssertEqual(ready.result?.level, .ready)

        let missing = try await addOutcome(.codex) { config in
            AgentProviderHealth(provider: config.id, installed: false, checkedAt: Date(), installCommand: "npm install -g @openai/codex", canInstall: true)
        }
        defer { missing.dismiss() }
        XCTAssertEqual(missing.resultTitle, "Codex was added, but it can't start yet")
        XCTAssertEqual(missing.result?.action, .install)

        let signedOut = try await addOutcome(.claude) { config in
            AgentProviderHealth(provider: config.id, installed: true, version: "2.1.400", auth: .signedOut, checkedAt: Date(), signInCommand: "claude auth login")
        }
        defer { signedOut.dismiss() }
        XCTAssertEqual(signedOut.result?.title, "Needs sign-in")
        XCTAssertEqual(signedOut.result?.action, .signIn)
        var ran: String?
        signedOut.runCommand = { ran = $0 }
        XCTAssertEqual(signedOut.resultSignInCommand, "claude auth login")
        signedOut.signIn()
        XCTAssertEqual(ran, "claude auth login", "the result signs in where the person can type")

        let wrongCommand = try await addOutcome(.acp, probe: { config in
            AgentProviderHealth(provider: config.id, installed: false, message: "qwenn wasn't found on PATH.", checkedAt: Date())
        }, command: "qwenn")
        defer { wrongCommand.dismiss() }
        XCTAssertEqual(wrongCommand.result?.title, "Not installed")
        XCTAssertEqual(wrongCommand.result?.detail, "qwenn wasn't found on PATH.")
        XCTAssertEqual(wrongCommand.result?.action, .checkAgain)
    }

    func testACustomAgentNeedsItsCommandBeforeItIsAdded() async throws {
        _ = NSApplication.shared
        var added = 0
        let form = AgentAddProviderSheet(state: AgentProvidersState(settings: AgentProviderSettings()), theme: .shared, probe: nil, detected: [:]) { _ in
            added += 1
            return true
        }
        defer { form.dismiss() }
        form.choose(.acp)
        form.next()
        form.next()
        XCTAssertEqual(form.step, .config)
        form.next()
        XCTAssertEqual(form.step, .config, "an empty command is refused")
        XCTAssertEqual(added, 0)
        XCTAssertEqual(form.draft.configError(), "Enter the agent's command.")
    }


    func testEachStatusSaysWhetherTheProviderIsUsableWithTheActionThatFixesIt() {
        let claude = AgentProviderConfig.builtIn(.claude)
        let now = Date()
        func status(_ health: AgentProviderHealth?, _ provider: AgentProviderConfig = claude, run: AgentProviderMaintenance? = nil,
                    checking: Bool = false) -> AgentProviderStatusPresentation {
            AgentProviderSummary.presentation(provider, health: health, run: run, checking: checking)
        }
        let ready = status(AgentProviderHealth(provider: "claude", installed: true, version: "2.1.400", auth: .signedIn, email: "me@example.com", checkedAt: now))
        XCTAssertEqual([ready.title, ready.detail], ["Ready", "Signed in as me@example.com"])
        XCTAssertEqual(ready.level, .ready)
        XCTAssertNil(ready.action)

        let unchecked = status(nil)
        XCTAssertEqual(unchecked.title, "Checking…")
        XCTAssertTrue(unchecked.isBusy)
        XCTAssertEqual(status(ready.level == .ready ? AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: now) : nil,
                              checking: true).title, "Checking…", "a check of every provider shows on each")

        let signedOut = status(AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: now, signInCommand: "claude auth login"))
        XCTAssertEqual([signedOut.title, signedOut.action?.title], ["Needs sign-in", "Sign In…"])
        XCTAssertEqual(signedOut.level, .blocked)
        let noCommand = status(AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: now))
        XCTAssertEqual(noCommand.action, .checkAgain, "without a sign-in command the fix is done elsewhere, then checked again")

        let missing = status(AgentProviderHealth(provider: "claude", installed: false, checkedAt: now, installCommand: "brew install claude", canInstall: true))
        XCTAssertEqual([missing.title, missing.action?.title], ["Not installed", "Install"])
        let manual = status(AgentProviderHealth(provider: "claude", installed: false, checkedAt: now, installCommand: "Download it from example.com"))
        XCTAssertEqual(manual.action, .checkAgain)
        XCTAssertTrue(manual.detail.contains("Download it from example.com"), "a manual install says how")

        let failed = status(AgentProviderHealth(provider: "claude", installed: true, auth: .unknown, message: "config.json: unexpected token",
                                                checkedAt: now, status: .error))
        XCTAssertEqual([failed.title, failed.detail, failed.action?.title], ["Can't start", "config.json: unexpected token", "Check Again"])

        let old = status(AgentProviderHealth(provider: "claude", installed: true, version: "2.0.0", auth: .signedIn, checkedAt: now,
                                             versionAdvisory: .init(status: .unsupported, minimumVersion: "2.1.111", canUpdate: true)))
        XCTAssertEqual([old.title, old.action?.title], ["Update needed", "Update"])
        let behind = status(AgentProviderHealth(provider: "claude", installed: true, version: "2.1.1", auth: .signedIn, checkedAt: now,
                                                versionAdvisory: .init(status: .behindLatest, latestVersion: "2.1.9", canUpdate: true)))
        XCTAssertEqual([behind.title, behind.action?.title], ["Update available", "Update"])
        XCTAssertEqual(behind.level, .attention)

        let installing = status(nil, run: AgentProviderMaintenance(provider: "claude", action: .install, command: "brew install claude", status: .running, startedAt: now))
        XCTAssertEqual(installing.title, "Installing…")
        XCTAssertTrue(installing.isBusy)

        var off = claude
        off.enabled = false
        XCTAssertEqual([status(nil, off).title, status(nil, off).action?.title], ["Off", "Turn On"])
    }

    func testStatusActionsSignInCheckTurnOnAndReorder() async throws {
        let codex = AgentProviderConfig(id: "codex", kind: .codex, enabled: false)
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude), codex]),
                                    health: [AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: Date(), signInCommand: "claude auth login")])
        var ran: [String] = []
        let model = AgentProvidersModel(backend.management, runCommand: { ran.append($0) })
        await model.reload()
        XCTAssertEqual(model.presentation("claude")?.action, .signIn)
        model.perform(.signIn, for: "claude")
        XCTAssertEqual(ran, ["claude auth login"])
        model.perform(.turnOn, for: "codex")
        XCTAssertEqual(model.provider("codex")?.enabled, true)
        XCTAssertFalse(model.canMoveProvider("claude", by: -1))
        model.moveProvider("codex", by: -1)
        XCTAssertEqual(model.providers.map(\.id), ["codex", "claude"], "the list follows at once")
        try await wait { backend.state.settings.providers.map(\.id) == ["codex", "claude"] }
        model.perform(.checkAgain, for: "claude")
        XCTAssertTrue(model.isChecking)
        model.cancelCheck()
        XCTAssertFalse(model.isChecking, "a long check can be stopped")
        XCTAssertTrue(AgentProvidersModel.isSecret("ANTHROPIC_API_KEY"))
        XCTAssertTrue(AgentProvidersModel.isSecret("GITHUB_TOKEN"))
        XCTAssertFalse(AgentProvidersModel.isSecret("HTTPS_PROXY"))
        XCTAssertFalse(model.setVariable("", value: "x", for: "claude"))
        XCTAssertEqual(model.errors[.variables], "Enter the variable's name, such as HTTPS_PROXY.")
        XCTAssertFalse(model.setVariable("1BAD", value: "x", for: "claude"))
        XCTAssertEqual(model.errors[.variables], "“1BAD” can't be a variable name. Use letters, digits and underscores, not starting with a digit.")
    }

    func testRemovingSaysWhatGoesAndWhatStays() {
        let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work", home: "~/.claude-work",
                                       environment: [.init(name: "ANTHROPIC_API_KEY", value: "sk")])
        XCTAssertEqual(AgentProviderSummary.removalConsequence(work),
                       "Its settings are deleted, including its variable. Its sign-in in ~/.claude-work stays on disk. "
                       + "Its conversations stay in history but can't continue until a provider with the ID “claude-work” is added again.")
        let acp = AgentProviderConfig(id: "qwen", kind: .acp, executable: "qwen")
        XCTAssertFalse(AgentProviderSummary.removalConsequence(acp).contains("sign-in"), "a custom agent keeps no sign-in folder AgentKit knows")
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

    func testSettingsFollowTheBackendsChangesWithoutATimer() async throws {
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude)]),
                                    health: [AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: Date(),
                                                                 signInCommand: "claude auth login")])
        backend.tellsChanges = true
        let model = AgentProvidersModel(backend.management)
        model.startMonitoring()
        defer { model.stopMonitoring() }
        try await wait { model.state != nil }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(backend.reads, 1, "nothing reads again until the backend says something changed")

        let announced = expectation(forNotification: .agentProviderSettingsDidChange, object: nil)
        announced.isInverted = true
        backend.setHealth([AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, email: "me@example.com", checkedAt: Date())])
        try await wait { model.presentation("claude")?.title == "Ready" }
        XCTAssertEqual(backend.reads, 2)
        // Conversations follow the backend's changes themselves, so settings don't announce a check twice.
        await fulfillment(of: [announced], timeout: 0.2)

        model.recheck()
        try await wait { backend.reads == 3 }
        model.recheck()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.reads, 3, "coming back to settings again at once doesn't read again")
    }

    func testABackendThatDoesntTellItsChangesHasSettingsAnnounceChecks() async throws {
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude)]))
        let model = AgentProvidersModel(backend.management)
        await model.reload()
        backend.setHealth([AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: Date())])
        let announced = expectation(forNotification: .agentProviderSettingsDidChange, object: nil)
        model.check()
        await fulfillment(of: [announced], timeout: 5)
    }

    func testAConversationFollowsSignInsMadeWhileSettingsAreClosed() async throws {
        _ = NSApplication.shared
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.claude)]),
                                    health: [AgentProviderHealth(provider: "claude", installed: true, auth: .signedOut, checkedAt: Date())])
        backend.tellsChanges = true
        let session = SessionId(), project = ProjectId()
        var connection = AgentConnection(session: session, project: project, provider: .claude, request: { _ in
            AgentChatSnapshot(session: session, project: project, provider: .claude, status: .idle, revision: 1)
        }, observe: { AsyncStream { $0.finish() } })
        let reads = FakeProviders(AgentProviderSettings())
        connection.providers = { _ = try await reads.management.state(); return backend.state }
        connection.providerManagement = backend.management
        let conversation = AgentConversationViewController(connection: connection)
        defer { conversation.dispose() }
        _ = conversation.view
        try await Task.sleep(for: .milliseconds(300))
        let before = reads.reads
        backend.setHealth([AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: Date())])
        try await wait { reads.reads > before }
    }

    func testASignInIsAwaitedUntilItLandsOrItsTerminalCloses() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-signin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let exit = folder.appendingPathComponent("exit-status")
        let backend = FakeProviders(AgentProviderSettings(providers: [AgentProviderConfig(id: "work", kind: .claude, name: "Work")]),
                                    health: [AgentProviderHealth(provider: "work", installed: true, auth: .signedOut, checkedAt: Date(),
                                                                 signInCommand: "claude auth login")])
        backend.tellsChanges = true
        let model = AgentProvidersModel(backend.management)
        var opened: [String] = []
        model.openTerminal = { command in
            opened.append(command)
            return exit
        }
        model.startMonitoring()
        defer { model.stopMonitoring() }
        try await wait { model.state != nil }

        XCTAssertTrue(model.signIn("work"))
        XCTAssertEqual(opened, ["claude auth login"])
        let waiting = try XCTUnwrap(model.presentation("work"))
        XCTAssertEqual(waiting.title, "Waiting for sign-in…")
        XCTAssertTrue(waiting.isBusy)
        XCTAssertNil(waiting.action, "nothing to do here but wait, or cancel")
        XCTAssertTrue(waiting.detail.contains("Terminal"))

        // Terminal closes the sign-in before it finished: the provider is checked, and the status says so.
        try "1\n".write(to: exit, atomically: true, encoding: .utf8)
        try await wait { if case .unfinished = model.signIns["work"]?.phase { return true }; return false }
        XCTAssertEqual(backend.checkedIDs.last, ["work"], "only that provider is checked")
        XCTAssertEqual(model.presentation("work")?.action, .signIn, "it offers to sign in again")

        // Signing in again; this time the sign-in lands in its folder, which the backend tells.
        try? FileManager.default.removeItem(at: exit)
        model.signIn("work")
        XCTAssertEqual(model.signIns["work"]?.phase, .waiting)
        backend.setHealth([AgentProviderHealth(provider: "work", installed: true, auth: .signedIn, email: "work@example.com", checkedAt: Date())])
        try await wait { model.signIns["work"] == nil }
        XCTAssertEqual(model.presentation("work")?.title, "Ready")

        model.signIn("work")
        model.cancelSignIn("work")
        XCTAssertNil(model.signIns["work"], "Cancel stops waiting")
        XCTAssertEqual(model.presentation("work")?.title, "Ready")
    }

    func testAHostsTerminalSignInWaitsWithoutAnExitToWatch() async throws {
        let backend = FakeProviders(AgentProviderSettings(providers: [.builtIn(.codex)]),
                                    health: [AgentProviderHealth(provider: "codex", installed: true, auth: .signedOut, checkedAt: Date(),
                                                                 signInCommand: "codex login")])
        var ran: [String] = []
        let model = AgentProvidersModel(backend.management, runCommand: { ran.append($0) })
        model.openTerminal = { _ in XCTFail("the host's terminal runs it"); return nil }
        await model.reload()
        model.signIn("codex")
        XCTAssertEqual(ran, ["codex login"])
        XCTAssertEqual(model.signIns["codex"]?.place, "the terminal")
        XCTAssertTrue(model.presentation("codex")?.detail.contains("the terminal") == true)
        // Coming back to the app checks it.
        model.recheck()
        try await wait { backend.checkedIDs.contains(["codex"]) }
    }

    func testEveryControlOnAProvidersPageHasALabel() async throws {
        _ = NSApplication.shared
        let work = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work",
                                       environment: [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-secret")])
        let backend = FakeProviders(AgentProviderSettings(providers: [work]),
                                    health: [AgentProviderHealth(provider: "claude-work", installed: true, version: "2.1.400", auth: .signedOut,
                                                                 checkedAt: Date(), signInCommand: "claude auth login")])
        let model = AgentProvidersModel(backend.management)
        await model.reload()
        model.loadModels("claude-work")
        try await wait { model.models["claude-work"] != nil }
        // SwiftUI builds its accessibility tree only for an assistive client, so the labels
        // the rows use are checked here: each names its row, and none repeats on a page.
        let models = model.models["claude-work"] ?? []
        var labels = models.flatMap { [AgentSettingsAccessibility.showModel($0.title), AgentSettingsAccessibility.modelOptions($0.title)] }
        labels += work.environment.map { AgentSettingsAccessibility.remove($0.name) }
        labels += [AgentSettingsAccessibility.useInConversations(work.title), AgentSettingsAccessibility.remove(work.title),
                   AgentSettingsAccessibility.action(.signIn, work.title), AgentSettingsAccessibility.stopWaiting(work.title)]
        XCTAssertEqual(Set(labels).count, labels.count, "no two controls on a page share a label: \(labels)")
        XCTAssertTrue(labels.contains("Sign In Work"), "an action's label drops its ellipsis and names the provider")
        XCTAssertTrue(labels.contains("Show Fast in the model menu"), "a model's checkbox says what checking it does")
        XCTAssertFalse(labels.contains { $0.contains("…") })
        XCTAssertEqual(Set(AgentProviderConfig.accentColors.map(AgentAccentChoices.name)).count, AgentProviderConfig.accentColors.count)
        XCTAssertFalse(AgentProviderConfig.accentColors.map(AgentAccentChoices.name).contains { $0.hasPrefix("#") },
                       "VoiceOver reads a preset color by name, not by its hex")
        // The page itself draws with every control in place.
        let host = NSHostingView(rootView: AgentSettingsView(model: model, navigation: AgentSettingsNavigation(provider: "claude-work")))
        host.frame = NSRect(x: 0, y: 0, width: 720, height: 1600)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0)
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
