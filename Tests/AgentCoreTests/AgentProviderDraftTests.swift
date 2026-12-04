import AgentCore
import XCTest

final class AgentProviderDraftTests: XCTestCase {
    func testAnotherAccountOfAKindGetsAFolderOfItsOwn() throws {
        let empty = AgentProviderSettings()
        let firstClaude = AgentProviderDraft(kind: .claude, settings: empty)
        XCTAssertEqual(firstClaude.id, "claude")
        XCTAssertEqual(firstClaude.home, "", "the first Claude uses its default config folder")

        let settings = AgentProviderSettings(providers: [.builtIn(.claude), .builtIn(.codex)])
        var first = AgentProviderDraft(kind: .acp, settings: settings)
        XCTAssertEqual(first.id, "acp")
        XCTAssertEqual(first.configError(), "Enter the agent's command.")
        first.executable = "qwen"
        first.arguments = "--acp"
        XCTAssertEqual(first.config.arguments, ["--acp"])
        first.arguments = "--acp 'unclosed"
        XCTAssertEqual(first.configError(), "Close the quote in the launch arguments.")

        var claude = AgentProviderDraft(kind: .claude, settings: settings)
        XCTAssertEqual(claude.home, "~/.claude-2", "a second Claude signs in to its own folder")
        claude.setLabel("Work", settings: settings)
        XCTAssertEqual(claude.id, "claude-work")
        XCTAssertEqual(claude.home, "~/.claude-work", "the folder follows the label until edited")
        claude.accentColor = "#8E4BF2"
        claude.useAPIKey = true
        XCTAssertEqual(claude.configError(), "Enter the API key.")
        claude.apiKey = "sk-test"
        let config = claude.config
        XCTAssertEqual(config.name, "Work")
        XCTAssertEqual(config.home, "~/.claude-work")
        XCTAssertEqual(config.environment, [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-test")])
        XCTAssertEqual(config.accentColor, "#8E4BF2")
        XCTAssertNoThrow(try config.validate())

        var codex = AgentProviderDraft(kind: .codex, settings: settings)
        codex.setLabel("Personal", settings: settings)
        XCTAssertEqual(codex.shadowHome, "~/.codex-agentkit/personal", "a second Codex shares the Codex folder but not its sign-in")
        XCTAssertEqual(codex.home, "")
        codex.id = "codex"
        codex.idEdited = true
        XCTAssertEqual(codex.identityError(settings), "Another provider has the ID “codex”.")
    }

    func testASecondAccountMustBeToldApartAndIsWarnedWhenItWouldShareASignIn() {
        let settings = AgentProviderSettings(providers: [.builtIn(.claude)])
        var work = AgentProviderDraft(kind: .claude, settings: settings)
        XCTAssertEqual(work.accentColor, AgentProviderConfig.accentColors.first, "another account starts with a color of its own")
        XCTAssertEqual(work.identityError(settings), "Enter a name, such as Work or Personal, to tell it apart from “Claude Code”.")
        work.setLabel("claude code", settings: settings)
        XCTAssertEqual(work.identityError(settings), "Another Claude Code provider is called “claude code”.")
        work.setLabel("Work", settings: settings)
        XCTAssertNil(work.identityError(settings))
        XCTAssertNil(work.sharedSignIn(settings), "its own folder is its own sign-in")
        let state = AgentProvidersState(settings: settings, health: [
            AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, email: "me@example.com", checkedAt: Date()),
        ])
        let sameEmail = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedIn,
                                            email: "Me@Example.com", checkedAt: Date())
        XCTAssertEqual(work.warning(health: sameEmail, state: state), "Signed in as me@example.com, the same account as “Claude Code”.")

        work.home = "~/.claude"
        XCTAssertEqual(work.sharedSignIn(settings)?.id, "claude")
        XCTAssertEqual(work.warning(health: nil, state: state),
                       "“Claude Code” already signs in from ~/.claude, so both would be one account. Choose another folder to add a different account.")

        // Antigravity keeps one Google sign-in per computer, so another account starts on an API key.
        let agy = AgentProviderSettings(providers: [.builtIn(.antigravity)])
        var second = AgentProviderDraft(kind: .antigravity, settings: agy)
        XCTAssertTrue(second.useAPIKey)
        second.useAPIKey = false
        XCTAssertEqual(second.sharedSignIn(agy)?.id, "antigravity")

        let gemini = AgentProviderDraft(kind: .gemini, settings: AgentProviderSettings(providers: [.builtIn(.gemini)]))
        XCTAssertEqual(gemini.home, "~/.gemini-2", "another Gemini CLI account gets a home folder of its own")
        XCTAssertNil(gemini.sharedSignIn(AgentProviderSettings(providers: [.builtIn(.gemini)])))
    }

