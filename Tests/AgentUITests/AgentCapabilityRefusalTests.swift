import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// A transport that declares nothing claims every capability; the first refusal must take
/// the control away rather than let it fail on every use.
@MainActor
final class AgentCapabilityRefusalTests: XCTestCase {
    @MainActor
    private final class Backend {
        let session = SessionId()
        let project = ProjectId()
        var planRequests = 0
        lazy var snapshot = AgentChatSnapshot(session: session, project: project, provider: .claude,
                                              items: [AgentChatItem(kind: .user, text: "Hello")])

        func request(_ request: AgentChatRequest) async throws -> AgentChatSnapshot {
            if case .setPlan = request {
                planRequests += 1
                throw ErrorCode.unsupported
            }
            return snapshot
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("The pane did not settle")
    }

    func testPlanModeIsWithdrawnAfterTheBackendRefusesIt() async throws {
        let backend = Backend()
        let pane = AgentPaneController(session: backend.session, project: backend.project, provider: .claude) { [backend] in
            try await backend.request($0)
        }
        defer { pane.dispose() }
        XCTAssertEqual(pane.capabilities, .all, "A connection that sets nothing claims every feature")
        pane.refresh()
        try await wait { pane.snapshot != nil }
        XCTAssertFalse(pane.surface.plan.isHidden, "Plan mode is offered on the default capabilities")

        pane.togglePlanMode()
        try await wait { !pane.capabilities.contains(.planMode) }
        XCTAssertTrue(pane.surface.plan.isHidden, "The refused control goes away")
        XCTAssertTrue(pane.composerCoordinator.disabledActions.contains("plan"), "/plan is no longer suggested")
        XCTAssertTrue(pane.capabilities.contains(.attachments), "Only the refused feature is withdrawn")

        try await wait { pane.commandTask == nil }
        pane.togglePlanMode()
        XCTAssertEqual(backend.planRequests, 1, "It isn't asked for again")
    }
}
