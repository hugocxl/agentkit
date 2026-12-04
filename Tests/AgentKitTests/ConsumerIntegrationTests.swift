import CryptoKit
import SwiftUI
import XCTest
@testable import AgentKit
@testable import AgentUI
@testable import AgentRuntime

/// The integrations of the two apps built on AgentKit, rewritten on `AgentChat` and
/// `AgentChatView` against fixture providers, so the public API stays sufficient for them.
///
/// Filmatte edits a video project folder in a narrow `.inspector`: a Codex wrapper script,
/// providers seeded for people who used its agent before providers were added by hand,
/// storage it kept itself, instructions built from live state, editor tools that refuse
/// calls from a closed conversation, undo grouped per turn, dictation and frame mark-up put
/// into the composer, its own header, and glass panes. SuperRoutine runs one app-wide
/// assistant with no folder, keyed by its bundle ID, in a dark-pinned inspector.
@MainActor
final class ConsumerIntegrationTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-consumers-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.resolvingSymlinksInPath()
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    /// A Claude-protocol CLI that answers every message with `reply` and the value of
    /// `FIXTURE_MARK` in its environment, without credentials.
    private func fixtureProvider(in folder: URL, named name: String, reply: String, echoing variable: String = "FIXTURE_MARK") throws -> URL {
        let executable = folder.appendingPathComponent(name)
        let source = #"""
        #!/bin/sh
        while IFS= read -r line; do
            case "$line" in
                *'"type":"control_request"'*)
                    id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
                    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"
                    ;;
                *'"type":"user"'*)
                    printf '{"type":"result","subtype":"success","is_error":false,"result":"REPLY %s"}\n' "$VARIABLE"
                    ;;
            esac
        done
        """#.replacingOccurrences(of: "REPLY", with: reply).replacingOccurrences(of: "VARIABLE", with: variable)
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    private static let trimClip = AgentToolDefinition(name: "trim_clip", description: "Trims the clip.",
                                                      inputSchema: .object(["type": .string("object")]))

    /// Records the tool calls the app's handler received, from the agents' threads.
    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [AgentToolCall] = []
        func append(_ call: AgentToolCall) { lock.withLock { calls.append(call) } }
        var all: [AgentToolCall] { lock.withLock { calls } }
    }

    private func window(_ view: NSView, appearance: NSAppearance.Name) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 640), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    // MARK: - Filmatte

    func testFilmatteStyleIntegration() async throws {
        let root = try temporaryFolder()
        let project = root.appendingPathComponent("Trip.fmproj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        // Filmatte kept workspaces in Filmatte/Agents/<project>, beside agent-providers.json.
        let agents = root.appendingPathComponent("Filmatte/Agents", isDirectory: true)
        let storage = AgentStorage(root: agents, layout: .flat)

        // A conversation the earlier build saved in its own workspace and UserDefaults.
        let legacy = try AgentWorkspace(workingDirectory: project, storageDirectory: agents.appendingPathComponent(ProjectId(stableFor: project).description),
                                        project: ProjectId(stableFor: project))
        let legacyConnection = legacy.connect(provider: .claude)
        _ = try await legacyConnection.request(.create(session: legacyConnection.session, project: legacyConnection.project, provider: .claude))
        legacy.shutdown()
        let savedID = legacyConnection.session.description

        // Launch: the bundled Codex wrapper, the app's environment, and Claude and Codex
        // offered on first run to someone who used the agent before.
        let claude = try fixtureProvider(in: root, named: "claude-fixture", reply: "Trimmed")
        let codexWrapper = try fixtureProvider(in: root, named: "filmatte-codex.sh", reply: "Codex")
        var configuration = AgentChatConfiguration(storage: storage)
        configuration.launch.executables = [.claude: claude, .codex: codexWrapper]
        configuration.launch.environment = ["FIXTURE_MARK": "from-filmatte"]
        configuration.launch.providers = [.claude, .codex]
        configuration.savedSession = SessionId(string: savedID).map { AgentChatSavedSession(session: $0, provider: .claude) }

        // Editor tools: the handler acts on the editor and is told which conversation called.
        let calls = CallLog()
        let tools = AgentToolConfiguration([Self.trimClip], concurrentTools: [], executionTimeout: 10) { call in
            calls.append(call)
            return AgentToolResult(text: "trimmed")
        }
        var skills = ["cut-to-beat"]
        let agent = AgentChat(folder: project, instructions: "Edit this video. Skills: \(skills.joined(separator: ", "))",
                              tools: tools, configuration: configuration)
        var events: [AgentChatEvent] = []
        var undoGroups = 0, openGroups = 0, cancelledOperations = 0
        agent.onEvent = { event in
            events.append(event)
            switch event {
            case .willStartConversation, .didShutDown: cancelledOperations += 1
            case .turnDidStart: openGroups += 1
            case .turnDidEnd: openGroups -= 1; undoGroups += 1
            default: break
            }
        }

        await agent.open()
        XCTAssertEqual(agent.phase, .ready)
        let workspace = try XCTUnwrap(agent.workspace)
        let first = try XCTUnwrap(agent.conversation).connection.session
        XCTAssertEqual(workspace.storageDirectory, agents.appendingPathComponent(ProjectId(stableFor: project).description).standardizedFileURL,
                       "The conversations stay where Filmatte kept them")
        XCTAssertEqual(first.description, savedID, "The conversation Filmatte saved itself resumes")
        XCTAssertEqual(workspace.providers.url, agents.appendingPathComponent("agent-providers.json").standardizedFileURL)
        XCTAssertEqual(workspace.providers.settings.providers.map(\.kind), [.claude, .codex], "Seeded on first run, in order")
        XCTAssertEqual(events, [.didShowConversation(first)])

        // Instructions follow live state: a new skill reaches the agent's next start.
        skills.append("color-match")
        agent.instructions = "Edit this video. Skills: \(skills.joined(separator: ", "))"
        let launch = workspace.runtime.sessions.launchContext(first, workspace.project)
        XCTAssertEqual(launch.instructions, "Edit this video. Skills: cut-to-beat, color-match")
        XCTAssertEqual(launch.environment["FIXTURE_MARK"], "from-filmatte")
        XCTAssertNil(launch.environment["ANTHROPIC_API_KEY"], "Inherited billing credentials stay withheld by default")

        // A tool call says which conversation it came from.
        let firstTools = try XCTUnwrap(workspace.runtime.tools(for: first))
        let ran = await firstTools.handle(AgentToolCall(id: "call-1", name: "trim_clip", arguments: .object([:])))
        XCTAssertFalse(ran.isError)
        XCTAssertEqual(calls.all.last?.session, first)

        // Dictation and frame mark-up go into the composer for the person to finish.
        let conversation = try XCTUnwrap(agent.conversation)
        let restored = await wait { !conversation.controller.restoringDraft }
        XCTAssertTrue(restored)
        let frame = AgentChatAttachment(name: "Frame.png", mimeType: "image/png", data: try XCTUnwrap(Self.pixelPNG()))
        agent.insert(text: "At 00:42 ", attachments: [frame])
        XCTAssertTrue(conversation.controller.surface.composer.string.contains("At 00:42"))
        let attached = await wait { conversation.controller.draftAttachments.contains { $0.name == "Frame.png" } }
        XCTAssertTrue(attached, "The marked-up frame is in the draft")

        // Submitting on the person's behalf runs a turn, which the app groups for undo.
        try await agent.submit("Trim the intro")
        let replied = await wait { conversation.snapshot?.items.contains { $0.kind == .assistant && $0.text.contains("Trimmed from-filmatte") } == true }
        XCTAssertTrue(replied, "The fixture saw the app's environment: \(conversation.snapshot?.items.map(\.text) ?? [])")
        let ended = await wait { undoGroups >= 1 && openGroups == 0 }
        XCTAssertTrue(ended, "\(events)")
        XCTAssertTrue(events.contains(.turnDidStart(first)))
        XCTAssertTrue(conversation.controller.surface.composer.string.contains("At 00:42"), "The draft stays as it was")
        XCTAssertTrue(agent.hasMessages)

        // A new conversation: the app cancels the agent's operations first, and a late call
        // from the replaced conversation is refused without reaching the editor.
        let callsBefore = calls.all.count
        agent.startNewConversation()
        let second = try XCTUnwrap(agent.conversation).connection.session
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(Array(events.suffix(3)), [.willStartConversation, .didCloseConversation(first), .didShowConversation(second)])
        XCTAssertEqual(cancelledOperations, 1)
        let late = await firstTools.handle(AgentToolCall(id: "call-2", name: "trim_clip", arguments: .object([:])))
        XCTAssertTrue(late.isError)
        XCTAssertEqual(calls.all.count, callsBefore, "The editor never saw the late call")
        // The tools the second conversation's agent runs with, as its provider holds them.
        let secondTools = try XCTUnwrap(workspace.runtime.tools(for: second))
        let current = await secondTools.handle(AgentToolCall(id: "call-3", name: "trim_clip", arguments: .object([:])))
        XCTAssertFalse(current.isError)
        XCTAssertEqual(calls.all.last?.session, second)

        // The inspector: its own header over the chat, an empty state in place of the
        // greeting, and glass panes that let the inspector's background through.
        let view = AgentChatView(agent) {
            Text("Creative Brief")
        } emptyState: {
            Text("Ask for a rough cut")
        }
        .agentTheme(.glass)
        .agentStyle(.compact)
        let hosting = NSHostingView(rootView: view)
        _ = window(hosting, appearance: .aqua)
        hosting.layoutSubtreeIfNeeded()
        let shown = try XCTUnwrap(agent.conversation)
        let embedded = await wait { shown.emptyStateView != nil && shown.theme.usesSystemAppearance && shown.theme.glassPanes == !shown.theme.accessibility.reduceTransparency }
        XCTAssertTrue(embedded)
        XCTAssertFalse(shown.drawsBackground, "The inspector's background shows through")
        XCTAssertNil(shown.view.appearance, "It follows the window's appearance")

        await agent.shutdown()
        XCTAssertEqual(events.last, .didShutDown)
        XCTAssertEqual(cancelledOperations, 2)
        let afterShutdown = await secondTools.handle(AgentToolCall(id: "call-4", name: "trim_clip", arguments: .object([:])))
        XCTAssertTrue(afterShutdown.isError, "Nothing reaches the editor once the chat shut down")

        // Reopened, the seeded providers are left as the person may have changed them.
        var settings = AgentProviderStore.shared(url: storage.providersFile).settings
        settings.providers.removeAll { $0.kind == .codex }
        _ = try AgentProviderStore.shared(url: storage.providersFile).write(settings)
        let again = AgentChat(folder: project, tools: tools, configuration: configuration)
        await again.open()
        XCTAssertEqual(again.workspace?.providers.settings.providers.map(\.kind), [.claude], "Seeding happens once")
        XCTAssertEqual(again.conversation?.connection.session, second, "AgentKit remembers the conversation from now on")
        await again.shutdown()
    }

    // MARK: - SuperRoutine

    func testSuperRoutineStyleIntegration() async throws {
        let root = try temporaryFolder()
        let bundleID = "com.example.superroutine"
        // SuperRoutine kept <bundle ID>/Agents/<SHA-256 of the bundle ID>, working in Agents/Workspace.
        let agents = root.appendingPathComponent("\(bundleID)/Agents", isDirectory: true)
        let storage = AgentStorage(root: agents, layout: .flat)
        let project = ProjectId(named: bundleID)
        let workingDirectory = agents.appendingPathComponent("Workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        let legacy = try AgentWorkspace(workingDirectory: workingDirectory, storageDirectory: agents.appendingPathComponent(project.description),
                                        project: project, providers: AgentProviderStore.shared(url: storage.providersFile))
        let legacyConnection = legacy.connect(provider: .claude)
        _ = try await legacyConnection.request(.create(session: legacyConnection.session, project: project, provider: .claude))
        // The person set their own key under the provider's Variables.
        var claude = AgentProviderConfig.builtIn(.claude)
        claude.environment = [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-person-explicit")]
        _ = try legacy.providers.write(AgentProviderSettings(providers: [claude]))
        legacy.shutdown()

        var configuration = AgentChatConfiguration(storage: storage)
        configuration.launch.executables = [.claude: try fixtureProvider(in: root, named: "claude-fixture", reply: "Planned",
                                                                         echoing: "ANTHROPIC_API_KEY"),
                                            .codex: try fixtureProvider(in: root, named: "superroutine-codex.sh", reply: "Codex")]
        configuration.launch.providers = [.codex]
        configuration.launch.inheritsBillingCredentials = true
        configuration.savedSession = AgentChatSavedSession(session: legacyConnection.session)

        let calls = CallLog()
        let tools = AgentToolConfiguration([Self.trimClip], executionTimeout: 15) { call in
            calls.append(call)
            return AgentToolResult(text: "scheduled")
        }
        let agent = AgentChat(projectNamed: bundleID, instructions: "Plan the person's routines with the app's tools.", tools: tools,
                              configuration: configuration)
        var activeTurns = 0
        agent.onEvent = { event in
            if case .turnDidStart = event { activeTurns += 1 }
            if case .turnDidEnd = event { activeTurns -= 1 }
        }
        XCTAssertNil(agent.folder, "An app-wide assistant has no folder")

        setenv("ANTHROPIC_API_KEY", "sk-test-inherited", 1)
        defer { unsetenv("ANTHROPIC_API_KEY") }
        await agent.open()
        XCTAssertEqual(agent.phase, .ready)
        let workspace = try XCTUnwrap(agent.workspace)
        XCTAssertEqual(workspace.project, project, "The bundle ID's project, as SuperRoutine derived it")
        XCTAssertEqual(workspace.workingDirectory, workingDirectory.standardizedFileURL)
        let session = try XCTUnwrap(agent.conversation).connection.session
        XCTAssertEqual(session, legacyConnection.session, "SuperRoutine's saved conversation resumes")
        XCTAssertEqual(workspace.providers.settings.providers.map(\.kind), [.claude], "A saved provider list is never reseeded")
        let launch = workspace.runtime.sessions.launchContext(session, project)
        XCTAssertEqual(launch.inheritedEnvironment["ANTHROPIC_API_KEY"], "sk-test-inherited", "The app opted in to inherited billing")
        XCTAssertNil(launch.environment["ANTHROPIC_API_KEY"], "Inherited, it goes under the provider's own variables")

        try await agent.submit("Plan tomorrow")
        let conversation = try XCTUnwrap(agent.conversation)
        let replied = await wait { conversation.snapshot?.items.contains { $0.kind == .assistant && $0.text.contains("Planned") } == true }
        XCTAssertTrue(replied)
        XCTAssertTrue(conversation.snapshot?.items.contains { $0.kind == .assistant && $0.text.contains("Planned sk-person-explicit") } == true,
                      "The key the person set wins over the inherited one: \(conversation.snapshot?.items.map(\.text) ?? [])")
        let idle = await wait { activeTurns == 0 && !agent.isWorking }
        XCTAssertTrue(idle)

        // A dark-only inspector: the conversation keeps the dark look in a light window.
        let hosting = NSHostingView(rootView: AgentChatView(agent).agentTheme(.glass.colorScheme(.dark)))
        _ = window(hosting, appearance: .aqua)
        hosting.layoutSubtreeIfNeeded()
        let pinned = await wait { conversation.theme.usesSystemAppearance && conversation.theme.interfaceIsDark }
        XCTAssertTrue(pinned)
        XCTAssertEqual(conversation.controller.surface.appearance?.name, .darkAqua)

        let tool = try XCTUnwrap(workspace.runtime.tools(for: session))
        await agent.shutdown()
        let late = await tool.handle(AgentToolCall(id: "late", name: "trim_clip", arguments: .object([:])))
        XCTAssertTrue(late.isError)
        XCTAssertTrue(calls.all.isEmpty, "The planner never saw a call after shutdown")
    }

    // MARK: - Pieces

    /// Review 4 L9: in the flat layout, only projects that already worked in the shared
    /// `Workspace` folder keep it; a new one gets a folder of its own, which then stays.
    func testFlatProjectsWithoutAFolderShareOnlyTheFolderTheyAlreadyUsed() throws {
        let root = try temporaryFolder()
        let storage = AgentStorage(root: root, layout: .flat)
        let legacy = ProjectId(named: "com.example.legacy"), fresh = ProjectId(named: "com.example.fresh")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Workspace"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storage.directory(for: legacy), withIntermediateDirectories: true)
        XCTAssertEqual(storage.workingDirectory(forProjectWithoutFolder: legacy), root.appendingPathComponent("Workspace", isDirectory: true))
        let own = storage.workingDirectory(forProjectWithoutFolder: fresh)
        XCTAssertEqual(own, root.appendingPathComponent("Folders/\(fresh)", isDirectory: true))
        // Once opened it has its records and its folder, and keeps the folder.
        let workspace = try AgentWorkspace(projectNamed: "com.example.fresh", storage: storage)
        defer { workspace.shutdown() }
        XCTAssertEqual(workspace.workingDirectory.standardizedFileURL, own.standardizedFileURL)
        XCTAssertEqual(storage.workingDirectory(forProjectWithoutFolder: fresh), own)
    }

    func testProjectIDsAndLayoutsMatchWhatAppsDerivedThemselves() throws {
        let root = URL(fileURLWithPath: "/tmp/agents", isDirectory: true)
        // SuperRoutine's own derivation: the first 16 bytes of the SHA-256 of the bundle ID.
        let digest = Array(SHA256Digest.of("com.example.app"))
        let own = ProjectId(uuid: UUID(uuid: (digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
                                              digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15])))
        XCTAssertEqual(ProjectId(named: "com.example.app"), own)
        let id = ProjectId(named: "com.example.app")
        XCTAssertEqual(AgentStorage(root: root).directory(for: id).path, "/tmp/agents/Workspaces/\(id)")
        XCTAssertEqual(AgentStorage(root: root, layout: .flat).directory(for: id).path, "/tmp/agents/\(id)")
        XCTAssertEqual(AgentStorage(root: root, layout: .flat).workingDirectory(forProjectWithoutFolder: id).path, "/tmp/agents/Folders/\(id)",
                       "A new project without a folder gets one of its own")
        XCTAssertEqual(AgentStorage(root: root).workingDirectory(forProjectWithoutFolder: id).path, "/tmp/agents/Folders/\(id)")
        XCTAssertEqual(AgentStorage(root: root).providersFile.path, "/tmp/agents/agent-providers.json")
    }

    /// On a workspace the app opened itself, instructions set later keep the workspace's tools.
    func testInstructionsSetOnAnAppsWorkspaceKeepItsTools() async throws {
        let root = try temporaryFolder()
        let tools = AgentToolConfiguration([Self.trimClip]) { _ in AgentToolResult(text: "trimmed") }
        let workspace = try AgentWorkspace(workingDirectory: root, storageDirectory: root.appendingPathComponent(".agents"),
                                           project: ProjectId(stableFor: root), instructions: "Edit.", tools: tools)
        defer { workspace.shutdown() }
        let agent = AgentChat(workspace: workspace)
        await agent.open()
        let session = try XCTUnwrap(agent.conversation).connection.session
        XCTAssertFalse(workspace.runtime.hasOwnTools(session), "The workspace's own apply until the app sets the chat's")
        agent.instructions = "Edit the intro."
        XCTAssertEqual(workspace.runtime.sessions.launchContext(session, workspace.project).instructions, "Edit the intro.")
        let kept = try await XCTUnwrap(workspace.runtime.tools(for: session)).handle(AgentToolCall(id: "1", name: "trim_clip", arguments: .object([:])))
        XCTAssertEqual(kept.text, "trimmed")
        await agent.shutdown()
    }

    /// Everything a host could set on a workspace is reachable from `AgentChatConfiguration`,
    /// and the permission policy is in place before the workspace resumes a conversation.
    func testTheConfigurationReachesEveryWorkspaceOption() async throws {
        let root = try temporaryFolder()
        let folder = root.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let recordings = root.appendingPathComponent("Recordings", isDirectory: true)
        var configuration = AgentChatConfiguration(storage: AgentStorage(root: root.appendingPathComponent("Support", isDirectory: true)))
        configuration.launch.executables = [.claude: try fixtureProvider(in: root, named: "claude-fixture", reply: "Done")]
        configuration.permissionPolicy = AgentPermissionPolicy { request in
            request.kind == .network ? .deny(reason: "Offline.") : .ask
        }
        configuration.sessionRecording = AgentSessionRecording(directory: recordings)
        configuration.stallLimits = AgentStallLimits(noticeAfter: 90, stopAfter: 600)
        configuration.keepsMacAwakeWhileWorking = false
        let agent = AgentChat(folder: folder, configuration: configuration)
        await agent.open()
        let workspace = try XCTUnwrap(agent.workspace)
        XCTAssertNotNil(workspace.permissionPolicy, "Given as the workspace opened")
        XCTAssertEqual(workspace.sessionRecording, AgentSessionRecording(directory: recordings))
        XCTAssertEqual(workspace.stallLimits, AgentStallLimits(noticeAfter: 90, stopAfter: 600))
        XCTAssertFalse(workspace.keepsMacAwakeWhileWorking)
        let session = try XCTUnwrap(agent.conversation).connection.session
        let launch = workspace.runtime.sessions.launchContext(session, workspace.project)
        XCTAssertEqual(launch.stallLimits, AgentStallLimits(noticeAfter: 90, stopAfter: 600))
        XCTAssertNotNil(launch.permissionPolicy)
        XCTAssertEqual(launch.recording, AgentSessionRecording(directory: recordings))

        // Claude's own permission modes, through the chat: Auto is refused while the policy is on.
        let conversation = try XCTUnwrap(agent.conversation)
        conversation.refresh()
        let restored = await wait { conversation.controller.snapshot != nil }
        XCTAssertTrue(restored)
        XCTAssertTrue(conversation.connection.capabilities.contains(.nativePermissionModes))
        XCTAssertNotNil(conversation.connection.nativePermissionModeUnavailable?(.auto))
        XCTAssertNil(conversation.connection.nativePermissionModeUnavailable?(.acceptEdits))
        try await agent.setNativePermissionMode(.acceptEdits)
        XCTAssertEqual(agent.nativePermissionMode, .acceptEdits)
        do {
            try await agent.setNativePermissionMode(.auto)
            XCTFail("Auto is refused while the app's policy is on")
        } catch {
            XCTAssertEqual(agentErrorCode(error), .unsupported)
        }
        XCTAssertEqual(agent.nativePermissionMode, .acceptEdits)
        workspace.permissionPolicy = nil
        try await agent.setNativePermissionMode(.auto)
        XCTAssertEqual(agent.nativePermissionMode, .auto)
        await agent.shutdown()
    }

    /// The empty state is the app's SwiftUI, so the app's environment reaches it.
    func testTheEmptyStateGetsTheAppsEnvironment() async throws {
        let root = try temporaryFolder()
        let agent = AgentChat(folder: root, configuration: AgentChatConfiguration(storage: AgentStorage(root: root.appendingPathComponent("Support"))))
        await agent.open()
        defer { Task { await agent.shutdown() } }
        let seen = SeenEnvironment()
        let view = AgentChatView(agent) { EmptyView() } emptyState: { EnvironmentProbe(seen: seen) }
            .environment(\.colorScheme, .dark)
            .tint(.pink)
            .environment(\.consumerMark, "from the app")
            .environment(ConsumerIntegrationTestsModel())
        let hosting = NSHostingView(rootView: view)
        _ = window(hosting, appearance: .aqua)
        hosting.layoutSubtreeIfNeeded()
        let shown = await wait {
            agent.conversation?.emptyStateView?.layoutSubtreeIfNeeded()
            return seen.mark != nil
        }
        XCTAssertTrue(shown)
        XCTAssertEqual(seen.mark, "from the app")
        XCTAssertEqual(seen.scheme, .dark)
        XCTAssertEqual(seen.model, "observed")
    }

    /// A one-pixel PNG, as a marked-up frame stands in for.
    private static func pixelPNG() -> Data? {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.red.setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff) else { return nil }
        return bitmap.representation(using: .png, properties: [:])
    }
}


/// What the empty state's view read from its environment.
@MainActor
private final class SeenEnvironment {
    var mark: String?
    var scheme: SwiftUI.ColorScheme?
    var model: String?
}

private struct ConsumerIntegrationTestsMark: EnvironmentKey { static let defaultValue: String? = nil }
extension EnvironmentValues {
    fileprivate var consumerMark: String? {
        get { self[ConsumerIntegrationTestsMark.self] }
        set { self[ConsumerIntegrationTestsMark.self] = newValue }
    }
}
@Observable private final class ConsumerIntegrationTestsModel { var name = "observed" }

private struct EnvironmentProbe: View {
    let seen: SeenEnvironment
    @Environment(\.consumerMark) private var mark
    @Environment(\.colorScheme) private var scheme
    @Environment(ConsumerIntegrationTestsModel.self) private var model: ConsumerIntegrationTestsModel?

    var body: some View {
        let _ = record()
        Text("Ask for a rough cut")
    }

    private func record() {
        seen.mark = mark
        seen.scheme = scheme
        seen.model = model?.name
    }
}

/// SHA-256 as the apps computed it.
private enum SHA256Digest {
    static func of(_ text: String) -> [UInt8] { Array(SHA256.hash(data: Data(text.utf8))) }
}
