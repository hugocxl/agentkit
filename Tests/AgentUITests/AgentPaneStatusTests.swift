import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// The conversation is never blank or frozen: every wait that lasts says what it waits for.
@MainActor
final class AgentPaneStatusTests: XCTestCase {
    private final class Backend: @unchecked Sendable {
        let session = SessionId()
        let project = ProjectId()
        var readDelay: Duration = .zero
        lazy var snapshot = AgentChatSnapshot(session: session, project: project, provider: .claude, status: .idle, revision: 2)

        @MainActor func controller() -> AgentPaneController {
            AgentPaneController(session: session, project: project, provider: .claude) { [self] _ in
                if readDelay > .zero { try await Task.sleep(for: readDelay) }
                return snapshot
            }
        }
    }

    private func wait(_ timeout: TimeInterval = 5, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("The pane never got there", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A window, so the pane lays out and speaks as it does on screen.
    private func show(_ pane: AgentPaneController) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 640), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        pane.view.frame = window.contentLayoutRect
        window.contentView = pane.view
        return window
    }

    /// The reported gap: a provider added in the agent settings while the conversation
    /// offers to add one. The settings announce the change before the backend has saved it,
    /// then again once it has, and listing the new provider's models takes seconds. From
    /// the moment the setup has lasted long enough to show until the composer is ready, the
    /// conversation always says what it is doing.
    func testAddingAProviderShowsItBeingSetUpUntilTheComposerIsReady() async throws {
        let backend = Backend()
        let pane = backend.controller()
        let window = show(pane)
        defer { pane.dispose(); window.close() }
        var spoken: [String] = []
        pane.announceTransition = { spoken.append($0.text) }
        let added = AgentProviderConfig(id: "claude-work", kind: .claude, name: "Work")
        var saved: [AgentProviderConfig] = []
        pane.loadProviders = { AgentProvidersState(settings: AgentProviderSettings(providers: saved)) }
        pane.loadProviderModelCatalog = { config, _ in
            guard config.id == added.id else { return .init(models: []) }
            try await Task.sleep(for: .milliseconds(1500))
            return .init(models: [.init(id: "opus", title: "Opus 5.5", reasoningEfforts: [.high], isDefault: true)])
        }
        pane.openAgentSettings = { _ in }
        pane.addAgentProvider = {}
        pane.refresh()
        try await wait { pane.snapshot != nil && pane.surface.providerGap == .noneAdded }

        // The settings show the change and announce it at once; the backend saves it a moment later.
        let changed = Date()
        NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(100))
        saved = [added]
        NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil)

        func indicated() -> Bool {
            pane.surface.providerGapShowsProgress
                || (pane.surface.noticeTone == .progress && pane.surface.noticeMessage.hasPrefix("Setting up"))
        }
        func ready() -> Bool {
            pane.surface.providerGap == nil && pane.canSend && pane.surface.model.labelText == "Opus 5.5"
                && pane.surface.noticeMessage.isEmpty
        }
        var sawSetup = false
        while !ready() {
            let elapsed = Date().timeIntervalSince(changed)
            XCTAssertLessThan(elapsed, 5, "the provider never became ready")
            if elapsed > 5 { break }
            if elapsed > pane.progress.revealDelay + 0.1 {
                XCTAssertTrue(indicated() || ready(), "nothing said what happens \(Int(elapsed * 1000)) ms after the change: "
                              + "gap \(String(describing: pane.surface.providerGap)), notice “\(pane.surface.noticeMessage)”")
                sawSetup = sawSetup || pane.surface.noticeMessage == "Setting up Work…"
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(sawSetup, "the setup named the provider it set up")
        XCTAssertEqual(pane.selection.providerKey, "claude-work")
        XCTAssertFalse(pane.surface.composerHidden, "the composer is ready to type in")
        pane.surface.composer.string = "Hello"
        XCTAssertTrue(pane.canSendDraft)
        XCTAssertEqual(spoken.filter { $0.hasPrefix("Setting up") }.count, 1, "the setup is announced once")
        XCTAssertEqual(spoken.last, "Work is ready.")
    }

    /// A provider whose models can't be listed still leaves a usable composer, and says so.
    func testAProviderThatCannotListModelsSaysSoAndStaysUsable() async throws {
        let backend = Backend()
        let pane = backend.controller()
        let window = show(pane)
        defer { pane.dispose(); window.close() }
        pane.progress.revealDelay = 0
        var saved: [AgentProviderConfig] = []
        pane.loadProviders = { AgentProvidersState(settings: AgentProviderSettings(providers: saved)) }
        pane.loadProviderModelCatalog = { _, _ in
            try await Task.sleep(for: .milliseconds(200))
            throw ModelError("The CLI didn't answer.")
        }
        pane.openAgentSettings = { _ in }
        pane.refresh()
        try await wait { pane.snapshot != nil && pane.surface.providerGap == .noneAdded }
        saved = [.builtIn(.codex)]
        pane.providerSettingsChanged()
        try await wait { pane.surface.noticeMessage.hasPrefix("Couldn't list Codex's models") }
        XCTAssertEqual(pane.surface.noticeTone, .warning)
        XCTAssertNil(pane.surface.providerGap)
        pane.surface.composer.string = "Hello"
        XCTAssertTrue(pane.canSendDraft, "messages use the provider's default model")
    }

    /// A slow first read says it is opening the conversation, and shows no greeting that
    /// might belong to an empty one.
    func testASlowFirstReadSaysTheConversationIsOpening() async throws {
        let backend = Backend()
        backend.readDelay = .milliseconds(700)
        backend.snapshot.items = [AgentChatItem(kind: .user, text: "Earlier question")]
        let pane = backend.controller()
        let window = show(pane)
        defer { pane.dispose(); window.close() }
        pane.refresh()
        pane.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(pane.surface.noticeMessage, "", "a fast read never shows a wait")
        XCTAssertTrue(pane.surface.greetingHidden, "nothing claims the conversation is empty before it is read")
        try await wait { pane.surface.noticeMessage == "Opening the conversation…" }
        XCTAssertEqual(pane.surface.noticeTone, .progress)
        try await wait { pane.snapshot != nil }
        XCTAssertEqual(pane.surface.noticeMessage, "")
    }

    /// The agent's process starting says so once it takes a moment, then that it still is.
    func testAColdStartSaysTheAgentIsStartingAndThenThatItStillIs() async throws {
        let backend = Backend()
        let user = AgentChatItem(id: "u1", kind: .user, text: "Hello")
        backend.snapshot.items = [user]
        backend.snapshot.status = .working
        backend.snapshot.turns = [AgentChatTurn(userItemID: "u1", startedAt: Date())]
        backend.snapshot.activity = AgentChatActivity(kind: .starting)
        let pane = backend.controller()
        let window = show(pane)
        defer { pane.dispose(); window.close() }
        pane.progress.slowAfter = 1
        XCTAssertNil(pane.progress.startingStatus(provider: "Claude Code", since: Date()), "a fast start never shows")
        pane.refresh()
        try await wait { pane.surface.noticeMessage == "Starting Claude Code…" }
        XCTAssertEqual(pane.surface.noticeTone, .progress)
        XCTAssertFalse(pane.surface.stop.isHidden, "Stop is the way out")
        try await wait(3) { pane.surface.noticeMessage.hasPrefix("Still starting Claude Code.") }

        backend.snapshot.activity = nil
        backend.snapshot.revision = 3
        pane.refresh()
        try await wait { pane.surface.noticeMessage.isEmpty }
    }
}
