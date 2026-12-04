import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// Workspaces sharing one app: their provider store, conversations kept per key, tools and
/// instructions per conversation, and an environment read when it is needed rather than at open.
final class AgentWorkspaceSharingTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-sharing-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func folder(_ name: String, in root: URL) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private static let tool = AgentToolDefinition(name: "trim_clip", description: "Trims the clip.",
                                                  inputSchema: .object(["type": .string("object")]))

    /// Every folder workspace of a storage root shares one provider store, so a provider
    /// added through one is current in all, and none saves a stale copy over it.
    func testFolderWorkspacesShareTheirProviderStore() throws {
        let root = try temporaryFolder()
        let support = root.appendingPathComponent("support", isDirectory: true)
        let first = try AgentWorkspace(folder: try folder("a", in: root), storage: AgentStorage(root: support))
        defer { first.shutdown() }
        let second = try AgentWorkspace(folder: try folder("b", in: root), storage: AgentStorage(root: support))
        defer { second.shutdown() }
        XCTAssertTrue(first.providers === second.providers)

        var settings = first.providers.settings
        let added = AgentProviderConfig.builtIn(.codex)
        settings.providers.removeAll { $0.id == added.id }
        settings.providers.append(added)
        _ = try first.providers.write(settings)
        XCTAssertEqual(second.providers.settings, settings, "The other workspace sees the change at once")

        let file = support.appendingPathComponent("agent-providers.json")
        XCTAssertTrue(AgentProviderStore.shared(url: file) === first.providers)
        XCTAssertTrue(AgentProviderStore.shared(url: support.appendingPathComponent("./agent-providers.json")) === first.providers,
                      "Equivalent paths name the same store")
    }

    /// Keys keep separate conversations in one folder; no key keeps the folder's own.
    func testKeysKeepConversationsOfTheirOwn() throws {
        let root = try temporaryFolder()
        let workspace = try AgentWorkspace(folder: try folder("project", in: root), storage: AgentStorage(root: root.appendingPathComponent("support")))
        defer { workspace.shutdown() }
        let shared = workspace.resume().session
        let first = workspace.resume(key: "document-1").session
        let second = workspace.resume(key: "document-2").session
        XCTAssertEqual(Set([shared, first, second]).count, 3)
        XCTAssertEqual(workspace.resume(key: "document-1").session, first, "A key comes back to its conversation")
        XCTAssertEqual(workspace.resume().session, shared)

        let next = workspace.startNew(key: "document-1").session
        XCTAssertEqual(workspace.resume(key: "document-1").session, next)
        XCTAssertEqual(workspace.resume(key: "document-2").session, second, "Other keys keep theirs")
        let reused = SessionId()
        workspace.remember(session: reused, key: "document-2")
        XCTAssertEqual(workspace.remembered.session(for: "document-2"), reused)
        XCTAssertEqual(workspace.remembered.session, shared)
    }

    /// A record saved before keys reads as it was, and one with keys still reads in a build
    /// that knows only the folder's conversation.
    func testRememberedRecordsReadAcrossVersions() throws {
        let session = SessionId()
        let old = Data(#"{"session":"\#(session)"}"#.utf8)
        let decoded = try JSONDecoder().decode(AgentWorkspace.Remembered.self, from: old)
        XCTAssertEqual(decoded.session, session)
        XCTAssertNil(decoded.keyed)
        var keyed = decoded
        keyed.set(SessionId(), for: "document")
        struct Older: Decodable { var session: SessionId? }
        XCTAssertEqual(try JSONDecoder().decode(Older.self, from: JSONEncoder().encode(keyed)).session, session)
    }

    /// Each conversation runs with the tools and instructions it was given, not the first
    /// configuration the workspace opened with; one given none runs with the workspace's.
    func testToolsAndInstructionsApplyPerConversation() throws {
        let root = try temporaryFolder()
        let opened = AgentToolConfiguration([Self.tool]) { _ in .init(text: "first document") }
        let workspace = try AgentWorkspace(folder: try folder("videos", in: root), instructions: "Edit intro.mov",
                                           tools: opened, storage: AgentStorage(root: root.appendingPathComponent("support")))
        defer { workspace.shutdown() }
        let mine = SessionId(), other = SessionId()
        let second = AgentToolConfiguration([Self.tool, .init(name: "add_title", description: "Adds a title.",
                                                              inputSchema: .object(["type": .string("object")]))]) { _ in .init(text: "second") }
        try workspace.configure(mine, instructions: "Edit outro.mov", tools: second)

        let sessions = workspace.runtime.sessions
        XCTAssertEqual(sessions.launchContext(mine, workspace.project).instructions, "Edit outro.mov")
        XCTAssertEqual(sessions.launchContext(other, workspace.project).instructions, "Edit intro.mov")
        let own = try XCTUnwrap(sessions.conversationTools(mine))
        XCTAssertTrue(own.signature?.contains("add_title") == true, "Its own tools' signature")
        XCTAssertFalse(workspace.runtime.hasOwnTools(other))
        XCTAssertEqual(sessions.conversationTools(other)?.signature, sessions.applicationToolSignature,
                       "The rest run with the workspace's")
        XCTAssertNotEqual(own.signature, sessions.applicationToolSignature)

        workspace.removeConfiguration(for: mine)
        XCTAssertFalse(workspace.runtime.hasOwnTools(mine))
        XCTAssertEqual(sessions.conversationTools(mine)?.signature, sessions.applicationToolSignature)
        XCTAssertEqual(sessions.launchContext(mine, workspace.project).instructions, "Edit intro.mov")

        try workspace.configure(mine, instructions: nil, tools: second)
        XCTAssertNil(sessions.launchContext(mine, workspace.project).instructions, "Nil gives it none")
    }

    /// Tools whose access doesn't match the workspace's are refused with a reason, as the
    /// workspace's checkpoints, history and access modes follow its own.
    func testToolsOfAnotherAccessAreRefused() throws {
        let root = try temporaryFolder()
        let workspace = try AgentWorkspace(folder: try folder("videos", in: root),
                                           tools: AgentToolConfiguration([Self.tool]) { _ in .init(text: "") },
                                           storage: AgentStorage(root: root.appendingPathComponent("support")))
        defer { workspace.shutdown() }
        XCTAssertThrowsError(try workspace.configure(SessionId(), instructions: nil, tools: nil)) { error in
            XCTAssertTrue(error.localizedDescription.contains("app-only tools"), error.localizedDescription)
        }
        let coding = AgentToolConfiguration([Self.tool], access: .providerTools) { _ in .init(text: "") }
        XCTAssertThrowsError(try workspace.configure(SessionId(), instructions: nil, tools: coding))
    }

    /// The stall limits a workspace is given reach the providers it launches.
    func testStallLimitsReachLaunches() throws {
        let root = try temporaryFolder()
        let workspace = try AgentWorkspace(folder: try folder("project", in: root), storage: AgentStorage(root: root.appendingPathComponent("support")))
        defer { workspace.shutdown() }
        let limits = AgentStallLimits(noticeAfter: 30, noticeAfterWhileToolsRun: 90, stopAfter: nil, stopAfterWhileToolsRun: nil)
        workspace.stallLimits = limits
        let sessions = workspace.runtime.sessions
        XCTAssertEqual(sessions.launchContext(SessionId(), workspace.project).stallLimits, limits)
    }

    /// Services read the providers' environment when they need it, so variables that arrive
    /// after they opened, as the login shell's do, are used.
    func testServicesReadTheEnvironmentWhenTheyNeedIt() async throws {
        let root = try temporaryFolder()
        let project = try folder("project", in: root)
        let configured = root.appendingPathComponent("claude-config", isDirectory: true)
        let skill = configured.appendingPathComponent("skills/late/SKILL.md")
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "Late instructions".write(to: skill, atomically: true, encoding: .utf8)
        let environment = AgentLocked<[String: String]>([:])
        let service = AgentComposerContextService(home: root.appendingPathComponent("home"), environment: environment.value) { _ in project }
        let before = try await service.handle(.init(project: ProjectId(), provider: .claude))
        XCTAssertFalse(before.skills.contains { $0.name == "late" })

        environment.value = ["CLAUDE_CONFIG_DIR": configured.path]
        let after = try await service.catalog(.init(project: ProjectId(), provider: .claude, forceRefresh: true))
        XCTAssertTrue(after.skills.contains { $0.name == "late" }, "\(after.skills.map(\.name))")
    }
}
