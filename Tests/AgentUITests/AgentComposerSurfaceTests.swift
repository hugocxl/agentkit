import AgentCore
import AppKit
@testable import AgentCore
import XCTest
@testable import AgentUI

@MainActor
final class AgentComposerSurfaceTests: XCTestCase {
    func testEmptyComposerCentersAndPlanChipFitsWithoutOverlappingControls() throws {
        for width in [CGFloat(360), 680, 1000] {
            let view = surface(width: width)
            let card = view.composerScroll.superview
            // The greeting above and the composer are centered together.
            XCTAssertEqual(card?.frame.midY ?? 0, view.bounds.midY + 40, accuracy: 1)
            view.plan.isHidden = false
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            if let output = ProcessInfo.processInfo.environment["TAB_SNAPSHOT_DIR"] {
                let window = NSWindow(contentRect: view.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = view
                view.composer.planning = true
                view.theme = AgentTheme(systemIsDark: true)
                view.themeDidChange()
                view.layoutSubtreeIfNeeded()
                let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try FileManager.default.createDirectory(atPath: output, withIntermediateDirectories: true)
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: output + "/empty-plan-\(Int(width)).png"))
                window.close()
            }
            for other in [view.attach, view.modelPicker, view.send, view.stop] {
                XCTAssertFalse(view.plan.frame.intersects(other.frame))
            }
        }
    }

    func testComposerElevationPreservesDarkModeAndBrightensLightMode() {
        for dark in [false, true] {
            let scheme = ColorScheme(background: RGBColor(dark ? 0x102030 : 0xF0E0D0),
                                     foreground: RGBColor(dark ? 0xD0E0F0 : 0x203040))
            let theme = AgentTheme(catalog: ThemeCatalog(entries: [ThemeEntry(name: "Fixture", scheme: scheme)]),
                                 darkTheme: "Fixture", lightTheme: "Fixture", systemIsDark: dark)
            if dark { XCTAssertEqual(theme.agentComposer, theme.floating) }
            else { XCTAssertGreaterThan(RGBColor(theme.agentComposer).red, RGBColor(theme.card).red) }
        }
    }

    private func surface(width: CGFloat = 680) -> AgentPaneView {
        let surface = AgentPaneView(frame: NSRect(x: 0, y: 0, width: width, height: 700))
        surface.model.addItem(withTitle: "A custom model with a very long name")
        surface.effort.addItem(withTitle: "Extra high")
        surface.layoutSubtreeIfNeeded()
        return surface
    }

    func testModelAndEffortShareOneSelectorOnTheControlRow() {
        for width in [CGFloat(360), 560, 680, 1000] {
            let surface = surface(width: width)
            surface.plan.isHidden = false
            surface.needsLayout = true
            surface.layoutSubtreeIfNeeded()
            let picker = surface.modelPicker
            XCTAssertFalse(picker.isHiddenOrHasHiddenAncestor)
            XCTAssertTrue(surface.model.isHidden && surface.effort.isHidden, "The pop-ups only hold the menus")
            XCTAssertTrue(picker.labelText.contains("A custom model") && picker.labelText.contains("Extra high"))
            XCTAssertGreaterThanOrEqual(picker.frame.width, 70, "at \(width)pt")
            XCTAssertTrue(picker.superview?.bounds.contains(picker.frame) == true)
            for other in [surface.send, surface.attach, surface.plan] {
                XCTAssertFalse(picker.frame.intersects(other.frame), "Picker overlaps a control at \(width)pt")
            }
            // One row: every control shares the attach button's line.
            for control in [picker, surface.send, surface.plan] as [NSView] {
                XCTAssertEqual(control.frame.midY, surface.attach.frame.midY, accuracy: 1)
            }
        }
    }

    func testImmediateSubmissionActivityContinuesThroughToolsAndStreamingThenHidesAtIdle() throws {
        let surface = surface()
        surface.setActivity(status: .idle, submitting: true)
        XCTAssertTrue(surface.send.isHidden, "An empty draft offers Stop, not Send")
        XCTAssertFalse(surface.stop.isHidden)
        XCTAssertFalse(visibleLabels(surface).contains("Sending…"), "A send must not flash a card over the composer")
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                         status: .working, items: [AgentChatItem(id: "tool", kind: .tool, text: "Read source", isComplete: false)])
        surface.setActivity(status: .working, submitting: false)
        surface.render(snapshot)
        surface.composer.string = "Follow up"
        surface.refreshComposer()
        surface.layoutSubtreeIfNeeded()
        XCTAssertFalse(surface.send.isHidden, "A draft while working queues through Send")
        XCTAssertTrue(surface.stop.isHidden, "One action at a time: a draft must be sent or cleared before Stop")
        XCTAssertTrue(surface.microphone.isHidden)
        surface.composer.string = ""
        surface.refreshComposer()
        surface.layoutSubtreeIfNeeded()
        XCTAssertFalse(surface.stop.isHidden, "Clearing the draft brings Stop back")
        XCTAssertEqual(surface.stop.frame, surface.send.frame, "The actions share one slot")
        XCTAssertFalse(visibleLabels(surface).contains("Working…"), "Working belongs in the transcript")
        snapshot.items.append(AgentChatItem(id: "answer", kind: .assistant, text: "Partial answer", isComplete: false))
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        let body = try XCTUnwrap(descendants(surface.transcriptScroll).compactMap { $0 as? NSTextView }
            .first { $0.string == "Partial answer" })
        XCTAssertFalse(body.visibleRect.isEmpty, "Activity must not obscure streamed assistant text")
        XCTAssertFalse(visibleLabels(surface).contains("Working…"), "Working belongs in the transcript")
        snapshot.items[snapshot.items.count - 1].text += " grows"
        surface.render(snapshot)
        XCTAssertEqual(body.string, "Partial answer grows", "The same text view must continue updating")
        surface.setActivity(status: .waiting, submitting: false)
        XCTAssertTrue(visibleLabels(surface).contains("Waiting for approval"))
        surface.setActivity(status: .idle, submitting: false)
        XCTAssertTrue(surface.stop.isHidden)
        XCTAssertTrue(surface.send.isHidden)
        XCTAssertFalse(surface.microphone.isHidden, "Idle with an empty draft offers dictation")
        XCTAssertFalse(visibleLabels(surface).contains("Working…"))
        XCTAssertFalse(visibleLabels(surface).contains("Waiting for approval"))
    }

    func testLongStreamingAnswerFollowsEndButUserScrollAwaySurvivesGrowthAndResize() throws {
        let surface = surface()
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                         status: .working, items: [AgentChatItem(id: "answer", kind: .assistant,
                                             text: String(repeating: "A streamed line of prose.\n\n", count: 50), isComplete: false)])
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.isAtBottom)
        snapshot.items[0].text += String(repeating: "More streamed text.\n\n", count: 20)
        surface.render(snapshot)
        XCTAssertTrue(surface.isAtBottom)

        surface.transcriptScroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
        surface.transcriptScroll.reflectScrolledClipView(surface.transcriptScroll.contentView)
        XCTAssertFalse(surface.isAtBottom)
        let before = surface.transcriptScroll.contentView.bounds.minY
        snapshot.items[0].text += String(repeating: "Still streaming.\n\n", count: 20)
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.transcriptScroll.contentView.bounds.minY, before, accuracy: 1)
        surface.frame.size.width = 360
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.transcriptScroll.contentView.bounds.minY, before, accuracy: 1)
        let end = try XCTUnwrap(descendants(surface).compactMap { $0 as? NSButton }.first { $0.title == "Scroll to end" })
        XCTAssertFalse(end.isHidden)
        end.performClick(nil)
        XCTAssertTrue(surface.isAtBottom)
        XCTAssertTrue(end.isHidden)
        snapshot.items[0].text += String(repeating: "Final streaming lines.\n\n", count: 10)
        surface.render(snapshot)
        XCTAssertTrue(surface.isAtBottom)
    }

    func testSentPromptHoldsNearTopWhileItsAnswerGrowsThenScrollingLetsGo() throws {
        let surface = surface()
        let history = (0..<20).map { AgentChatItem(id: "old-\($0)", kind: .assistant, text: "Earlier answer \($0).\n\nWith a paragraph.") }
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: history)
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.isAtBottom)

        snapshot.status = .working
        snapshot.items.append(AgentChatItem(id: "prompt", kind: .user, text: "A new question"))
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.anchoredPromptID, "prompt")
        let promptFrame = try XCTUnwrap(surface.transcript.frameForEntry("prompt"))
        let clip = surface.transcriptScroll.contentView
        XCTAssertEqual(clip.bounds.minY, promptFrame.minY - AgentPaneView.promptAnchorInset, accuracy: 1,
                       "The prompt sits near the top of the view, not at its bottom edge")
        XCTAssertGreaterThan(surface.transcript.endSpace, 0, "Room below a short answer lets the prompt rise")
        XCTAssertTrue(surface.isAtBottom, "Blank room under a short answer isn't content to scroll to")

        snapshot.items.append(AgentChatItem(id: "answer", kind: .assistant, text: "Begins", isComplete: false))
        surface.render(snapshot)
        XCTAssertEqual(clip.bounds.minY, promptFrame.minY - AgentPaneView.promptAnchorInset, accuracy: 1)
        snapshot.items[snapshot.items.count - 1].text += String(repeating: "\n\nA long streamed paragraph.", count: 80)
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, promptFrame.minY - AgentPaneView.promptAnchorInset, accuracy: 1,
                       "A long answer reads from its start; the view doesn't chase the newest line")
        XCTAssertEqual(surface.transcript.endSpace, 0, "The answer filled the room below the prompt")
        XCTAssertFalse(surface.isAtBottom)

        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 40))
        surface.transcriptScroll.reflectScrolledClipView(clip)
        XCTAssertNil(surface.anchoredPromptID, "Scrolling lets go of the prompt")
        let reading = clip.bounds.minY
        snapshot.items[snapshot.items.count - 1].text += "\n\nMore."
        surface.render(snapshot)
        XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
    }

    func testComposerGlidesToRestWhenTheFirstPromptIsSentButNotWhenSwitchingConversations() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion lands every change in place")
        let surface = surface()
        let window = NSWindow(contentRect: surface.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = surface
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: [])
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(surface.composerScroll.superview)
        let centered = card.frame
        snapshot.items = [AgentChatItem(id: "prompt", kind: .user, text: "Hello")]
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(card.frame.minY, centered.minY, "The composer rests at the bottom edge")
        XCTAssertNotNil(card.layer?.animation(forKey: "interface"), "It glides there rather than jumping")

        card.layer?.removeAllAnimations()
        surface.render(AgentChatSnapshot(session: SessionId(), project: snapshot.project, provider: .claude, items: []))
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(card.frame.midY, centered.midY, accuracy: 1)
        XCTAssertNil(card.layer?.animation(forKey: "interface"), "Opening another conversation lands in place")
    }

    func testConversationReopensWhereItWasLeftAndOneLeftAtItsEndFollowsIt() throws {
        let surface = surface()
        let history = (0..<40).map { AgentChatItem(id: "item-\($0)", kind: .assistant, text: "Answer \($0).\n\nA second paragraph.") }
        let first = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: history)
        let second = AgentChatSnapshot(session: SessionId(), project: first.project, provider: .claude, items: history)
        surface.render(first)
        surface.layoutSubtreeIfNeeded()
        let clip = surface.transcriptScroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: 400))
        surface.transcriptScroll.reflectScrolledClipView(clip)
        let left = surface.transcript.captureAnchor(at: clip.bounds.minY)

        surface.render(second)
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.isAtBottom, "A conversation never seen opens at its end")
        surface.render(first)
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(clip.bounds.minY, surface.transcript.offset(for: left), accuracy: 1, "Coming back lands where it was left")
        XCTAssertFalse(surface.isAtBottom)
        surface.render(second)
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.isAtBottom, "One left at its end still follows its end")

        // Another pane showing the first conversation, as after closing and reopening it.
        let reopened = self.surface()
        reopened.render(first)
        reopened.layoutSubtreeIfNeeded()
        XCTAssertEqual(reopened.transcriptScroll.contentView.bounds.minY, reopened.transcript.offset(for: left), accuracy: 1)
    }

    func testRememberedPositionsKeepTheLatestHundred() {
        var positions = AgentPaneView.RememberedPositions()
        let sessions = (0..<101).map { _ in SessionId() }
        for session in sessions {
            positions.write(.init(anchor: .init(rowID: nil, localOffset: 0, fallback: 0), atEnd: true, rowStates: [:]), for: session)
        }
        XCTAssertNil(positions.read(sessions[0]))
        XCTAssertNotNil(positions.read(sessions[100]))
    }

    func testHistoryLoadDoesNotAnchorItsLastPrompt() {
        let surface = surface()
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: [])
        surface.render(snapshot)
        snapshot.items = (0..<12).map { AgentChatItem(id: "item-\($0)", kind: $0.isMultiple(of: 2) ? .user : .assistant, text: "Item \($0)") }
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        XCTAssertNil(surface.anchoredPromptID)
        XCTAssertTrue(surface.isAtBottom)
    }

    func testComposerGrowsToCapAndKeepsDraftWhenNarrowed() {
        let surface = surface()
        XCTAssertEqual(surface.composerScroll.frame.height, 44, accuracy: 1)
        let draft = String(repeating: "A multiline draft that should remain editable.\n", count: 40)
        surface.composer.string = draft
        surface.refreshComposer()
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.composerScroll.frame.height, 164, accuracy: 1)
        XCTAssertGreaterThan(surface.composer.frame.height, surface.composerScroll.frame.height)
        surface.frame.size.width = 360
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.composer.string, draft)
        XCTAssertEqual(surface.composerScroll.frame.height, 164, accuracy: 1)
    }

    func testBackdropUsesCurrentPaletteAfterPublishedThemeChange() async throws {
        _ = NSApplication.shared
        let theme = AgentTheme(catalog: ThemeCatalog.load(customDirectory: nil), systemIsDark: true)
        let surface = surface()
        surface.theme = theme
        let window = NSWindow(contentRect: surface.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = surface
        defer { window.contentView = nil; window.close() }
        surface.updateLayer()
        XCTAssertEqual(surface.layer?.backgroundColor, theme.card.cgColor)
        theme.setSystemDark(false)
        try await Task.sleep(for: .milliseconds(20))
        // @Published announces before storing its new value. The drawing callback
        // must resolve colors after that notification rather than retain the old one.
        surface.updateLayer()
        XCTAssertEqual(surface.layer?.backgroundColor, theme.card.cgColor)
        XCTAssertEqual(surface.composer.textColor, theme.fg)
        theme.setSystemDark(true)
        try await Task.sleep(for: .milliseconds(20))
        surface.updateLayer()
        XCTAssertEqual(surface.layer?.backgroundColor, theme.card.cgColor)
        XCTAssertEqual(surface.composer.textColor, theme.fg)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap { descendants($0) } }
    private func visibleLabels(_ view: NSView) -> [String] {
        descendants(view).compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }.map(\.stringValue)
    }
}
