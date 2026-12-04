import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// The provider's own permission modes, chosen under Permissions in the composer's model menu.
@MainActor
final class AgentNativePermissionModeTests: XCTestCase {
    /// A backend that keeps the conversation's native mode and refuses Auto, as one with a
    /// host permission policy does.
    private final class Backend: @unchecked Sendable {
        let session = SessionId(), project = ProjectId()
        private let lock = NSLock()
        private var _snapshot: AgentChatSnapshot
        private var _asked: [AgentConversationRequest] = []
        var policyIsOn = true

        init(provider: AgentChatProvider) {
            _snapshot = AgentChatSnapshot(session: session, project: project, provider: provider, status: .idle, revision: 1)
        }
        var snapshot: AgentChatSnapshot { lock.withLock { _snapshot } }
        var asked: [AgentConversationRequest] { lock.withLock { _asked } }

        func connection(capabilities: AgentCapabilities = .all.union(.nativePermissionModes)) -> AgentConnection {
            var connection = AgentConnection(session: session, project: project, provider: snapshot.provider,
                                             request: { [self] _ in snapshot }, observe: { AsyncStream { _ in } })
            connection.capabilities = capabilities
            connection.conversation = { [self] request in
                lock.withLock { _asked.append(request) }
                guard case .setNativePermissionMode(_, let mode) = request else { throw ErrorReply(code: .unsupported, message: "") }
                if mode == .auto, policyIsOn { throw ServiceError(.unsupported, "Not available while the app's permission policy is on.") }
                return lock.withLock {
                    _snapshot.nativePermissionMode = mode
                    _snapshot.revision += 1
                    return .snapshot(_snapshot)
                }
            }
            connection.nativePermissionModeUnavailable = { [self] mode in
                mode == .auto && policyIsOn ? "Not available while the app's permission policy is on." : nil
            }
            return connection
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), "The pane did not settle")
    }

    private func choose(_ title: String, in item: NSMenuItem) throws {
        let choice = try XCTUnwrap(item.submenu?.items.first { $0.title == title })
        XCTAssertTrue(choice.isEnabled, "\(title) can be chosen")
        _ = try XCTUnwrap(choice.target).perform(try XCTUnwrap(choice.action), with: choice)
    }

    func testClaudesModesAreOfferedWithTheirHelpAndAutoSaysWhyItIsOff() async throws {
        let backend = Backend(provider: .claude)
        let conversation = AgentConversationViewController(connection: backend.connection())
        defer { conversation.dispose() }
        let pane = conversation.controller
        pane.refresh()
        try await wait { pane.snapshot != nil }
        let theme = AgentTheme(systemIsDark: false)
        let item = try XCTUnwrap(pane.nativePermissionMenuItem(theme: theme))
        XCTAssertEqual(item.title, "Permissions")
        XCTAssertEqual(item.badge?.stringValue, "Ask")
        let choices = try XCTUnwrap(item.submenu?.items.compactMap { $0 as? AgentNativeModeMenuItem })
        XCTAssertEqual(choices.map(\.title), ["Ask as usual", "Accept edits", "Auto (Claude reviews)"])
        XCTAssertEqual(choices.map(\.state), [.on, .off, .off])
        XCTAssertEqual(choices.map(\.isEnabled), [true, true, false], "Auto is off while the app's policy is on")
        XCTAssertEqual(choices[1].toolTip, AgentNativePermissionMode.acceptEdits.help)
        XCTAssertTrue(choices[2].toolTip?.contains("Not available while the app's permission policy is on.") == true, "And says why")
        if #available(macOS 14.4, *) { XCTAssertEqual(choices[2].subtitle, "Not available while the app's permission policy is on.") }

        try choose("Accept edits", in: item)
        try await wait { pane.snapshot?.nativePermissionMode == .acceptEdits && pane.nativeModeTask == nil }
        XCTAssertEqual(backend.asked, [.setNativePermissionMode(session: backend.session, mode: .acceptEdits)])
        XCTAssertEqual(conversation.state.nativePermissionMode, .acceptEdits)
        XCTAssertEqual(pane.surface.modelPicker.permissionsTitle, "Accept edits")
        XCTAssertTrue(pane.surface.modelPicker.toolTip?.contains("Accept edits") == true, "The picker's help names the mode on")
        XCTAssertEqual(pane.nativePermissionMenuItem(theme: theme)?.badge?.stringValue, "Accept edits")

        // A refusal the menu couldn't foresee shows its reason.
        do {
            try await conversation.setNativePermissionMode(.auto)
            XCTFail("Auto is refused")
        } catch {
            XCTAssertEqual(agentErrorCode(error), .unsupported)
        }
        backend.policyIsOn = false
        try await conversation.setNativePermissionMode(.auto)
        XCTAssertEqual(conversation.state.nativePermissionMode, .auto)
        try choose("Ask as usual", in: try XCTUnwrap(pane.nativePermissionMenuItem(theme: theme)))
        try await wait { pane.snapshot?.nativePermissionMode == nil && pane.nativeModeTask == nil }
    }

    func testOtherProvidersAndOlderBackendsOfferNoPermissionsEntry() async throws {
        let codex = Backend(provider: .codex)
        let conversation = AgentConversationViewController(connection: codex.connection())
        defer { conversation.dispose() }
        conversation.controller.refresh()
        try await wait { conversation.controller.snapshot != nil }
        XCTAssertNil(conversation.controller.nativePermissionMenuItem(theme: AgentTheme(systemIsDark: false)), "Codex has none")

        let older = Backend(provider: .claude)
        let old = AgentConversationViewController(connection: older.connection(capabilities: .all))
        defer { old.dispose() }
        old.controller.refresh()
        try await wait { old.controller.snapshot != nil }
        XCTAssertNil(old.controller.nativePermissionMenuItem(theme: AgentTheme(systemIsDark: false)),
                     "A backend that didn't say it takes the request is never sent it")
        XCTAssertTrue(older.asked.isEmpty)
    }
}
