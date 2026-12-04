import AgentCore
import AppKit
import SwiftUI
import XCTest
@testable import AgentUI

/// The conversation in an inspector-narrow column: what shows must fit, in order, without
/// overlapping or truncating what the reader needs. No assertion depends on exact font
/// metrics; each checks containment, order or room.
@MainActor
final class AgentNarrowLayoutTests: XCTestCase {
    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }

    private func surface(width: CGFloat = 300, height: CGFloat = 700) -> AgentPaneView {
        let surface = AgentPaneView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        surface.model.addItem(withTitle: "Claude Sonnet 5.5")
        surface.layoutSubtreeIfNeeded()
        return surface
    }

    /// The composer card, in the pane's coordinates.
    private func composerFrame(_ surface: AgentPaneView) throws -> NSRect {
        try XCTUnwrap(surface.composerScroll.superview).frame
    }

    func testSuggestionsFloatClearOfTheComposerAndShowOnlyWholeRows() throws {
        for (width, height) in [(CGFloat(300), CGFloat(700)), (300, 260), (760, 700)] {
            let surface = surface(width: width, height: height)
            surface.render(AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                             items: [AgentChatItem(id: "u", kind: .user, text: "Hi")]))
            let items = (0..<20).map { AgentComposerSuggestion(id: "s\($0)", title: "/command\($0)", subtitle: "Does thing \($0)", kind: .providerCommand) }
            surface.suggestions.update(items, theme: surface.theme)
            surface.suggestions.isHidden = false
            surface.needsLayout = true
            surface.layoutSubtreeIfNeeded()
            let popover = surface.suggestions.frame
            let composer = try composerFrame(surface)
            XCTAssertLessThanOrEqual(popover.maxY, composer.minY, "The popover never runs under the composer at \(width)×\(height)")
            XCTAssertGreaterThanOrEqual(popover.minY, 0, "It stays inside the pane")
            let rows = (popover.height - AgentComposerSuggestionsView.padding * 2) / 26
            XCTAssertEqual(rows, rows.rounded(), accuracy: 0.01, "Whole rows only at \(width)×\(height)")
            XCTAssertGreaterThanOrEqual(rows, 1)
            if width < AgentTranscriptDocument.narrowWidth {
                XCTAssertEqual(popover.width, composer.width, accuracy: 0.5, "A narrow column's popover spans the composer")
            }
            let index = try XCTUnwrap(surface.subviews.firstIndex(of: surface.suggestions))
            let card = try XCTUnwrap(surface.subviews.firstIndex { $0 === surface.composerScroll.superview })
            let panels = try XCTUnwrap(surface.subviews.firstIndex(of: surface.panelScroll))
            XCTAssertGreaterThan(index, max(card, panels), "The popover floats over the composer and its panels")
        }
    }

    func testQueuedPromptTextGetsTheRoomAndActionsFoldAtNarrowWidths() throws {
        let failed = AgentQueuedPrompt(prompt: .init(text: "Short one that still wants to be read", model: nil, effort: nil, provider: .claude, planMode: false),
                                       state: .failed, error: "Couldn't deliver")
        let narrow = AgentQueueView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
        narrow.update([failed], paused: false, enabled: true)
        narrow.layoutSubtreeIfNeeded()
        let text = try XCTUnwrap(descendants(narrow).compactMap { $0 as? NSTextField }.first { $0.stringValue == failed.text })
        XCTAssertGreaterThanOrEqual(text.frame.width, 150, "The prompt keeps a readable width")
        let visibleButtons = descendants(narrow).compactMap { $0 as? AgentIconButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
        XCTAssertEqual(visibleButtons.map { $0.accessibilityLabel() }, ["Queued prompt actions"], "One More button holds the actions")
        XCTAssertFalse(descendants(narrow).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Needs review" && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertTrue(descendants(narrow).contains { $0.accessibilityLabel() == "Needs review" && !$0.isHiddenOrHasHiddenAncestor },
                      "The state stays, as a mark")
        let more = try XCTUnwrap(visibleButtons.first)
        XCTAssertGreaterThanOrEqual(more.frame.minX, text.frame.maxX, "More follows the text")

        let wide = AgentQueueView(frame: NSRect(x: 0, y: 0, width: 900, height: 60))
        wide.update([failed], paused: false, enabled: true)
        wide.layoutSubtreeIfNeeded()
        XCTAssertTrue(descendants(wide).compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Needs review" && !$0.isHiddenOrHasHiddenAncestor })
        XCTAssertFalse(descendants(wide).compactMap { $0 as? AgentIconButton }.contains { $0.accessibilityLabel() == "Queued prompt actions" && !$0.isHiddenOrHasHiddenAncestor })
    }

    func testControlRowKeepsTheModelNameAtInspectorWidths() throws {
        let surface = surface(width: 300)
        surface.plan.isHidden = false
        surface.plan.active = false
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.plan.compact, "Off, the plan chip shows only its icon in a narrow composer")
        XCTAssertEqual(surface.plan.frame.width, surface.plan.frame.height, accuracy: 0.5)
        XCTAssertLessThanOrEqual(surface.plan.frame.maxX, surface.modelPicker.frame.minX)
        XCTAssertLessThanOrEqual(surface.modelPicker.frame.maxX, surface.microphone.frame.minX)
        XCTAssertGreaterThan(surface.modelPicker.frame.width, 100, "The picker gets the room the chip gave up")
        surface.plan.active = true
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(surface.plan.frame.width, surface.plan.frame.height, "On, the chip keeps its word")
        let wide = self.surface(width: 760)
        wide.plan.isHidden = false
        wide.needsLayout = true
        wide.layoutSubtreeIfNeeded()
        XCTAssertFalse(wide.plan.compact)
    }

    func testWaitingLineHidesWhileTheRequestIsInView() {
        let surface = surface(width: 300)
        let approval = AgentChatItem(id: "ap", kind: .approval, text: "Run `make`?", isComplete: false,
                                     interaction: .init(decisions: [.init(id: "a", kind: .allowOnce, label: "Allow once")]))
        let snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, status: .waiting,
                                         items: [AgentChatItem(id: "u", kind: .user, text: "go"), approval])
        surface.render(snapshot)
        surface.setActivity(status: .waiting, submitting: false)
        surface.layoutSubtreeIfNeeded()
        let labels = descendants(surface).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        XCTAssertFalse(labels.contains("Waiting for approval"), "The card on screen already asks")
        let form = AgentChatItem(id: "q", kind: .approval, text: "Questions", isComplete: false,
                                 questionnaire: .init(questions: [.init(id: "a", title: "Which?", options: [.init(label: "One")])]))
        surface.render(AgentChatSnapshot(session: snapshot.session, project: snapshot.project, provider: .claude, status: .waiting,
                                         items: [AgentChatItem(id: "u", kind: .user, text: "go"), form]))
        surface.setActivity(status: .waiting, submitting: false)
        surface.layoutSubtreeIfNeeded()
        let after = descendants(surface).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
        XCTAssertFalse(after.contains("Waiting for your answers"), "The docked form is right there")
    }

    func testAFailedTurnShowsItsErrorWithoutOpeningTheFold() throws {
        let document = AgentTranscriptDocument(frame: .zero)
        let start = Date(timeIntervalSince1970: 0)
        var read = AgentToolActivity(name: "Read", category: .read, input: "{}", output: "x", status: .completed)
        read.startedAt = start; read.completedAt = start.addingTimeInterval(1)
        let items = [AgentChatItem(id: "u", kind: .user, text: "go"),
                     AgentChatItem(id: "t", kind: .tool, text: "Read", isComplete: true, tool: read),
                     AgentChatItem(id: "n", kind: .notice, text: "The provider returned a 500.")]
        let turn = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(5), status: .idle, outcome: .failed)
        document.update(items, omittedCount: 0, turns: [turn])
        document.reflow(viewportWidth: 300)
        XCTAssertNotNil(document.frameForEntry("work:t"), "The work is one line")
        XCTAssertNotNil(document.frameForEntry("n"), "The error stays below it, without opening it")
        let done = AgentChatTurn(userItemID: "u", startedAt: start, completedAt: start.addingTimeInterval(5), status: .idle, outcome: .completed)
        document.update(items, omittedCount: 0, turns: [done])
        document.reflow(viewportWidth: 300)
        XCTAssertNotNil(document.frameForEntry("n"), "A notice stands on its own whatever the outcome")
    }

    func testWorkSummaryFitsItsRowWithoutAnEllipsis() throws {
        func tool(_ category: AgentToolActivity.Category, _ id: String) -> AgentChatItem {
            AgentChatItem(id: id, kind: .tool, text: id, isComplete: true,
                          tool: AgentToolActivity(name: id, category: category, input: "{}", output: "ok", status: .completed, filePaths: ["/a/\(id)"]))
        }
        let row = AgentWorkLineRow(frame: .zero)
        let start = Date(timeIntervalSince1970: 0)
        row.configure(phase: .settled, turn: nil, note: nil, start: start, end: start.addingTimeInterval(95))
        row.update([tool(.read, "r"), tool(.search, "s"), tool(.command, "c"), tool(.web, "w"), tool(.edit, "e")])
        for width: CGFloat in [220, 268, 600] {
            row.frame = NSRect(x: 0, y: 0, width: width, height: 28)
            row.layoutRow(width: width)
            let shown = row.label.text.string
            XCTAssertFalse(shown.hasSuffix("…"), shown)
            XCTAssertLessThanOrEqual(ceil(row.label.text.size().width), width - AgentWorkLineRow.textInset - AgentWorkLabel.chevronRoom,
                                     "The summary's chosen form fits \(width): \(shown)")
        }
        XCTAssertEqual(row.spokenText, "Edited 1 file, ran 1 command and 3 more · 1m 35s",
                       "VoiceOver and the tooltip hear the fullest form")
    }

    func testSubagentTitleKeepsItsWidthBeforeItsActivity() throws {
        let row = AgentSubagentRow()
        row.frame = NSRect(x: 0, y: 0, width: 288, height: 32)
        row.show(AgentSubagent(id: "a", toolUseID: "t", description: "Audit the fixtures for flakiness", agentType: "general-purpose", background: true,
                               activity: "Reading Tests/AgentUITests/AgentPaneTests.swift",
                               startedAt: Date().addingTimeInterval(-3700)))
        row.layoutSubtreeIfNeeded()
        let labels = descendants(row).compactMap { $0 as? NSTextField }
        let title = try XCTUnwrap(labels.first { $0.stringValue == "Audit the fixtures for flakiness" })
        let stats = try XCTUnwrap(labels.first { $0.stringValue.contains("h") && $0.stringValue.contains("m") && !$0.isHidden })
        XCTAssertGreaterThanOrEqual(title.frame.width, 140, "The task names the row")
        XCTAssertFalse(stats.stringValue.contains("Background"), "Narrow stats keep the time alone")
        XCTAssertLessThanOrEqual(title.frame.maxX, stats.frame.minX)
        for label in labels where !label.isHidden && label.frame.width > 0 {
            XCTAssertLessThanOrEqual(label.frame.maxX, row.bounds.width, label.stringValue)
        }
    }

    func testAttachmentChipsLeaveTheNextOnesStartInView() {
        let strip: CGFloat = 240
        let width = AgentAttachmentStrip.chipWidth(in: strip, count: 3)
        XCTAssertLessThan(width + AgentAttachmentStrip.chipGap, strip, "The second chip starts inside the strip")
        XCTAssertGreaterThanOrEqual(strip - width - AgentAttachmentStrip.chipGap, AgentAttachmentStrip.peek - 0.5)
        XCTAssertGreaterThanOrEqual(width, AgentAttachmentStrip.minimumChipWidth)
        XCTAssertEqual(AgentAttachmentStrip.chipWidth(in: strip, count: 1), AgentAttachmentStrip.chipWidth, "One chip keeps its full width")
        XCTAssertEqual(AgentAttachmentStrip.chipWidth(in: 700, count: 3), AgentAttachmentStrip.chipWidth, "Wide strips keep full chips")
    }

    func testNoticeMovesALongRecoveryBelowAReadableMessage() throws {
        let surface = surface(width: 300)
        surface.render(AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                         items: [AgentChatItem(id: "u", kind: .user, text: "Hi")]))
        surface.noticeMessage = "The conversation is too long for this model."
        surface.setRecovery("Compact and Retry")
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(surface.feedback.frame.width, 170, "The message keeps a readable width")
        XCTAssertGreaterThanOrEqual(surface.recover.frame.minY, surface.feedback.frame.maxY - 1, "The button sits below the text")
        XCTAssertLessThanOrEqual(surface.recover.frame.maxX, try XCTUnwrap(surface.recover.superview).bounds.width)
    }

    func testDraftCapEndsOnAWholeLine() {
        let bottoms = (1...40).map { CGFloat($0) * 17 }
        let height = AgentPaneView.editorHeight(used: 680, paneHeight: 700, questionsShown: false, lineBottoms: bottoms)
        XCTAssertLessThanOrEqual(height, 164)
        XCTAssertTrue(bottoms.contains { $0 + 12 == height })
        XCTAssertEqual(AgentPaneView.editorHeight(used: 30, paneHeight: 700, questionsShown: false, lineBottoms: [17, 34]), 44, "Short drafts keep their height")
        XCTAssertLessThanOrEqual(AgentPaneView.editorHeight(used: 680, paneHeight: 300, questionsShown: false, lineBottoms: bottoms), 90,
                                 "A short pane caps the draft lower")
    }

    func testFindBarLeavesTheFirstMessageInView() throws {
        let surface = surface(width: 300)
        let items = (0..<12).map { AgentChatItem(id: "m\($0)", kind: $0.isMultiple(of: 2) ? .user : .assistant, text: "Message \($0) with some text to read") }
        surface.render(AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: items))
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.performFind(.open))
        surface.layoutSubtreeIfNeeded()
        let first = try XCTUnwrap(surface.transcript.frameForEntry("m0"))
        XCTAssertGreaterThanOrEqual(first.minY, AgentConversationFindBar.height, "The first message starts below the bar")
        XCTAssertTrue(surface.performFind(.close))
        surface.layoutSubtreeIfNeeded()
        XCTAssertLessThan(try XCTUnwrap(surface.transcript.frameForEntry("m0")).minY, AgentConversationFindBar.height, "Closed, the room goes")
    }

    func testStoppingShowsOnTheButtonAndTheWorkingLine() {
        let stop = AgentRoundButton(kind: .stop)
        stop.frame = NSRect(x: 0, y: 0, width: 32, height: 32)
        var reported: [Bool] = []
        stop.onStoppingChange = { reported.append($0) }
        stop.stopping = true
        XCTAssertTrue(stop.subviews.contains { $0 is NSProgressIndicator && !$0.isHidden }, "A spinner takes the square's place")
        XCTAssertEqual(stop.accessibilityLabel(), "Stopping")
        stop.stopping = false
        XCTAssertFalse(stop.subviews.contains { $0 is NSProgressIndicator && !$0.isHidden })
        XCTAssertEqual(reported, [true, false])
    }

    func testNoAccentColorDrawsAnEmptySwatchNotAFilledOne() throws {
        let host = NSHostingView(rootView: AgentNoColorSwatch())
        host.frame = NSRect(x: 0, y: 0, width: 44, height: 22)
        host.appearance = NSAppearance(named: .aqua)
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let inside = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 8 * 2, y: rep.pixelsHigh / 2))
        XCTAssertLessThan(inside.alphaComponent, 0.1, "The well is empty beside its outline and slash")
    }

    func testEachEditedFileGetsItsOwnHeaderRowWithItsPathShortenedInTheMiddle() throws {
        let headers = AgentApprovalFileHeaders(frame: NSRect(x: 0, y: 0, width: 260, height: 100))
        let long = "/Users/hugo/repos/agentkit/Sources/AgentUI/"
        headers.update(files: [.init(path: long + "AgentApprovalCard.swift", additions: 2, deletions: 1),
                               .init(path: long + "AgentPaneView.swift", additions: 4, deletions: 0)], partial: false, theme: AgentTheme.shared)
        headers.frame.size.height = headers.height(for: 260)
        headers.layoutSubtreeIfNeeded()
        let labels = descendants(headers).compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
        let paths = labels.filter { $0.stringValue.hasPrefix("/Users") }
        XCTAssertEqual(paths.count, 2)
        XCTAssertEqual(paths.first?.lineBreakMode, .byTruncatingMiddle)
        XCTAssertGreaterThanOrEqual(paths[1].frame.minY - paths[0].frame.maxY, 4, "Rows are set apart")
        for label in labels { XCTAssertLessThanOrEqual(label.frame.maxX, 260.5) }
        let stats = labels.filter { !$0.stringValue.hasPrefix("/Users") && !$0.stringValue.isEmpty }
        for (path, stat) in zip(paths, stats) { XCTAssertLessThanOrEqual(path.frame.maxX, stat.frame.minX, "A path never runs under its counts") }
    }

    func testADiffLineRunningPastTheEdgeFadesIt() throws {
        let details = AgentApprovalDetailsView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        var presentation = AgentApprovalPresentation()
        let diff = "--- a/A.swift\n+++ b/A.swift\n@@ -1,1 +1,1 @@\n-let a = 1\n+let title = \"" + String(repeating: "very long ", count: 12) + "\"\n"
        presentation.fileChanges = [.init(path: "A.swift", diff: diff, kind: "update")]
        details.update(presentation, theme: AgentTheme.shared)
        details.frame.size.height = details.height(for: 260)
        details.layoutSubtreeIfNeeded()
        let fade = try XCTUnwrap(descendants(details).compactMap { $0 as? AgentHorizontalFadeView }.first)
        XCTAssertTrue(fade.fades, "A cut line reads as one that scrolls")
    }

    func testTheRateLimitLineKeepsTheResetAndRemainingTimeInView() throws {
        let row = AgentWorkLineRow(frame: .zero)
        row.configure(phase: .pending(thinking: false), turn: AgentChatTurn(userItemID: "u", startedAt: Date()),
                      note: "Rate limited · resumes at 20:18", start: nil, end: nil)
        row.update([])
        let height = row.preferredHeight(for: 240)
        row.frame = NSRect(x: 0, y: 0, width: 240, height: height)
        row.layoutRow(width: 240)
        XCTAssertTrue(row.label.text.string.contains("20:18"))
        XCTAssertTrue(row.label.wraps)
        XCTAssertGreaterThan(height, 28, "It wraps to a second line instead of ending in an ellipsis")
        let plain = AgentWorkLineRow(frame: .zero)
        plain.configure(phase: .pending(thinking: true), turn: AgentChatTurn(userItemID: "u", startedAt: Date()), note: nil, start: nil, end: nil)
        XCTAssertEqual(plain.preferredHeight(for: 240), 28, "A plain line stays one line")
    }
}
