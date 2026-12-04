import SwiftUI
import XCTest
@testable import AgentKit
@testable import AgentUI
@testable import AgentRuntime

@MainActor
final class AgentChatTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-chat-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func wait(_ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    /// A Claude-protocol CLI that answers every message with `reply`, without credentials.
    private func fixtureProvider(in folder: URL, reply: String) throws -> URL {
        let executable = folder.appendingPathComponent("fake-provider")
        let source = #"""
        #!/bin/sh
        while IFS= read -r line; do
            case "$line" in
                *'"type":"control_request"'*)
                    id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
                    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"
                    ;;
                *'"type":"user"'*)
                    printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"result":"REPLY"}'
                    ;;
            esac
        done
        """#.replacingOccurrences(of: "REPLY", with: reply)
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }


    private func sharedFolder() throws -> URL {
        let root = try temporaryFolder()
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        AgentWorkspaces.storageRoot = root.appendingPathComponent("support", isDirectory: true)
        addTeardownBlock { @MainActor in AgentWorkspaces.storageRoot = nil }
        return folder
    }

    /// Whether `workspace` still serves conversations: a shut-down one refuses them.
    private func serves(_ workspace: AgentWorkspace) async -> Bool {
        let connection = workspace.connect(provider: .claude)
        return (try? await connection.request(.create(session: connection.session, project: connection.project, provider: .claude))) != nil
    }

    private static let tool = AgentToolDefinition(name: "trim_clip", description: "Trims the clip.",
                                                  inputSchema: .object(["type": .string("object")]))

    /// One chat shutting down never stops another chat's workspace for the same folder; the
    /// workspace shuts down when the last chat lets go of it.
    func testAChatShuttingDownLeavesAnotherChatsWorkspaceRunning() async throws {
        let folder = try sharedFolder()
        let first = AgentChat(folder: folder), second = AgentChat(folder: folder)
        await first.open()
        await second.open()
        let workspace = try XCTUnwrap(first.workspace)
        XCTAssertTrue(second.workspace === workspace)
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 2)

        await first.shutdown()
        XCTAssertEqual(first.phase, .closed)
        XCTAssertEqual(second.phase, .ready)
        let stillServes = await serves(workspace)
        XCTAssertTrue(stillServes, "The other chat's workspace keeps running")
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 1)

        await second.shutdown()
        let stopped = await serves(workspace)
        XCTAssertFalse(stopped, "The last chat's shutdown shuts it down")

        // Opening the folder again waits for that shutdown, which held its lock.
        let again = AgentChat(folder: folder)
        await again.open()
        XCTAssertEqual(again.phase, .ready)
        XCTAssertFalse(again.workspace === workspace)
        await again.shutdown()
    }

    /// Review 3 L7: a folder renamed or deleted while its chat is open still lets go of its
    /// workspace, its storage lock and its providers when the chat shuts down.
    func testAWorkspaceWhoseFolderMovedIsStillReleased() async throws {
        let folder = try sharedFolder()
        // Opened through a link, which then leads elsewhere, as when a folder is moved.
        let link = folder.deletingLastPathComponent().appendingPathComponent("link")
        let other = folder.deletingLastPathComponent().appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let chat = AgentChat(folder: link)
        await chat.open()
        let workspace = try XCTUnwrap(chat.workspace)
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 1)
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 1, "still known by what it was opened as")
        await chat.shutdown()
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 0)
        let stopped = await serves(workspace)
        XCTAssertFalse(stopped, "it shut down")
    }

    /// Two chats with keys keep separate conversations in one folder, each with its own
    /// tools and instructions, and the same key comes back to its conversation.
    func testKeyedChatsKeepTheirOwnConversationsToolsAndInstructions() async throws {
        let folder = try sharedFolder()
        let firstTools = AgentToolConfiguration([Self.tool]) { _ in .init(text: "intro") }
        let secondTools = AgentToolConfiguration([Self.tool]) { _ in .init(text: "outro") }
        let first = AgentChat(folder: folder, key: "intro.mov", instructions: "Edit intro.mov", tools: firstTools)
        let second = AgentChat(folder: folder, key: "outro.mov", instructions: "Edit outro.mov", tools: secondTools)
        await first.open()
        await second.open()
        let workspace = try XCTUnwrap(first.workspace)
        let mine = try XCTUnwrap(first.conversation?.connection.session)
        let theirs = try XCTUnwrap(second.conversation?.connection.session)
        XCTAssertNotEqual(mine, theirs)
        let sessions = workspace.runtime.sessions
        XCTAssertEqual(sessions.launchContext(mine, workspace.project).instructions, "Edit intro.mov")
        XCTAssertEqual(sessions.launchContext(theirs, workspace.project).instructions, "Edit outro.mov",
                       "Not the instructions of the chat that opened the folder first")
        XCTAssertTrue(workspace.runtime.hasOwnTools(theirs))

        await second.shutdown()
        XCTAssertFalse(workspace.runtime.hasOwnTools(theirs), "A closed chat's conversation lets go of its tools")
        let reopened = AgentChat(folder: folder, key: "outro.mov", instructions: "Edit outro.mov", tools: secondTools)
        await reopened.open()
        XCTAssertEqual(reopened.conversation?.connection.session, theirs, "The key comes back to its conversation")
        await reopened.shutdown()
        await first.shutdown()
    }

    /// A chat whose tools' access doesn't match the folder's open workspace fails with a reason
    /// rather than running with the other chat's tools.
    func testAChatWithOtherToolAccessFailsWithAReason() async throws {
        let folder = try sharedFolder()
        let editor = AgentChat(folder: folder, tools: AgentToolConfiguration([Self.tool]) { _ in .init(text: "") })
        await editor.open()
        let coding = AgentChat(folder: folder)
        await coding.open()
        guard case .failed(let reason) = coding.phase else { return XCTFail("Expected a failure, got \(coding.phase)") }
        XCTAssertTrue(reason.contains("app-only tools"), reason)
        let workspace = try XCTUnwrap(editor.workspace)
        XCTAssertEqual(AgentWorkspaces.holders(of: workspace), 1, "The failed chat holds nothing")
        await editor.shutdown()
    }

    /// `shutdown()` asked while `open()` runs waits for it and then undoes it, so the chat
    /// ends closed, holding nothing.
    func testShutdownDuringOpenEndsClosed() async throws {
        let folder = try sharedFolder()
        let chat = AgentChat(folder: folder)
        let opening = Task { await chat.open() }
        while !chat.isChangingPhase { await Task.yield() }
        await chat.shutdown()
        await opening.value
        XCTAssertEqual(chat.phase, .closed)
        XCTAssertNil(chat.workspace)
        XCTAssertNil(chat.conversation)
        await chat.open()
        XCTAssertEqual(chat.phase, .ready, "Opening again after a shutdown opens")
        await chat.shutdown()
    }

    /// Termination saves drafts and shuts workspaces down synchronously, even when it starts
    /// inside a main-queue job, where no task or other main-queue job can run; it also
    /// covers chats on a workspace the app gave.
    func testTerminationFromAMainQueueJobSavesDraftsAndShutsDown() async throws {
        let folder = try sharedFolder()
        let chat = AgentChat(folder: folder)
        await chat.open()
        let workspace = try XCTUnwrap(chat.workspace)
        let conversation = try XCTUnwrap(chat.conversation)
        let draft = try XCTUnwrap(conversation.connection.draftURL)
        let loaded = await wait { conversation.controller.restoringDraft == false }
        XCTAssertTrue(loaded)
        try conversation.appendToDraft("Trim the intro", expectedPrompt: "")

        let root = try temporaryFolder()
        let given = try AgentWorkspace(workingDirectory: folder, storageDirectory: root.appendingPathComponent("given"),
                                       project: ProjectId())
        defer { given.shutdown() }
        let appChat = AgentChat(workspace: given)
        await appChat.open()
        XCTAssertTrue(AgentChatLifecycle.live.contains { $0 === appChat }, "A chat on the app's workspace is covered too")

        let finished = expectation(description: "terminated")
        let started = Date()
        DispatchQueue.main.async {
            MainActor.assumeIsolated { AgentChatLifecycle.terminate() }
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertLessThan(Date().timeIntervalSince(started), AgentChatLifecycle.terminationTimeout,
                          "It never waits out its deadline on a deadlock")
        XCTAssertEqual(chat.phase, .closed)
        XCTAssertEqual(appChat.phase, .closed)
        XCTAssertTrue(conversation.isDisposed)
        let saved = try String(contentsOf: draft, encoding: .utf8)
        XCTAssertTrue(saved.contains("Trim the intro"), "The draft was saved before it returned")
        let stopped = await serves(workspace)
        XCTAssertFalse(stopped, "The folder's workspace shut down before it returned")
        let appsStillServes = await serves(given)
        XCTAssertTrue(appsStillServes, "The app's own workspace is the app's to shut down")
    }
    func testFolderChatOpensSharedWorkspaceResumesAndStartsNewConversations() async throws {
        let root = try temporaryFolder()
        let folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        AgentWorkspaces.storageRoot = root.appendingPathComponent("support", isDirectory: true)
        defer { AgentWorkspaces.storageRoot = nil }

        let chat = AgentChat(folder: folder)
        XCTAssertEqual(chat.phase, .opening, "Creating a chat does no work")
        XCTAssertNil(chat.workspace)
        await chat.open()
        XCTAssertEqual(chat.phase, .ready)
        let workspace = try XCTUnwrap(chat.workspace)
        let first = try XCTUnwrap(chat.conversation)
        XCTAssertEqual(workspace.project, ProjectId(stableFor: folder))
        XCTAssertTrue(workspace.storageDirectory.path.hasPrefix(AgentWorkspaces.storageRoot?.standardizedFileURL.path ?? "-"))
        XCTAssertEqual(chat.title, "Agent")

        let again = AgentChat(folder: folder)
        await again.open()
        XCTAssertTrue(again.workspace === workspace, "Chats for one folder share its workspace and lock")
        XCTAssertEqual(again.conversation?.connection.session, first.connection.session, "The conversation shown last resumes")

        chat.startNewConversation()
        let next = try XCTUnwrap(chat.conversation)
        XCTAssertNotEqual(next.connection.session, first.connection.session)
        XCTAssertEqual(workspace.remembered.session, next.connection.session, "The new conversation is the one to resume")
        let released = await wait { first.isDisposed }
        XCTAssertTrue(released, "The replaced conversation is released")

        await again.shutdown()
        await chat.shutdown()
        XCTAssertNil(chat.conversation)
        XCTAssertTrue(next.isDisposed)
    }

    func testMissingFolderFailsWithAReasonAndRetries() async throws {
        let root = try temporaryFolder()
        AgentWorkspaces.storageRoot = root
        defer { AgentWorkspaces.storageRoot = nil }
        let chat = AgentChat(folder: root.appendingPathComponent("missing", isDirectory: true))
        await chat.open()
        guard case .failed(let reason) = chat.phase else { return XCTFail("Expected a failure, got \(chat.phase)") }
        XCTAssertFalse(reason.isEmpty)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("missing"), withIntermediateDirectories: true)
        await chat.open()
        XCTAssertEqual(chat.phase, .ready, "Opening again tries again")
        await chat.shutdown()
    }

    // MARK: Review 4 M4 and L5: a folder view's chat outlives the view

    /// What the host view shows, changed by the test as an app changes its state.
    @Observable
    @MainActor
    final class FolderHost {
        var shows = true
        var instructions = "Edit intro.mov"
    }

    private struct FolderHostView: View {
        let host: FolderHost
        let folder: URL
        let configuration: AgentChatConfiguration

        var body: some View {
            if host.shows {
                AgentChatView(folder: folder, instructions: host.instructions, configuration: configuration)
            } else {
                Color.clear
            }
        }
    }

    /// A Claude-protocol CLI that takes every message and never finishes its turn.
    private func endlessProvider(in folder: URL) throws -> URL {
        let executable = folder.appendingPathComponent("endless-provider")
        let source = #"""
        #!/bin/sh
        while IFS= read -r line; do
            case "$line" in
                *'"type":"control_request"'*)
                    id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\([^"]*\)".*/\1/p')
                    printf '{"type":"control_response","response":{"subtype":"success","request_id":"%s","response":{}}}\n' "$id"
                    ;;
            esac
        done
        """#
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return executable
    }

    /// Hosts `host`'s view in a window, as an inspector shows it.
    private func show(_ host: FolderHost, folder: URL, configuration: AgentChatConfiguration) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: FolderHostView(host: host, folder: folder, configuration: configuration))
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    private func liveChats(in folder: URL) -> [AgentChat] {
        AgentChatLifecycle.live.filter { $0.folder?.standardizedFileURL.path == folder.standardizedFileURL.path }
    }

    /// Hiding a folder view, as closing an inspector does, keeps its chat, its workspace and
    /// the turn running; showing it again shows the same conversation.
    func testHidingAFolderViewLeavesTheAgentWorking() async throws {
        let folder = try sharedFolder()
        var configuration = AgentChatConfiguration()
        configuration.launch.executables[.claude] = try endlessProvider(in: folder.deletingLastPathComponent())
        let host = FolderHost()
        _ = show(host, folder: folder, configuration: configuration)
        let opened = await wait { self.liveChats(in: folder).first?.phase == .ready }
        XCTAssertTrue(opened)
        weak let chat = liveChats(in: folder).first
        let session = chat?.conversation?.connection.session
        try await chat?.submit("Render the whole timeline")
        let working = await wait { chat?.isWorking == true }
        XCTAssertTrue(working)

        host.shows = false
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNotNil(chat, "The chat outlives its view")
        XCTAssertEqual(chat?.phase, .ready)
        XCTAssertEqual(chat?.isWorking, true, "The turn keeps running")
        if let workspace = chat?.workspace {
            let serves = await serves(workspace)
            XCTAssertTrue(serves, "Its workspace stays open")
        }

        host.shows = true
        let back = await wait { self.liveChats(in: folder).first?.phase == .ready }
        XCTAssertTrue(back)
        XCTAssertEqual(liveChats(in: folder).count, 1)
        XCTAssertTrue(liveChats(in: folder).first === chat, "The same chat is shown again")
        XCTAssertEqual(liveChats(in: folder).first?.conversation?.connection.session, session)
        await chat?.shutdown()
    }

    /// A chat no view shows is shut down once idle for the grace period, and the next view
    /// opens it again on the same conversation.
    func testAnUnseenIdleFolderChatShutsDownAfterItsGrace() async throws {
        let folder = try sharedFolder()
        let grace = AgentFolderChats.idleGrace
        AgentFolderChats.idleGrace = .milliseconds(100)
        addTeardownBlock { @MainActor in AgentFolderChats.idleGrace = grace }
        let host = FolderHost()
        _ = show(host, folder: folder, configuration: AgentChatConfiguration())
        let opened = await wait { AgentFolderChats.existing(folder: folder, key: nil)?.phase == .ready }
        XCTAssertTrue(opened)
        let chat = try XCTUnwrap(AgentFolderChats.existing(folder: folder, key: nil))
        let session = chat.conversation?.connection.session

        host.shows = false
        let closed = await wait { chat.phase == .closed }
        XCTAssertTrue(closed, "Shut down after the grace")
        XCTAssertNil(AgentFolderChats.existing(folder: folder, key: nil))

        host.shows = true
        let reopened = await wait { AgentFolderChats.existing(folder: folder, key: nil)?.phase == .ready }
        XCTAssertTrue(reopened)
        let again = try XCTUnwrap(AgentFolderChats.existing(folder: folder, key: nil))
        XCTAssertEqual(again.conversation?.connection.session, session, "The same conversation resumes")
        await again.shutdown()
    }

    /// Review 4 L9: replacing a conversation whose turn still runs never says the turn ended.
    func testClosingAConversationMidTurnDoesNotEndItsTurn() async throws {
        let folder = try sharedFolder()
        var configuration = AgentChatConfiguration()
        configuration.launch.executables[.claude] = try endlessProvider(in: folder.deletingLastPathComponent())
        let chat = AgentChat(folder: folder, configuration: configuration)
        var events: [AgentChatEvent] = []
        chat.onEvent = { events.append($0) }
        await chat.open()
        let first = try XCTUnwrap(chat.conversation?.connection.session)
        try await chat.submit("Render the whole timeline")
        let started = await wait { events.contains(.turnDidStart(first)) }
        XCTAssertTrue(started)
        chat.startNewConversation()
        XCTAssertTrue(events.contains(.didCloseConversation(first)))
        XCTAssertFalse(events.contains { if case .turnDidEnd(first, _) = $0 { true } else { false } }, "\(events)")
        await chat.shutdown()
    }

    /// Review 4 L9: a chat whose launch options differ from its project's open workspace is told which.
    func testLaunchOptionsAnOpenWorkspaceIgnoresAreNamed() {
        let open = AgentLaunchOptions()
        var other = open
        other.environment["MY_APP_SOCKET"] = "/tmp/socket"
        other.providers = [.codex]
        XCTAssertEqual(AgentWorkspaces.ignoredLaunchOptions(other, open: open), ["environment", "providers"])
        XCTAssertEqual(AgentWorkspaces.ignoredLaunchOptions(open, open: open), [])
    }

    /// Instructions a folder view is given later reach its chat.
    func testAFolderViewsLaterInstructionsReachItsChat() async throws {
        let folder = try sharedFolder()
        let host = FolderHost()
        _ = show(host, folder: folder, configuration: AgentChatConfiguration())
        let opened = await wait { self.liveChats(in: folder).first?.phase == .ready }
        XCTAssertTrue(opened)
        let chat = try XCTUnwrap(liveChats(in: folder).first)
        host.instructions = "Edit outro.mov"
        let updated = await wait { chat.instructions == "Edit outro.mov" }
        XCTAssertTrue(updated)
        let session = try XCTUnwrap(chat.conversation?.connection.session)
        let workspace = try XCTUnwrap(chat.workspace)
        XCTAssertEqual(workspace.runtime.sessions.launchContext(session, workspace.project).instructions, "Edit outro.mov")
        await chat.shutdown()
    }

    func testChatStreamsAReplyFromAFixtureProviderAndReportsState() async throws {
        let folder = try temporaryFolder()
        let work = folder.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let workspace = try AgentWorkspace(workingDirectory: work, storageDirectory: folder.appendingPathComponent("state"),
                                           project: ProjectId(stableFor: work),
                                           executables: [.claude: try fixtureProvider(in: folder, reply: "Hello from the fixture")])
        defer { workspace.shutdown() }
        let chat = AgentChat(workspace: workspace)
        await chat.open()
        let conversation = try XCTUnwrap(chat.conversation)
        conversation.refresh()
        let connection = conversation.connection
        _ = try await connection.request(.create(session: connection.session, project: connection.project, provider: .claude))
        _ = try await connection.request(.send(session: connection.session, text: "Rename the intro clip", model: nil))

        let titled = await wait { chat.title == "Rename the intro clip" }
        XCTAssertTrue(titled, "The chat's title follows the conversation")
        let replied = await wait { conversation.snapshot?.items.contains { $0.kind == .assistant && $0.text.contains("Hello from the fixture") } == true }
        XCTAssertTrue(replied)
        let idle = await wait { !chat.isWorking }
        XCTAssertTrue(idle)
        // Out of sight, the finished turn wants a look until the conversation is seen.
        let badged = await wait { chat.attention?.reason == .finished }
        XCTAssertTrue(badged)
        XCTAssertTrue(chat.needsAttention)

        await chat.shutdown()
        let still = try await workspace.connect(provider: .claude, session: connection.session).request(.read(session: connection.session))
        XCTAssertEqual(still.session, connection.session, "The chat leaves a workspace the app gave it open")
    }
}