    func testTheFormSaysWhatItFoundOfTheCLI() {
        let draft = AgentProviderDraft(kind: .claude, settings: AgentProviderSettings())
        XCTAssertEqual(draft.status(health: nil, checking: true).text, "Checking Claude Code…")
        let signedIn = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.323", auth: .signedIn,
                                           account: "Claude Team subscription", email: "me@example.com", checkedAt: Date())
        XCTAssertEqual(draft.status(health: signedIn, checking: false).text,
                       "Claude Code 2.1.323 · Signed in as me@example.com · Claude Team subscription")
        let missing = AgentProviderHealth(provider: "claude", installed: false, checkedAt: Date(), installCommand: "brew install claude")
        let status = draft.status(health: missing, checking: false)
        XCTAssertTrue(status.problem)
        XCTAssertTrue(status.text.hasPrefix("Claude Code isn't installed."))
    }

    func testNewIDDoesNotDuplicateTheProviderKindPrefix() {
        let withEnterprise = AgentProviderSettings(providers: [
            AgentProviderConfig(id: "claude-enterprise", kind: .claude, name: "Enterprise"),
        ])
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude Personal"), "claude-personal")
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude Code Personal"), "claude-personal")
        XCTAssertEqual(withEnterprise.newID(.claude, label: "Claude"), "claude")

        var draft = AgentProviderDraft(kind: .claude, settings: withEnterprise)
        draft.setLabel("Claude Personal", settings: withEnterprise)
        XCTAssertEqual(draft.id, "claude-personal")
        XCTAssertEqual(draft.home, "~/.claude-personal", "folder does not double the claude prefix")
    }

    func testLaunchArgumentsReadBackAsTyped() throws {
        let arguments = ["--chrome", "--name", "two words", "it's"]
        XCTAssertEqual(try AgentCommandLine.arguments(AgentCommandLine.line(arguments)), arguments)
        XCTAssertEqual(try AgentCommandLine.arguments(""), [])
        XCTAssertEqual(try AgentCommandLine.arguments(#"--flag "a \"quoted\" word""#), ["--flag", #"a "quoted" word"#])
        XCTAssertThrowsError(try AgentCommandLine.arguments("--x \\"))
    }

    func testTheSummaryNamesWhatNeedsAttention() {
        let claude = AgentProviderConfig.builtIn(.claude)
        let behind = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.1", auth: .signedIn, checkedAt: Date(),
                                         versionAdvisory: .init(status: .behindLatest, latestVersion: "2.1.9", canUpdate: true))
        XCTAssertEqual(AgentProviderSummary.badge(claude, health: behind, run: nil), "Update")
        XCTAssertEqual(AgentProviderSummary.listTitle(claude, health: behind), "Claude Code 2.1.1")
        XCTAssertEqual(AgentProviderSummary.status(claude, health: behind), "Signed in · 2.1.9 available")
        XCTAssertEqual(AgentProviderSummary.detail(claude, health: behind), "Version 2.1.1 · Signed in")
        var off = claude
        off.enabled = false
        XCTAssertNil(AgentProviderSummary.badge(off, health: behind, run: nil), "the status line says it is off")
        XCTAssertEqual(AgentProviderSummary.status(off, health: behind), "Off")
        XCTAssertEqual(AgentProviderSummary.listTitle(off, health: behind), "Claude Code")
        XCTAssertEqual(AgentProviderSummary.modelDetail(.init(id: "opus[1m]", title: "Opus", reasoningEfforts: [], resolvedModel: "claude-opus-5-5")),
                       "claude-opus-5-5 · 1M context")
    }

    func testTheAddProviderFormDescribesEachKindAndSuggestsTheCLIItFound() {
        let settings = AgentProviderSettings(providers: [.builtIn(.claude), AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")])
        let signedIn = AgentProviderHealth(provider: "claude", installed: true, version: "2.1.325", auth: .signedIn,
                                           email: "me@example.com", checkedAt: Date())
        XCTAssertEqual(AgentProviderSummary.kind(.claude, settings: settings, found: signedIn, detected: true, checking: false),
                       "2 added · 2.1.325 · me@example.com")
        XCTAssertEqual(AgentProviderSummary.kind(.grok, settings: settings, found: nil, detected: false, checking: true), "Checking…")
        XCTAssertEqual(AgentProviderSummary.kind(.acp, settings: settings, found: nil, detected: false, checking: false),
                       "Any Agent Client Protocol agent")

        var draft = AgentProviderDraft(kind: .codex, settings: AgentProviderSettings())
        draft.suggest(executable: "/Users/me/.nvm/versions/node/v22/bin/codex")
        XCTAssertEqual(draft.executable, "codex", "a path pinned to one Node version keeps only the name")
        draft.suggest(executable: "/opt/homebrew/bin/codex")
        XCTAssertEqual(draft.executable, "/opt/homebrew/bin/codex", "a newer find replaces a suggestion")
        draft.executable = "/custom/codex"
        draft.suggest(executable: "/usr/local/bin/codex")
        XCTAssertEqual(draft.executable, "/custom/codex", "a typed executable stays")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let claude = folder.appendingPathComponent("claude")
        FileManager.default.createFile(atPath: claude.path, contents: Data(), attributes: [.posixPermissions: 0o755])
        let found = AgentProviderDraft.detectInstallations(kinds: [.claude, .codex], environment: ["PATH": folder.path, "HOME": folder.path])
        XCTAssertEqual(found[.claude], claude.path, "a CLI on PATH is found before the usual install folders")
    }

    /// Settings reorder providers and save the same keys; a file an older build wrote loads unchanged.
    func testAProvidersFileFromAnOlderBuildLoadsAndSavesItsOwnKeys() throws {
        let saved = #"""
        {"healthCheckInterval":900,"revision":2,"providers":[
          {"id":"claude-work","kind":"claude","name":"Work","home":"~/.claude-work","environment":[{"name":"ANTHROPIC_API_KEY","value":"sk"}]},
          {"id":"qwen","kind":"acp","executable":"qwen","arguments":["--acp"],"enabled":false}
        ]}
        """#
        var settings = try JSONDecoder().decode(AgentProviderSettings.self, from: Data(saved.utf8))
        XCTAssertEqual(settings.providers.map(\.id), ["claude-work", "qwen"])
        XCTAssertEqual(settings.healthCheckInterval, 900)
        XCTAssertEqual(settings.providers[0].environment, [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk")])
        XCTAssertFalse(settings.providers[1].enabled)
        XCTAssertEqual(AgentProviderSummary.presentation(settings.providers[1], health: nil).title, "Off")
        settings.providers.swapAt(0, 1)
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        XCTAssertEqual(Set(written?.keys.map { $0 } ?? []), ["providers", "healthCheckInterval", "revision"])
        let again = try JSONDecoder().decode(AgentProviderSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(again.providers.map(\.id), ["qwen", "claude-work"], "the order the person chose is what is saved")
    }

    func testHowAProviderRunsInALine() {
        XCTAssertEqual(AgentProviderSummary.runsWith(.builtIn(.claude)), "Runs `claude` from PATH with ~/.claude.")
        XCTAssertEqual(AgentProviderSummary.runsWith(AgentProviderConfig(id: "qwen", kind: .acp, executable: "/opt/bin/qwen", arguments: ["--acp"])),
                       "Runs `/opt/bin/qwen`, plus `--acp`.")
        XCTAssertEqual(AgentProviderSummary.runsWith(AgentProviderConfig(id: "acp", kind: .acp)), "No command set.")
    }
}
