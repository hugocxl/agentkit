import AgentCore
import AppKit
import XCTest
@testable import AgentUI

@MainActor
final class AgentTimelineTests: XCTestCase {
    private func read(_ id: String, status: AgentToolActivity.Status = .completed) -> AgentChatItem {
        AgentChatItem(id: id, kind: .tool, text: "Read", detail: "Contents", isComplete: status != .running,
                      tool: .init(name: "Read", category: .read, input: "{\"file_path\":\"/w/\(id).swift\"}", output: "Contents",
                                  status: status, filePaths: ["/w/\(id).swift"]))
    }

    func testAllRevealedRowsShareAssistantWidthWhenResizing() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Inspect"),
                     .init(id: "progress", kind: .assistant, text: "Checking"),
                     .init(id: "tool", kind: .tool, text: "Read file", detail: String(repeating: "output ", count: 200)),
                     .init(id: "answer", kind: .assistant, text: "Done"),
                     .init(id: "approval", kind: .approval, text: "Allow command?", isComplete: false)]
        let turn = AgentChatTurn(userItemID: "user", startedAt: .distantPast, completedAt: Date(), status: .idle)
        document.update(items, omittedCount: 0, turns: [turn])
        var states = document.rowStates
        states["work:tool"] = AgentTimelineRowState(expanded: true)
        states["activity:tool"] = AgentTimelineRowState(toolExpandedIDs: ["tool"])
        document.rowStates = states
        document.update(items, omittedCount: 0, turns: [turn])
        for viewport in [CGFloat(900), 360, 700] {
            document.reflow(viewportWidth: viewport)
            document.updateViewport(NSRect(x: 0, y: 0, width: viewport, height: 10_000), followingEnd: false)
            let user = try XCTUnwrap(document.frameForEntry("user"))
            let expected = AgentMessageRow.responseWidth(user.width)
            for id in ["progress", "approval", "answer", "work:tool"] {
                let frame = try XCTUnwrap(document.frameForEntry(id), id)
                // A pending request spans the lane, as the composer does; the rest share the answer's width.
                XCTAssertEqual(frame.width, id == "approval" ? user.width : expected, id)
                XCTAssertEqual(frame.minX, user.minX, id)
            }
            // An open line's steps sit in under it.
            let step = try XCTUnwrap(document.frameForEntry("activity:tool"))
            XCTAssertEqual(step.minX, user.minX + AgentWorkLineRow.stepIndent)
            XCTAssertEqual(step.width, expected - AgentWorkLineRow.stepIndent)
        }
    }

    func testOpenWorkUsesMainTimelineAndRetainsStateAcrossClosing() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        var items = [AgentChatItem(id: "user", kind: .user, text: "Review the project")]
        for index in 0..<400 { items.append(read("tool-\(index)")) }
        items.append(AgentChatItem(id: "answer", kind: .assistant, text: "Review complete."))
        let turn = AgentChatTurn(userItemID: "user", startedAt: .distantPast, completedAt: Date(), status: .idle)
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        XCTAssertEqual(document.entryCount, 3)
        let closedHeight = document.frame.height
        let line = try XCTUnwrap(document.subviews.compactMap { $0 as? AgentWorkLineRow }.first)
        XCTAssertTrue(line.accessibilityPerformPress())
        XCTAssertEqual(document.entryCount, 403)
        XCTAssertGreaterThan(document.frame.height, closedHeight + 4_000)
        XCTAssertNotNil(document.frameForEntry("activity:tool-399"))
        XCTAssertLessThan(document.mountedRowCount, 60, "The steps are virtualized like any rows")
        var states = document.rowStates
        states["activity:tool-399"] = AgentTimelineRowState(toolExpandedIDs: ["tool-399"])
        document.rowStates = states
        XCTAssertTrue(line.accessibilityPerformPress())
        XCTAssertEqual(document.entryCount, 3)
        XCTAssertNil(document.frameForEntry("activity:tool-399"))
        XCTAssertEqual(document.rowStates["activity:tool-399"]?.toolExpandedIDs, ["tool-399"])
        XCTAssertTrue(line.accessibilityPerformPress())
        XCTAssertEqual(document.entryCount, 403)
        document.update(items, omittedCount: 0, turns: [turn])
        XCTAssertEqual(document.entryCount, 403, "A server refresh keeps the line open")
    }

    func testStepsOfAnOpenLineKeepTheirHeightsAndTightSpacing() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Inspect"), read("first"), read("second"),
                     AgentChatItem(id: "answer", kind: .assistant, text: "Done")]
        document.update(items, omittedCount: 0)
        document.reflow(viewportWidth: 700)
        XCTAssertEqual(try XCTUnwrap(document.frameForEntry("work:first")).height, AgentWorkLineRow.height)
        XCTAssertNil(document.frameForEntry("activity:first"))
        var states = document.rowStates
        states["work:first"] = AgentTimelineRowState(expanded: true)
        document.rowStates = states
        document.update(items, omittedCount: 0)
        document.reflow(viewportWidth: 700)
        let first = try XCTUnwrap(document.frameForEntry("activity:first"))
        let second = try XCTUnwrap(document.frameForEntry("activity:second"))
        XCTAssertEqual(first.height, 26, "Steps are compact rows")
        XCTAssertEqual(second.height, 26)
        XCTAssertEqual(second.minY, first.maxY + 2)
    }

    func testProseStaysVisibleBetweenLinesOfWorkAndTheAnswerSaysHowLongTheTurnTook() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [
            AgentChatItem(id: "user", kind: .user, text: "Find the bug"),
            AgentChatItem(id: "progress", kind: .assistant, text: "Inspecting the source"),
            read("tool"),
            AgentChatItem(id: "answer", kind: .assistant, text: "The bug is fixed.")
        ]
        let turn = AgentChatTurn(userItemID: "user", startedAt: Date(timeIntervalSince1970: 100),
                                 completedAt: Date(timeIntervalSince1970: 165), status: .idle)
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        let line = try XCTUnwrap(document.subviews.first { $0 is AgentWorkLineRow } as? AgentWorkLineRow)
        XCTAssertEqual(line.label.text.string, "Read tool.swift")
        XCTAssertEqual(line.frame.height, AgentWorkLineRow.height)
        let answer = try XCTUnwrap(document.subviews.compactMap { $0 as? AgentMessageRow }.first { $0.assistantItem?.id == "answer" })
        XCTAssertTrue(answer.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue.hasPrefix("1m 5s · ") },
                      "The answer's footer says how long the turn took")
        for text in ["The bug is fixed.", "Inspecting the source"] {
            XCTAssertTrue(textViews(document).contains { $0.string == text && !$0.isHiddenOrHasHiddenAncestor }, text)
        }
        XCTAssertLessThan(try XCTUnwrap(document.frameForEntry("progress")).maxY, line.frame.minY, "In reading order")
    }

    func testPendingApprovalStandsOutsideTheLine() {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [
            AgentChatItem(id: "user", kind: .user, text: "Run a command"),
            read("before"),
            AgentChatItem(id: "approval", kind: .approval, text: "Allow command?", isComplete: false),
            read("after"),
        ]
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "user", startedAt: Date(), status: .waiting)])
        document.reflow(viewportWidth: 700)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 700), followingEnd: false)
        XCTAssertNotNil(document.frameForEntry("work:before"))
        XCTAssertNotNil(document.frameForEntry("work:after"), "Work after the card is a line of its own, below it")
        XCTAssertTrue(textViews(document).contains { $0.string == "Allow command?" && !$0.isHiddenOrHasHiddenAncestor })
        // Answered, the request leaves the transcript and the work on each side joins again.
        var answered = items
        answered[2].isComplete = true
        document.update(answered, omittedCount: 0, turns: [AgentChatTurn(userItemID: "user", startedAt: Date(), status: .working)])
        XCTAssertNotNil(document.frameForEntry("work:before"))
        XCTAssertNil(document.frameForEntry("work:after"))
    }
    func testPendingApprovalSurvivesVisibleTranscriptWindow() throws {
        let surface = AgentPaneView(frame: NSRect(x: 0, y: 0, width: 700, height: 700))
        let approval = AgentChatItem(id: "pending", kind: .approval, text: "Allow pending command?", isComplete: false)
        let later = (0..<250).map { AgentChatItem(id: "tool-\($0)", kind: .tool, text: "Read source \($0)") }
        surface.render(AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                        status: .waiting, items: [approval] + later))
        let document = try XCTUnwrap(surface.transcriptScroll.documentView as? AgentTranscriptDocument)
        let frame = try XCTUnwrap(document.frameForEntry(approval.id))
        document.updateViewport(NSRect(x: 0, y: frame.minY, width: 700, height: 600), followingEnd: false)
        XCTAssertTrue(textViews(surface).contains { $0.string == approval.text && !$0.isHiddenOrHasHiddenAncestor })
    }

    func testResolvedApprovalsDoNotBecomeConversationMessages() {
        let document = AgentTranscriptDocument(frame: .zero)
        document.update([
            AgentChatItem(id: "search", kind: .tool, text: "WebSearch"),
            AgentChatItem(id: "auto", kind: .approval, text: "Automatically approved", isComplete: true),
            AgentChatItem(id: "approved", kind: .approval, text: "Approved", isComplete: true),
            AgentChatItem(id: "pending", kind: .approval, text: "Allow this command?", isComplete: false),
            AgentChatItem(id: "answer", kind: .assistant, text: "The search result.")
        ], omittedCount: 0)
        document.reflow(viewportWidth: 700)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 700), followingEnd: false)
        XCTAssertNil(document.frameForEntry("auto"))
        XCTAssertNil(document.frameForEntry("approved"))
        XCTAssertNotNil(document.frameForEntry("pending"))
        XCTAssertTrue(textViews(document).contains { $0.string == "The search result." })
        XCTAssertFalse(textViews(document).contains { $0.string == "Automatically approved" || $0.string == "Approved" })
    }

    func testWorkingTimerFollowsTheTurnAndDisappearsOnCompletion() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Help"),
                     AgentChatItem(id: "reply", kind: .assistant, text: "Checking", isComplete: false)]
        var turn = AgentChatTurn(userItemID: "user", startedAt: Date().addingTimeInterval(-14))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        let working = try XCTUnwrap(document.frameForEntry("working:user"))
        let reply = try XCTUnwrap(document.frameForEntry("reply"))
        XCTAssertGreaterThan(working.minY, reply.maxY)
        let line = try XCTUnwrap(document.mountedRow("working:user") as? AgentWorkLineRow)
        XCTAssertEqual(line.label.text.string, "", "While the answer is written the line is only the time")
        XCTAssertEqual(line.label.timeText, "14s")
        turn.completedAt = Date()
        turn.status = .idle
        document.update(items, omittedCount: 0, turns: [turn])
        XCTAssertNil(document.frameForEntry("working:user"))
    }

    func testTheLiveLineStaysBelowMessagesSentDuringTheTurn() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Fix the strip"),
                     AgentChatItem(id: "tool", kind: .tool, text: "Bash"),
                     AgentChatItem(id: "steer", kind: .user, text: "in history too."),
                     AgentChatItem(id: "reply", kind: .assistant, text: "Checking", isComplete: false),
                     read("read", status: .running)]
        let turn = AgentChatTurn(userItemID: "user", startedAt: Date().addingTimeInterval(-33))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        let live = try XCTUnwrap(document.frameForEntry("work:read"))
        for id in ["work:tool", "steer", "reply"] {
            XCTAssertGreaterThan(live.minY, try XCTUnwrap(document.frameForEntry(id)).maxY, id)
        }
        XCTAssertTrue((document.mountedRow("work:read") as? AgentWorkLineRow)?.isLive == true)
        XCTAssertFalse((document.mountedRow("work:tool") as? AgentWorkLineRow)?.isLive ?? true, "Only the turn's end is live")
        XCTAssertNil(document.frameForEntry("working:user"))
    }

    func testTheLiveLineSaysWhatRunsAndTheTimeInWholeSeconds() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Build it"),
                     AgentChatItem(id: "bash", kind: .tool, text: "Bash", isComplete: false,
                                   tool: .init(name: "Bash", category: .command, input: #"{"command":"swift build"}"#, status: .running))]
        let turn = AgentChatTurn(userItemID: "user", startedAt: Date().addingTimeInterval(-48.7))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        let row = try XCTUnwrap(document.subviews.first { $0 is AgentWorkLineRow } as? AgentWorkLineRow)
        XCTAssertEqual(row.label.text.string, "Running swift build")
        XCTAssertEqual(row.label.timeText, "48s", "The stretch began with the turn: whole seconds since")
        XCTAssertTrue(row.label.shimmering)
        XCTAssertEqual(AgentTurnTime.seconds(185.9), "3m 05s")
        XCTAssertEqual(AgentTurnTime.seconds(3785), "1h 03m 05s")
    }

    func testAnOpenLineStaysOpenAsItSettlesAndAcrossVirtualization() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        var items = [AgentChatItem(id: "user", kind: .user, text: "Fix it"),
                     AgentChatItem(id: "tool", kind: .tool, text: "Bash", detail: "output", isComplete: false,
                                   tool: .init(name: "Bash", category: .command, input: "ls", output: "a\nb", status: .running))]
        var turn = AgentChatTurn(userItemID: "user", startedAt: Date(timeIntervalSince1970: 100))
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        let line = try XCTUnwrap(document.mountedRow("work:tool") as? AgentWorkLineRow)
        XCTAssertTrue(line.accessibilityPerformPress())
        XCTAssertNotNil(document.frameForEntry("activity:tool"))
        // Streamed updates and the turn's end keep it open.
        items[1].isComplete = true
        items[1].tool?.status = .completed
        document.update(items, omittedCount: 0, turns: [turn])
        XCTAssertNotNil(document.frameForEntry("activity:tool"))
        turn.completedAt = Date(timeIntervalSince1970: 160)
        turn.status = .idle
        document.update(items + [AgentChatItem(id: "answer", kind: .assistant, text: "Done.")], omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        XCTAssertNotNil(document.frameForEntry("activity:tool"), "The open line stays open as it settles")
        XCTAssertTrue(document.mountedRow("work:tool") === line)
        XCTAssertTrue(line.expanded)
        // Scrolled far away and back, the row is rebuilt from its saved state.
        let saved = document.rowStates["work:tool"]
        XCTAssertEqual(saved?.expanded, true)
    }

    /// Each TodoWrite added a full card and a raw row; a list updated nine times showed nine cards.
    func testATurnShowsItsNewestTodoCardAndEarlierUpdatesAsSteps() {
        let document = AgentTranscriptDocument(frame: .zero)
        func todo(_ n: Int) -> [AgentChatItem] {
            [AgentChatItem(id: "toolu_\(n)", kind: .tool, text: "TodoWrite", tool: .init(name: "TodoWrite", status: .completed)),
             AgentChatItem(id: "todo_list:toolu_\(n)", kind: .tool, text: "Updated plan",
                           detail: #"{"steps":[{"id":"a","text":"Step","status":"running"}]}"#, workContext: .init(itemType: "todo_list"))]
        }
        let items = [AgentChatItem(id: "u", kind: .user, text: "Plan it")] + todo(1) + todo(2) + todo(3)
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "u", startedAt: Date())])
        document.reflow(viewportWidth: 700)
        XCTAssertTrue(document.mountedRow("activity:todo_list:toolu_3") is AgentCardRow, "The newest list is a card")
        XCTAssertTrue(document.mountedRow("work:todo_list:toolu_1") is AgentWorkLineRow, "Earlier updates are steps of a line")
        for n in 1...2 { XCTAssertNil(document.entryID(showing: "todo_list:toolu_\(n)")) }
        for n in 1...3 { XCTAssertNil(document.frameForEntry("activity:toolu_\(n)"), "The raw TodoWrite row is hidden") }
    }

    func testANewestProposedPlanStaysVisibleBesideItsWork() {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "u", kind: .user, text: "Plan"),
                     AgentChatItem(id: "read", kind: .tool, text: "Read", tool: .init(name: "Read", category: .read, status: .completed)),
                     AgentChatItem(id: "proposed_plan:p", kind: .tool, text: "Proposed plan", detail: "1. Do it",
                                   workContext: .init(itemType: "proposed_plan")),
                     AgentChatItem(id: "a", kind: .assistant, text: "Here is the plan.")]
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "u", startedAt: Date(timeIntervalSince1970: 1),
                                                                     completedAt: Date(timeIntervalSince1970: 9), status: .idle)])
        document.reflow(viewportWidth: 700)
        XCTAssertNotNil(document.frameForEntry("work:read"))
        XCTAssertNil(document.frameForEntry("activity:read"), "Other work folds")
        XCTAssertNotNil(document.frameForEntry("activity:proposed_plan:p"), "The plan stays visible")
    }

    func testDroppedItemsAreNamedHonestlyWithoutALoadButton() {
        let document = AgentTranscriptDocument(frame: .zero)
        document.update([AgentChatItem(id: "u", kind: .user, text: "Hi")], omittedCount: 3)
        document.reflow(viewportWidth: 700)
        let labels = document.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
        XCTAssertTrue(labels.contains("3 earlier items aren't shown, to keep this conversation within its size limit"), "\(labels)")
        XCTAssertFalse(labels.contains { $0.contains("saved") })
        XCTAssertFalse(document.subviews.contains { ($0 as? NSButton)?.title == "Show earlier messages" && !$0.isHidden },
                       "Nothing can load them, so no button offers to")
    }

    func testEarlierItemsLoadAsTheReaderNearsThemWithoutAButton() async throws {
        let document = AgentTranscriptDocument(frame: .zero)
        var requests = 0
        document.onEarlier = { requests += 1 }
        let items = (0..<60).map { AgentChatItem(id: "m\($0)", kind: .assistant, text: "Message \($0)") }
        document.update(items, omittedCount: 100)
        // The conversation opens at its end, far below the start: nothing loads.
        document.updateViewport(NSRect(x: 0, y: 1_000_000, width: 700, height: 400), followingEnd: true)
        await Task.yield()
        XCTAssertEqual(requests, 0)
        let labels = document.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue)
        XCTAssertEqual(labels, ["Loading earlier messages…"])
        XCTAssertFalse(document.subviews.contains { $0 is NSButton && !$0.isHidden }, "Nothing to press")

        // Within two viewports of the start, the next page loads, once.
        document.updateViewport(NSRect(x: 0, y: 500, width: 700, height: 400), followingEnd: false)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 400), followingEnd: false)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(requests, 1, "A request in flight isn't repeated on every scroll")
        // Once the page lands, the next one loads as the reader keeps going.
        let page = (0..<20).map { AgentChatItem(id: "p\($0)", kind: .assistant, text: "Earlier \($0)") }
        document.update(page + items, omittedCount: 80)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 400), followingEnd: false)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(requests, 2)
        // At the start of the conversation, nothing more loads and nothing is noted.
        document.update(page + items, omittedCount: 0)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 400), followingEnd: false)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(requests, 2)
        XCTAssertTrue(document.subviews.compactMap { $0 as? NSTextField }.allSatisfy(\.isHidden))
    }

    func testWorkingLineNamesRetriesAndRateLimits() {
        let soon = Calendar.current.date(bySettingHour: 14, minute: 0, second: 0, of: Date()) ?? Date()
        XCTAssertEqual(AgentWorkLineRow.describe(.init(kind: .retrying, attempt: 2, message: "Overloaded")),
                       "Retrying (attempt 2)… · Overloaded")
        XCTAssertEqual(AgentWorkLineRow.describe(.init(kind: .retrying, attempt: 2, message: "Overloaded", maxAttempts: 10)),
                       "Retrying (2 of 10)… · Overloaded", "The provider's attempt budget shows as progress")
        XCTAssertEqual(AgentWorkLineRow.describe(.init(kind: .retrying)), "Retrying…")
        XCTAssertTrue(AgentWorkLineRow.describe(.init(kind: .rateLimited, resumesAt: soon))?.hasPrefix("Rate limited · resumes at ") == true)
        XCTAssertEqual(AgentWorkLineRow.describe(.init(kind: .rateLimitWarning, message: "98% of the usage limit used")),
                       "98% of the usage limit used")
        let warning = try? XCTUnwrap(AgentWorkLineRow.describe(.init(kind: .rateLimitWarning, resumesAt: soon, message: "98% of the usage limit used")))
        XCTAssertTrue(warning?.hasPrefix("Resets at ") == true, "The reset time leads, so a narrow column truncates the sentence, not the time")
        XCTAssertTrue(warning?.hasSuffix(" · 98% of the usage limit used") == true)
        XCTAssertNil(AgentWorkLineRow.describe(nil))
        XCTAssertNil(AgentWorkLineRow.describe(.init(kind: .init(rawValue: "future"))))
    }

    func testSecondTickerRunsOnlyWhileSomethingSubscribes() {
        let ticker = AgentSecondTicker()
        let owner = NSObject()
        XCTAssertFalse(ticker.isRunning)
        ticker.subscribe(owner) {}
        XCTAssertTrue(ticker.isRunning)
        ticker.unsubscribe(owner)
        XCTAssertFalse(ticker.isRunning)
    }

    func testOnlyTheNewestRunningTurnShowsATimer() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "old", kind: .user, text: "First"),
                     AgentChatItem(id: "new", kind: .user, text: "Second")]
        document.update(items, omittedCount: 0, turns: [AgentChatTurn(userItemID: "old", startedAt: Date()),
                                                         AgentChatTurn(userItemID: "new", startedAt: Date())])
        document.reflow(viewportWidth: 700)
        XCTAssertNil(document.frameForEntry("working:old"))
        XCTAssertNotNil(document.frameForEntry("working:new"))
    }

    func testCopyActionWaitsForTurnCompletionAfterProgressMessageEnds() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let items = [AgentChatItem(id: "user", kind: .user, text: "Review this"),
                     AgentChatItem(id: "progress", kind: .assistant, text: "Checking the files.", isComplete: true),
                     AgentChatItem(id: "tool", kind: .tool, text: "Read file")]
        var turn = AgentChatTurn(userItemID: "user", startedAt: Date())
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 700), followingEnd: false)
        let progress = try XCTUnwrap(document.subviews.compactMap { $0 as? AgentMessageRow }.first {
            $0.subviews.compactMap { $0 as? PillButton }.contains { $0.toolTip == "Copy response as Markdown" }
        })
        let copy = try XCTUnwrap(progress.subviews.compactMap { $0 as? PillButton }.first {
            $0.toolTip == "Copy response as Markdown"
        })
        XCTAssertTrue(copy.isHidden)
        turn.completedAt = Date()
        turn.status = .idle
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 700)
        document.updateViewport(NSRect(x: 0, y: 0, width: 700, height: 700), followingEnd: false)
        XCTAssertFalse(copy.isHidden)
    }

    func testCollapsedUserMessageRetainsFullMarkdownAndCopySource() throws {
        let row = AgentMessageRow(frame: .zero)
        let text = String(repeating: "A paragraph with **emphasis**. ", count: 80)
        row.update([AgentChatItem(id: "user", kind: .user, text: text)])
        row.frame = NSRect(x: 0, y: 0, width: 700, height: row.preferredHeight(for: 700))
        row.layoutRow(width: 700)
        let response = try XCTUnwrap(row.subviews.compactMap { $0 as? AgentResponseView }.first)
        let body = try XCTUnwrap(response.subviews.flatMap(\.subviews).compactMap { $0 as? AgentRichTextView }.first)
        XCTAssertEqual(body.string.components(separatedBy: "emphasis").count - 1, 80)
        XCTAssertLessThanOrEqual(response.frame.height, 176)
        XCTAssertNotNil(response.layer?.mask, "Collapsed text fades without truncating Markdown")
        let expand = try XCTUnwrap(row.subviews.compactMap { $0 as? PillButton }.first { $0.title == "Show full message" })
        XCTAssertGreaterThanOrEqual(expand.frame.minY, response.frame.maxY,
                                    "The fold button sits below the faded text, never over its last line")
        XCTAssertLessThanOrEqual(expand.frame.maxY, row.frame.height - 28 + 1, "and inside the bubble")
        expand.onPress?()
        let expandedHeight = row.preferredHeight(for: 700)
        XCTAssertGreaterThan(expandedHeight, row.frame.height)
    }

    func testFinishedTurnDurationsLeaveOutZeroParts() {
        XCTAssertEqual(AgentTurnTime.duration(42), "42s")
        XCTAssertEqual(AgentTurnTime.duration(60), "1m")
        XCTAssertEqual(AgentTurnTime.duration(65), "1m 5s")
        XCTAssertEqual(AgentTurnTime.duration(3600), "1h")
        XCTAssertEqual(AgentTurnTime.duration(3600 + 180 + 20), "1h 3m")
    }

    func testAnswerActionsShowAndKeyboardFocusRevealsMessageActions() throws {
        _ = NSApplication.shared
        let answer = AgentMessageRow(frame: NSRect(x: 0, y: 0, width: 600, height: 150))
        answer.update([AgentChatItem(id: "reply", kind: .assistant, text: "Finished.")])
        let answerCopy = try XCTUnwrap(answer.subviews.compactMap { $0 as? PillButton }.first { $0.toolTip == "Copy response as Markdown" })
        XCTAssertEqual(answerCopy.alphaValue, 1, "An answer's footer shows without hover")
        let row = AgentMessageRow(frame: NSRect(x: 0, y: 0, width: 600, height: 150))
        row.update([AgentChatItem(id: "request", kind: .user, text: "Please finish.")])
        _ = row.preferredHeight(for: 600)
        row.layoutRow(width: 600)
        let copy = try XCTUnwrap(row.subviews.compactMap { $0 as? PillButton }.first { $0.toolTip == "Copy message" })
        let window = NSWindow(contentRect: row.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = row
        defer { window.contentView = nil; window.orderOut(nil) }
        XCTAssertEqual(copy.alphaValue, 0)
        XCTAssertTrue(window.makeFirstResponder(copy))
        XCTAssertEqual(copy.alphaValue, 1)
        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertEqual(copy.alphaValue, 0)
    }

    private func textViews(_ view: NSView) -> [NSTextView] {
        (view as? NSTextView).map { [$0] } ?? view.subviews.flatMap(textViews)
    }
}
