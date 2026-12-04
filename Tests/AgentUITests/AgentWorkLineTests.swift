import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// The one line a stretch of the agent's work shows as: where its boundaries fall, how it
/// moves, what VoiceOver hears, and what a streamed update costs.
@MainActor
final class AgentWorkLineTests: XCTestCase {
    override func tearDown() {
        AgentWorkLabel.prefersReducedMotion = { AccessibilityOptions.current().reduceMotion }
        AgentWorkAnnouncer.shared.enabled = { NSWorkspace.shared.isVoiceOverEnabled }
        AgentWorkAnnouncer.shared.post = { text, element in
            NSAccessibility.post(element: element, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.low.rawValue])
        }
        AgentWorkAnnouncer.shared.reset()
        super.tearDown()
    }

    private func read(_ id: String, status: AgentToolActivity.Status = .completed) -> AgentChatItem {
        AgentChatItem(id: id, kind: .tool, text: "Read", isComplete: status != .running,
                      tool: .init(name: "Read", category: .read, input: "{\"file_path\":\"/w/\(id).swift\"}", status: status, filePaths: ["/w/\(id).swift"]))
    }

    private func bash(_ id: String, _ command: String, status: AgentToolActivity.Status = .running) -> AgentChatItem {
        AgentChatItem(id: id, kind: .tool, text: "Bash", isComplete: status != .running,
                      tool: .init(name: "Bash", category: .command, input: "{\"command\":\"\(command)\"}", status: status, presentation: .command))
    }

    /// A document in a window, so rows animate as they do on screen.
    private func mountedDocument(width: CGFloat = 360) -> (AgentTranscriptDocument, NSWindow) {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: 0, width: width, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let document = AgentTranscriptDocument(frame: NSRect(x: 0, y: 0, width: width, height: 600))
        window.contentView = document
        return (document, window)
    }

    func testStretchesBreakAtProsePromptsCardsAndRequests() {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), read("a"), read("b"),
                     AgentChatItem(id: "plan", kind: .tool, text: "Proposed plan", detail: "1. Do", workContext: .init(itemType: "proposed_plan")),
                     read("c"),
                     AgentChatItem(id: "note", kind: .notice, text: "Switched model."),
                     read("d"),
                     AgentChatItem(id: "ask", kind: .approval, text: "Allow?", isComplete: false),
                     read("e"),
                     AgentChatItem(id: "say", kind: .assistant, text: "Looking"),
                     read("f"), read("g")]
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "u", startedAt: Date(), status: .waiting)])
        document.reflow(viewportWidth: 700)
        let lines = document.entryDescriptions.compactMap { description -> String? in
            guard description.hasPrefix("Entry(id: \"work:") else { return nil }
            return String(description.dropFirst("Entry(id: \"".count).prefix { $0 != "\"" })
        }
        XCTAssertEqual(lines, ["work:a", "work:c", "work:d", "work:e", "work:f"], "Each stretch is a line where it happened")
        XCTAssertTrue((document.mountedRow("work:f") as? AgentWorkLineRow)?.isLive == true, "The turn's end is live")
        XCTAssertFalse((document.mountedRow("work:a") as? AgentWorkLineRow)?.isLive ?? true)
    }

    func testAStreamedUpdateMeasuresOnlyTheRowItChanged() {
        let document = AgentTranscriptDocument(frame: .zero)
        var items: [AgentChatItem] = []
        var turns: [AgentChatTurn] = []
        for index in 0..<40 {
            items += [AgentChatItem(id: "u\(index)", kind: .user, text: "Question \(index)"), read("r\(index)"),
                      AgentChatItem(id: "a\(index)", kind: .assistant, text: "Answer \(index)")]
            turns.append(AgentChatTurn(userItemID: "u\(index)", startedAt: Date(timeIntervalSince1970: Double(index)),
                                       completedAt: Date(timeIntervalSince1970: Double(index) + 1), status: .idle))
        }
        items += [AgentChatItem(id: "u", kind: .user, text: "Now"), read("x"), bash("b", "swift build")]
        turns.append(AgentChatTurn(userItemID: "u", startedAt: Date()))
        document.update(items, omittedCount: 0, turns: turns)
        document.reflow(viewportWidth: 700)
        document.updateViewport(NSRect(x: 0, y: 1_000_000, width: 700, height: 2_000), followingEnd: true)
        let line = document.mountedRow("work:x") as? AgentWorkLineRow
        XCTAssertEqual(line?.label.text.string, "Running swift build")
        // A step finishes and the answer starts to stream: the line settles, the answer is new.
        items[items.count - 1].isComplete = true
        items[items.count - 1].tool?.status = .completed
        items.append(AgentChatItem(id: "say", kind: .assistant, text: "Built", isComplete: false))
        document.update(items, omittedCount: 0, turns: turns)
        document.updateViewport(NSRect(x: 0, y: 1_000_000, width: 700, height: 2_000), followingEnd: true)
        let lineFrame = document.frameForEntry("work:x")
        // Streaming more words into the answer touches its row alone.
        let before = document.measurementCount
        for word in ["Built cleanly", "Built cleanly, and", "Built cleanly, and the tests pass."] {
            items[items.count - 1].text = word
            document.update(items, omittedCount: 0, turns: turns, unchangedLead: items.count - 1)
            document.updateViewport(NSRect(x: 0, y: 1_000_000, width: 700, height: 2_000), followingEnd: true)
        }
        XCTAssertEqual(document.measurementCount - before, 3, "One measure per streamed update: the answer's")
        XCTAssertLessThanOrEqual(document.rebuiltEntryCount, 8, "Only the newest turns are rebuilt, not the conversation")
        XCTAssertEqual(document.frameForEntry("work:x"), lineFrame, "The line above doesn't move")
        XCTAssertTrue(document.mountedRow("work:x") === line)
    }

    func testTheLiveLineSweepsAndCrossfadesAndASettledLineIsStill() throws {
        AgentWorkLabel.prefersReducedMotion = { false }
        let (document, window) = mountedDocument()
        defer { window.close() }
        var items = [AgentChatItem(id: "u", kind: .user, text: "go"), read("a", status: .running)]
        let turn = AgentChatTurn(userItemID: "u", startedAt: Date())
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        let line = try XCTUnwrap(document.mountedRow("work:a") as? AgentWorkLineRow)
        XCTAssertTrue(line.label.isSweeping)
        items.append(bash("b", "swift build"))
        items[1].isComplete = true
        items[1].tool?.status = .completed
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        XCTAssertEqual(line.label.text.string, "Running swift build")
        let layers = line.label.layer?.sublayers ?? []
        XCTAssertTrue(layers.contains { $0.animation(forKey: "transition") != nil }, "New words cross in")
        let rising = layers.compactMap { ($0.animation(forKey: "transition") as? CAAnimationGroup)?.animations }.joined()
        XCTAssertTrue(rising.contains { ($0 as? CABasicAnimation)?.keyPath == "transform.translation.y" })
        XCTAssertEqual(line.frame.height, AgentWorkLineRow.height, "Changing words never changes the line's height")
        // Prose ends the stretch: the line settles and nothing on it moves any more.
        items[2].isComplete = true
        items[2].tool?.status = .completed
        items.append(AgentChatItem(id: "say", kind: .assistant, text: "Done", isComplete: false))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        XCTAssertFalse(line.isLive)
        XCTAssertFalse(line.label.isSweeping, "A settled line doesn't sweep")
    }

    func testReduceMotionKeepsACrossfadeWithoutSweepOrRise() throws {
        AgentWorkLabel.prefersReducedMotion = { true }
        let (document, window) = mountedDocument()
        defer { window.close() }
        var items = [AgentChatItem(id: "u", kind: .user, text: "go"), read("a", status: .running)]
        let turn = AgentChatTurn(userItemID: "u", startedAt: Date())
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        let line = try XCTUnwrap(document.mountedRow("work:a") as? AgentWorkLineRow)
        XCTAssertFalse(line.label.isSweeping, "No band of light with Reduce Motion")
        items.append(bash("b", "swift build"))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        let groups = (line.label.layer?.sublayers ?? []).compactMap { $0.animation(forKey: "transition") as? CAAnimationGroup }
        XCTAssertFalse(groups.isEmpty, "The words still crossfade")
        XCTAssertFalse(groups.flatMap { $0.animations ?? [] }.contains { ($0 as? CABasicAnimation)?.keyPath == "transform.translation.y" },
                       "Without rising")
    }

    func testVoiceOverHearsTheActivityPolitelyAndCoalesced() throws {
        let announcer = AgentWorkAnnouncer.shared
        announcer.reset()
        announcer.enabled = { true }
        var posted: [String] = []
        announcer.post = { text, _ in posted.append(text) }
        let (document, window) = mountedDocument()
        defer { window.close() }
        var items = [AgentChatItem(id: "u", kind: .user, text: "go"), read("a", status: .running)]
        let turn = AgentChatTurn(userItemID: "u", startedAt: Date())
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 360)
        for (index, id) in ["b", "c", "d"].enumerated() {
            items[index + 1].isComplete = true
            items[index + 1].tool?.status = .completed
            items.append(read(id, status: .running))
            document.update(items, omittedCount: 0, turns: [turn])
            document.reflow(viewportWidth: 360)
        }
        XCTAssertEqual(posted, ["Reading a.swift"], "Steps in quick succession don't each interrupt")
        let line = try XCTUnwrap(document.mountedRow("work:a") as? AgentWorkLineRow)
        XCTAssertEqual(line.accessibilityRole(), .disclosureTriangle)
        XCTAssertEqual(line.accessibilityLabel(), "Reading d.swift, " + (line.label.timeText ?? ""))
        XCTAssertEqual(line.accessibilityValue() as? NSNumber, 0)
        XCTAssertTrue(line.accessibilityPerformPress())
        XCTAssertEqual(line.accessibilityValue() as? NSNumber, 1, "Opened with the standard press action")
        XCTAssertNotNil(document.frameForEntry("activity:d"))
    }

    func testSwitchingTheToolCallsStyleRebuildsTheTranscript() throws {
        let theme = AgentTheme(systemIsDark: false)
        let saved = AgentStyle.current
        defer { theme.setStyle(saved) }
        let document = AgentTranscriptDocument(frame: .zero)
        document.theme = theme
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"), read("a"), read("b"), AgentChatItem(id: "say", kind: .assistant, text: "Done")]
        document.update(items, omittedCount: 0)
        document.reflow(viewportWidth: 500)
        XCTAssertNotNil(document.frameForEntry("work:a"))
        var style = saved
        style.toolCalls = .expanded
        theme.setStyle(style)
        document.themeDidChange()
        XCTAssertNil(document.frameForEntry("work:a"))
        XCTAssertNotNil(document.frameForEntry("activity:a"))
        XCTAssertNotNil(document.frameForEntry("activity:b"))
    }
}
