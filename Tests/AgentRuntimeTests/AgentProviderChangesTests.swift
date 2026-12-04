import Foundation
import AgentCore
import XCTest
@testable import AgentRuntime

/// The provider store tells its followers of changes as they happen, with no timer: a save,
/// a sign-in landing in a provider's folder, and an edit to the providers file made elsewhere.
final class AgentProviderChangesTests: XCTestCase {
    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-changes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url.resolvingSymlinksInPath()
    }

    /// A stand-in `codex` signed in once `auth.json` is in its `CODEX_HOME`, as the real one is after `codex login`.
    private func fakeCodex(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("codex")
        try """
        #!/bin/sh
        case "$1" in
          --version) echo "codex-cli 0.200.0" ;;
          login) if [ -f "$CODEX_HOME/auth.json" ]; then echo "Logged in using ChatGPT" >&2; exit 0; fi
                 echo "Not logged in" >&2; exit 1 ;;
        esac
        """.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    /// Counts the changes a stream tells.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    private func count(_ stream: AsyncStream<Void>) -> Counter {
        let counter = Counter()
        let task = Task { for await _ in stream { counter.add() } }
        addTeardownBlock { task.cancel() }
        return counter
    }

    private func wait(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    func testASignInLandingInTheProvidersFolderIsCheckedAndTold() async throws {
        let directory = try root()
        let home = directory.appendingPathComponent("codex-home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let codex = try fakeCodex(in: directory)
        let store = AgentProviderStore(url: directory.appendingPathComponent("agent-providers.json"),
                                       environment: { ["PATH": "/usr/bin:/bin"] },
                                       latestVersions: AgentProviderLatestVersions(lookup: { _ in nil }))
        _ = try store.write(AgentProviderSettings(providers: [AgentProviderConfig(id: "codex", kind: .codex, executable: codex.path, home: home.path)]))
        _ = await store.check()
        XCTAssertEqual(store.state().health("codex")?.auth, .signedOut)

        let counter = count(store.changes())
        let watched = await wait { store.watchedPaths[home.appendingPathComponent("auth.json").path] == ["codex"] }
        XCTAssertTrue(watched, "a provider that needs signing in has its sign-in file watched")
        XCTAssertNotNil(store.watchedPaths[store.url.path], "the providers file is watched too")

        let before = counter.count
        try Data("{}".utf8).write(to: home.appendingPathComponent("auth.json"))
        let signedIn = await wait { store.state().health("codex")?.auth == .signedIn }
        XCTAssertTrue(signedIn, "the sign-in is noticed without anyone asking")
        let told = await wait { counter.count > before }
        XCTAssertTrue(told, "followers are told")
        let unwatched = await wait { store.watchedPaths[home.appendingPathComponent("auth.json").path] == nil }
        XCTAssertTrue(unwatched, "a signed-in provider's folder isn't watched, as its CLI writes there as it runs")
    }

    func testSavesAndEditsMadeElsewhereAreTold() async throws {
        let directory = try root()
        let url = directory.appendingPathComponent("agent-providers.json")
        let store = AgentProviderStore(url: url, environment: { ["PATH": "/usr/bin:/bin"] },
                                       latestVersions: AgentProviderLatestVersions(lookup: { _ in nil }))
        _ = try store.write(AgentProviderSettings(providers: [AgentProviderConfig(id: "claude", kind: .claude, enabled: false)]))
        let counter = count(store.changes())
        _ = try store.write(AgentProviderSettings(providers: [AgentProviderConfig(id: "claude", kind: .claude, name: "Mine", enabled: false)]))
        let saved = await wait { counter.count >= 1 }
        XCTAssertTrue(saved, "a save is told")
        let watching = await wait { store.watchedPaths[url.path] != nil }
        XCTAssertTrue(watching)

        // Another app sharing the file adds a provider.
        let before = counter.count
        let other = AgentProviderSettings(providers: [AgentProviderConfig(id: "claude", kind: .claude, name: "Mine", enabled: false),
                                                      AgentProviderConfig(id: "codex", kind: .codex, enabled: false)])
        try JSONEncoder().encode(other).write(to: url, options: .atomic)
        let reloaded = await wait { store.settings.providers.map(\.id) == ["claude", "codex"] }
        XCTAssertTrue(reloaded, "an edit made outside the store is read again")
        let told = await wait { counter.count > before }
        XCTAssertTrue(told, "an edit made elsewhere is told")
    }

    func testWatchTargetsFollowWhatEachProviderNeeds() {
        let now = Date()
        let signedOut = AgentProviderConfig(id: "work", kind: .claude, home: "/tmp/claude-work")
        let missing = AgentProviderConfig(id: "codex", kind: .codex)
        let ready = AgentProviderConfig(id: "claude", kind: .claude)
        let off = AgentProviderConfig(id: "gemini", kind: .gemini, enabled: false)
        let state = AgentProvidersState(settings: AgentProviderSettings(providers: [signedOut, missing, ready, off]), health: [
            AgentProviderHealth(provider: "work", installed: true, auth: .signedOut, checkedAt: now),
            AgentProviderHealth(provider: "codex", installed: false, checkedAt: now),
            AgentProviderHealth(provider: "claude", installed: true, auth: .signedIn, checkedAt: now),
            AgentProviderHealth(provider: "gemini", installed: true, auth: .signedOut, checkedAt: now),
        ])
        let targets = AgentProviderStore.watchTargets(state, environment: ["PATH": "/opt/homebrew/bin:/usr/bin"])
        XCTAssertEqual(targets["/tmp/claude-work/.claude.json"], ["work"], "CLAUDE_CONFIG_DIR keeps the account file inside")
        XCTAssertEqual(targets["/tmp/claude-work"], ["work"])
        XCTAssertEqual(targets["/opt/homebrew/bin"], ["codex"], "a missing CLI is looked for where installs land")
        XCTAssertFalse(targets.values.contains { $0.contains("claude") }, "a signed-in provider isn't watched")
        XCTAssertFalse(targets.values.contains { $0.contains("gemini") }, "an off provider isn't watched")
    }
}
