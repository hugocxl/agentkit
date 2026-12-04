import AgentCore
import AppKit
import XCTest
@testable import AgentUI

@MainActor
final class AgentToolCallVisibilityTests: XCTestCase {
    private var suite: String!

    override func setUp() {
        super.setUp()
        suite = "AgentToolCallVisibilityTests-\(UUID())"
        AgentToolCallVisibility.defaults = UserDefaults(suiteName: suite) ?? .standard
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        AgentToolCallVisibility.defaults = .standard
        super.tearDown()
    }

    private let items: [AgentChatItem] = [
        .init(id: "u1", kind: .user, text: "Fix the build"),
        .init(id: "think", kind: .tool, text: "Thinking", detail: "Hmm", workContext: .init(itemType: "reasoning")),
        .init(id: "note", kind: .assistant, text: "Looking at the failure"),
        .init(id: "read", kind: .tool, text: "Read", tool: .init(category: .read, status: .completed)),
        .init(id: "bad", kind: .tool, text: "Bash", tool: .init(category: .command, status: .completed, exitCode: 1)),
        .init(id: "plan", kind: .tool, text: "Plan", workContext: .init(itemType: "proposed_plan")),
        .init(id: "ask", kind: .approval, text: "Run tests?", isComplete: false),
        .init(id: "answer", kind: .assistant, text: "Fixed."),
        .init(id: "u2", kind: .user, text: "Now the docs"),
        .init(id: "running", kind: .tool, text: "Bash", isComplete: false, tool: .init(category: .command, status: .running)),
        .init(id: "partial", kind: .assistant, text: "Updating", isComplete: false),
    ]
    private var turns: [AgentChatTurn] {
        [AgentChatTurn(userItemID: "u1", startedAt: Date(), completedAt: Date(), status: .idle),
         AgentChatTurn(userItemID: "u2", startedAt: Date())]
    }

    private func shown(_ visibility: AgentToolCallVisibility) -> [String] {
        visibility.filter(items, turns: turns).map(\.id)
    }

    func testEachChoiceHidesOnlyItsShareOfTheWork() {
        XCTAssertEqual(shown(.all), items.map(\.id))
        XCTAssertEqual(shown(.hideSuccessful), ["u1", "think", "note", "bad", "plan", "ask", "answer", "u2", "running", "partial"],
                       "A finished call stays only when it failed; a running one shows")
        XCTAssertEqual(shown(.hideAll), ["u1", "note", "bad", "plan", "ask", "answer", "u2", "partial"],
                       "No calls or thinking, but failures, plans and approvals stay")
        XCTAssertEqual(shown(.zen), ["u1", "bad", "plan", "ask", "answer", "u2"],
                       "Each prompt, then the finished turn's final reply; nothing yet for the running turn")
    }

    func testChoiceIsRememberedAndOpenConversationsFollowIt() throws {
        XCTAssertEqual(AgentToolCallVisibility.current, .all)
        let pane = AgentPaneView(frame: NSRect(x: 0, y: 0, width: 680, height: 700))
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, status: .working, items: items)
        snapshot.turns = turns
        pane.render(snapshot)
        func shows(_ id: String) -> Bool { pane.transcript.accessibilityEntries.contains { $0.items.contains { $0.id == id } } }
        XCTAssertTrue(shows("read"))
        AgentToolCallVisibility.current = .hideAll
        XCTAssertEqual(AgentToolCallVisibility.defaults.string(forKey: AgentToolCallVisibility.key), "hideAll")
        XCTAssertEqual(pane.toolCallVisibility, .hideAll)
        XCTAssertFalse(shows("running"))

        XCTAssertTrue(pane.performFind(.open))
        XCTAssertTrue(shows("running"), "Find shows hidden work so every match has a place")
        XCTAssertTrue(pane.performFind(.close))
        XCTAssertFalse(shows("running"))

        let menu = try XCTUnwrap(pane.conversationMenuItems().first { $0.title == "Tool Calls" }?.submenu)
        XCTAssertEqual(menu.items.map(\.title), ["Show All", "Hide Successful", "Hide All", "Zen"])
        XCTAssertEqual(menu.items.first { $0.state == .on }?.title, "Hide All")
    }
}
