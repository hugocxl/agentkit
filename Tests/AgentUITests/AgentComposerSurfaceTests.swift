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
            let scheme = AgentColorScheme(background: RGBColor(dark ? 0x102030 : 0xF0E0D0),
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
        assertCappedOnWholeLines(surface)
        XCTAssertGreaterThan(surface.composer.frame.height, surface.composerScroll.frame.height)
        surface.frame.size.width = 360
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        XCTAssertEqual(surface.composer.string, draft)
        assertCappedOnWholeLines(surface)
    }

    /// A long draft stops growing near its cap, at a height that ends on a whole line, so
    /// no line shows cut in half above the control row.
    private func assertCappedOnWholeLines(_ surface: AgentPaneView, file: StaticString = #filePath, line: UInt = #line) {
        let height = surface.composerScroll.frame.height
        XCTAssertLessThanOrEqual(height, 164.5, file: file, line: line)
        XCTAssertGreaterThan(height, 120, file: file, line: line)
        guard let manager = surface.composer.layoutManager, let container = surface.composer.textContainer else { return XCTFail("No layout", file: file, line: line) }
        var bottoms: [CGFloat] = []
        manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(for: container)) { rect, _, _, _, _ in bottoms.append(rect.maxY) }
        XCTAssertTrue(bottoms.contains { abs(ceil($0) + 12 - height) < 0.5 }, "Ends on a line: \(height)", file: file, line: line)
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

    // MARK: Following by the reader's intent

    private func longStreaming(_ surface: AgentPaneView) -> AgentChatSnapshot {
        let snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, status: .working,
                                         items: [AgentChatItem(id: "answer", kind: .assistant,
                                                               text: String(repeating: "A streamed line of prose.\n\n", count: 60), isComplete: false)])
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        return snapshot
    }

    func testSlowScrollUpStopsFollowingEvenInsideTheEndBand() {
        let surface = surface()
        var snapshot = longStreaming(surface)
        XCTAssertTrue(surface.isAtBottom)
        let clip = surface.transcriptScroll.contentView
        // The wheel reports the upward intent before the view moves, and the move is tiny.
        surface.userScrolledUp()
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 8))
        surface.transcriptScroll.reflectScrolledClipView(clip)
        XCTAssertTrue(surface.isAtBottom, "8 points up is still inside the end band")
        let reading = clip.bounds.minY
        for _ in 0..<5 {
            snapshot.items[0].text += "More streamed text.\n\n"
            surface.render(snapshot)
            XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1, "Streaming must not pull a reader who scrolled up back down")
        }
        // Returning to the end follows again.
        clip.scroll(to: NSPoint(x: 0, y: surface.transcript.bounds.height - clip.bounds.height))
        surface.transcriptScroll.reflectScrolledClipView(clip)
        snapshot.items[0].text += String(repeating: "Following again.\n\n", count: 10)
        surface.render(snapshot)
        XCTAssertTrue(surface.isAtBottom)
    }

    /// A fling down past the end springs back up while the scroll's momentum events are
    /// still current: that is the view settling, not the reader leaving the end.
    func testBouncingBackFromPastTheEndKeepsFollowing() {
        let surface = surface()
        var snapshot = longStreaming(surface)
        let clip = surface.transcriptScroll.contentView
        let end = { surface.transcript.bounds.height - clip.bounds.height }
        // The reader scrolled up a little, then flings back down past the end.
        surface.isReaderScrollEvent = { true }
        surface.userScrolledUp()
        clip.setBoundsOrigin(NSPoint(x: 0, y: end() - 300))
        for overscroll: CGFloat in [-120, 0, 40, 26, 12, 3, 0] {
            clip.setBoundsOrigin(NSPoint(x: 0, y: end() + overscroll))
        }
        surface.scrollGestureEnded()
        surface.isReaderScrollEvent = { false }
        for _ in 0..<3 {
            snapshot.items[0].text += String(repeating: "Following after the bounce.\n\n", count: 6)
            surface.render(snapshot)
            XCTAssertTrue(surface.isAtBottom, "Resting at the end follows streamed text")
            XCTAssertTrue(surface.endButtonIsHidden)
        }
        // Momentum that later carries the view up is still the reader's.
        surface.isReaderScrollEvent = { true }
        clip.setBoundsOrigin(NSPoint(x: 0, y: end() - 4))
        surface.isReaderScrollEvent = { false }
        let reading = clip.bounds.minY
        snapshot.items[0].text += String(repeating: "More.\n\n", count: 6)
        surface.render(snapshot)
        XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
        // Back at the end, following resumes.
        clip.setBoundsOrigin(NSPoint(x: 0, y: end()))
        snapshot.items[0].text += String(repeating: "Again.\n\n", count: 6)
        surface.render(snapshot)
        XCTAssertTrue(surface.isAtBottom)
    }

    /// A gesture that begins upward at the end and settles there without moving (a jitter,
    /// or a bounce the view absorbed) leaves the view resting at the end: it follows again.
    func testAGestureThatRestsAtTheEndFollowsAgain() {
        let surface = surface()
        var snapshot = longStreaming(surface)
        surface.userScrolledUp()
        surface.scrollGestureEnded()
        snapshot.items[0].text += String(repeating: "Following.\n\n", count: 10)
        surface.render(snapshot)
        XCTAssertTrue(surface.isAtBottom, "Resting at the end, the view follows without a nudge")
        // A reader who stopped a few points up keeps their place.
        let clip = surface.transcriptScroll.contentView
        surface.userScrolledUp()
        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY - 8))
        surface.scrollGestureEnded()
        let reading = clip.bounds.minY
        snapshot.items[0].text += String(repeating: "More.\n\n", count: 6)
        surface.render(snapshot)
        XCTAssertEqual(clip.bounds.minY, reading, accuracy: 1)
        XCTAssertTrue(AgentTranscriptScrollView.endsGesture(phase: .ended, momentumPhase: []))
        XCTAssertTrue(AgentTranscriptScrollView.endsGesture(phase: [], momentumPhase: .ended))
        XCTAssertFalse(AgentTranscriptScrollView.endsGesture(phase: [], momentumPhase: .changed))
        XCTAssertFalse(AgentTranscriptScrollView.endsGesture(phase: .changed, momentumPhase: []))
    }

    func testAStaleScrollEventDoesNotReadAsTheReader() {
        let now = ProcessInfo.processInfo.systemUptime
        XCTAssertTrue(AgentPaneView.isReaderScroll(type: .scrollWheel, timestamp: now - 0.01, now: now))
        XCTAssertFalse(AgentPaneView.isReaderScroll(type: .scrollWheel, timestamp: now - 2, now: now), "A rubber band or VoiceOver scroll long after the wheel")
        XCTAssertFalse(AgentPaneView.isReaderScroll(type: .appKitDefined, timestamp: now, now: now))
        XCTAssertFalse(AgentPaneView.isReaderScroll(type: nil, timestamp: now, now: now))
        // Bounce math: clamped to the end, a spring back from past it is no move up.
        XCTAssertFalse(AgentPaneView.movedUp(from: 540, to: 500, maxY: 500))
        XCTAssertFalse(AgentPaneView.movedUp(from: 500, to: 500, maxY: 500))
        XCTAssertTrue(AgentPaneView.movedUp(from: 500, to: 480, maxY: 500))
        XCTAssertTrue(AgentPaneView.movedUp(from: 540, to: 480, maxY: 500))
    }

    func testTypingInTheTranscriptGoesToTheComposerOnlyWhenItShows() throws {
        let surface = surface()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = surface
        defer { window.contentView = nil }
        let selectable = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
        selectable.isEditable = false
        surface.transcript.addSubview(selectable)
        func type(_ text: String) throws -> Bool {
            window.makeFirstResponder(selectable)
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                       context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: 0))
            return surface.redirectTypingToComposer(event)
        }
        XCTAssertTrue(try type("a"))
        XCTAssertTrue(window.firstResponder === surface.composer)
        // With no provider set up the composer is hidden: typing must not fill it unseen.
        surface.providerGap = .noneAdded
        surface.layoutSubtreeIfNeeded()
        XCTAssertTrue(surface.composer.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(try type("b"))
    }

    func testPageUpFromTheComposerReleasesTheEnd() {
        let surface = surface()
        var snapshot = longStreaming(surface)
        surface.scrollTranscriptPage(up: true)
        let reading = surface.transcriptScroll.contentView.bounds.minY
        snapshot.items[0].text += String(repeating: "More.\n\n", count: 10)
        surface.render(snapshot)
        XCTAssertEqual(surface.transcriptScroll.contentView.bounds.minY, reading, accuracy: 1)
    }

    func testAnchoredPromptGivesWayToTheEndOnceToolOrReasoningWorkAppears() {
        let surface = surface()
        let history = (0..<20).map { AgentChatItem(id: "old-\($0)", kind: .assistant, text: "Earlier answer \($0).\n\nWith a paragraph.") }
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: history)
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        snapshot.status = .working
        snapshot.items.append(AgentChatItem(id: "prompt", kind: .user, text: "Do the work"))
        surface.render(snapshot)
        XCTAssertEqual(surface.anchoredPromptID, "prompt")
        snapshot.items.append(AgentChatItem(id: "think", kind: .tool, text: "Thinking", isComplete: false,
                                            workContext: AgentChatWorkContext(itemType: "reasoning")))
        surface.render(snapshot)
        XCTAssertNil(surface.anchoredPromptID, "Thinking is work to watch, so the end is followed")
        XCTAssertTrue(surface.isAtBottom)
        XCTAssertEqual(surface.transcript.endSpace, 0)
    }

    func testAnchoredPromptStaysForAProseAnswer() {
        let surface = surface()
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude, items: [])
        snapshot.items = (0..<20).map { AgentChatItem(id: "old-\($0)", kind: .assistant, text: "Earlier \($0).\n\nMore.") }
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        snapshot.status = .working
        snapshot.items.append(AgentChatItem(id: "prompt", kind: .user, text: "Question"))
        snapshot.items.append(AgentChatItem(id: "reply", kind: .assistant, text: "Writing", isComplete: false))
        surface.render(snapshot)
        XCTAssertEqual(surface.anchoredPromptID, "prompt")
    }

    // MARK: Send, Stop and Dictate share one slot

    /// A surface whose slot guard runs on a clock the test moves.
    private func clockedSurface() -> (AgentPaneView, (TimeInterval) -> Void) {
        let surface = surface()
        var now = Date(timeIntervalSinceReferenceDate: 1_000)
        surface.clock = { now }
        return (surface, { now.addTimeInterval($0) })
    }

    func testClicksJustAfterStopLandsNeitherDictateNorSend() {
        let (surface, advance) = clockedSurface()
        var dictations = 0
        surface.microphone.onPress = { dictations += 1 }
        surface.setActivity(status: .working, submitting: false)
        XCTAssertFalse(surface.stop.isHidden)
        surface.setActivity(status: .idle, submitting: false)
        XCTAssertFalse(surface.microphone.isHidden)
        advance(0.2)
        surface.microphone.perform()
        XCTAssertEqual(dictations, 0, "A second click aimed at Stop must not start dictation")
        advance(AgentPaneView.slotChangeClickGuard)
        surface.microphone.perform()
        XCTAssertEqual(dictations, 1, "Later clicks work")
    }

    func testClicksJustAfterStopLandsDoNotSendTheDraftEither() {
        let (surface, advance) = clockedSurface()
        var sends = 0
        surface.send.onPress = { sends += 1 }
        surface.setActivity(status: .working, submitting: false)
        surface.composer.string = "A draft"
        surface.setActivity(status: .idle, submitting: false)
        XCTAssertFalse(surface.send.isHidden)
        advance(0.1)
        surface.send.perform()
        XCTAssertEqual(sends, 0)
    }

    /// Send hands the slot to Stop at once: a double-click on Send must not cancel the turn
    /// it just sent, while a deliberate Stop a moment later works.
    func testDoubleClickOnSendDoesNotStopTheTurnItSent() {
        let (surface, advance) = clockedSurface()
        var stops = 0
        surface.stop.onPress = { stops += 1 }
        surface.composer.string = "Go"
        surface.updatePrimaryAction()
        advance(5)
        XCTAssertFalse(surface.send.isHidden)
        surface.setActivity(status: .idle, submitting: true)
        XCTAssertFalse(surface.stop.isHidden)
        advance(0.15)
        surface.stop.perform()
        XCTAssertEqual(stops, 0, "The double-click's second click is absorbed")
        advance(AgentPaneView.slotChangeClickGuard)
        surface.stop.perform()
        XCTAssertEqual(stops, 1, "A deliberate Stop works")
        // Queueing while the agent works: the draft clears and Stop returns, guarded too.
        surface.setActivity(status: .working, submitting: false)
        surface.composer.string = "Next"
        surface.updatePrimaryAction()
        XCTAssertFalse(surface.send.isHidden)
        advance(5)
        surface.composer.string = ""
        surface.updatePrimaryAction()
        advance(0.1)
        surface.stop.perform()
        XCTAssertEqual(stops, 1)
        // A control that keeps the slot is never guarded.
        advance(5)
        surface.updatePrimaryAction()
        surface.stop.perform()
        XCTAssertEqual(stops, 2)
    }

    func testStopReadsStoppingWhileItIsInFlight() {
        let surface = surface()
        surface.stop.stopping = true
        XCTAssertEqual(surface.stop.accessibilityLabel(), "Stopping")
        XCTAssertEqual(surface.stop.toolTip, "Stopping…")
        surface.stop.stopping = false
        XCTAssertEqual(surface.stop.accessibilityLabel(), "Stop")
    }

    // MARK: Paste, placeholder and narrow widths

    func testPasteTakesTextOverThePictureAppsAddBesideIt() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("agentkit.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        board.clearContents()
        board.setString("A1\tB1\nA2\tB2", forType: .string)
        board.setData(png, forType: .png)
        XCTAssertNil(AgentAttachmentPasteboard.payload(board, preferText: true), "Spreadsheet cells paste as text")
        if case .image = AgentAttachmentPasteboard.payload(board) {} else { XCTFail("A drop still takes the image") }
        board.clearContents()
        board.setData(png, forType: .png)
        if case .image = AgentAttachmentPasteboard.payload(board, preferText: true) {} else { XCTFail("A real image still attaches") }
    }

    /// Each app's copy, as it writes it: browsers' Copy Image attaches the image, a
    /// spreadsheet's or Notes' copy pastes text, Finder's copy attaches files.
    func testPasteReadsEachAppsCopyAsItsUserMeansIt() throws {
        let board = NSPasteboard(name: NSPasteboard.Name("agentkit.test.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let image = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { rect in
            NSColor.red.setFill(); rect.fill(); return true
        }
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        let address = "https://example.com/photos/cat.png"
        func write(_ entries: [(NSPasteboard.PasteboardType, Data)]) {
            board.clearContents()
            board.declareTypes(entries.map(\.0), owner: nil)
            for (type, data) in entries { board.setData(data, forType: type) }
        }
        func isImage(_ context: String) {
            if case .image = AgentAttachmentPasteboard.payload(board, preferText: true) {} else { XCTFail("\(context) attaches the image") }
        }
        func isText(_ context: String) { XCTAssertNil(AgentAttachmentPasteboard.payload(board, preferText: true), "\(context) pastes as text") }
        let text = { (value: String) in Data(value.utf8) }
        // Safari: the picture, its address as a URL and as text.
        write([(.tiff, tiff), (.URL, text(address)), (.string, text(address))])
        isImage("Safari's Copy Image")
        // Chrome: only an <img> as HTML beside the picture.
        write([(.html, text("<meta charset='utf-8'><img src=\"\(address)\"/>")), (.png, png)])
        isImage("Chrome's Copy Image")
        // Firefox: the <img>, its address as text, and the picture.
        write([(.html, text("<img alt=\"cat\" src=\"\(address)\">")), (.string, text(address)), (.png, png)])
        isImage("Firefox's Copy Image")
        // Numbers or Excel: the cells as text first, a picture of them second.
        write([(.string, text("A1\tB1\nA2\tB2")), (.html, text("<table><tr><td>A1</td></tr></table>")), (.png, png)])
        isText("A spreadsheet's copy")
        // A cell holding only an address is still the cell's text.
        write([(.string, text(address)), (.html, text("<table><tr><td>\(address)</td></tr></table>")), (.png, png)])
        isText("A spreadsheet cell with an address")
        // Notes: rich text first, an image representation second.
        write([(.rtf, text("{\\rtf1 Hello}")), (.string, text("Hello")), (.tiff, tiff)])
        isText("A Notes copy")
        // Finder: the files, their names as text and their icons.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-paste-\(UUID().uuidString).txt")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        board.clearContents()
        board.writeObjects([file as NSURL])
        board.addTypes([.string, .tiff], owner: nil)
        board.setString(file.lastPathComponent, forType: .string)
        board.setData(tiff, forType: .tiff)
        if case .files(let urls) = AgentAttachmentPasteboard.payload(board, preferText: true) {
            XCTAssertEqual(urls.map(\.lastPathComponent), [file.lastPathComponent])
        } else { XCTFail("Finder's copy attaches the files") }
    }

    func testPlaceholderFitsTheComposerAtInspectorWidths() {
        let surface = surface(width: 300)
        surface.layoutSubtreeIfNeeded()
        let composer = surface.composer
        let attributes: [NSAttributedString.Key: Any] = [.font: composer.font ?? NSFont.systemFont(ofSize: 14)]
        let available = composer.bounds.width - composer.textContainerOrigin.x - composer.textContainerInset.width
        XCTAssertGreaterThan(composer.bounds.width, 0)
        XCTAssertLessThanOrEqual((composer.placeholderHint as NSString).size(withAttributes: attributes).width, available)
        composer.frame.size.width = 2000
        XCTAssertEqual(composer.placeholderHint, "Ask anything · @ for context, / for commands")
    }

    func testComposerControlsFitAt300PointsWithPlanChipAndUsage() {
        let surface = surface(width: 300)
        surface.plan.isHidden = false
        surface.contextIndicator.update(usedTokens: 150_000, contextWindow: 200_000)
        surface.needsLayout = true
        surface.layoutSubtreeIfNeeded()
        let card = surface.composerScroll.superview
        let controls = [surface.attach, surface.plan, surface.modelPicker, surface.contextIndicator, surface.microphone]
            .filter { !$0.isHidden }
        let frames = controls.map(\.frame)
        for frame in frames {
            XCTAssertGreaterThanOrEqual(frame.minX, 0)
            XCTAssertLessThanOrEqual(frame.maxX, (card?.bounds.width ?? 0) + 0.5)
        }
        for (index, frame) in frames.enumerated() {
            for other in frames[(index + 1)...] { XCTAssertFalse(frame.intersects(other.insetBy(dx: 0.5, dy: 0.5)), "\(frame) overlaps \(other)") }
        }
        XCTAssertGreaterThan(surface.modelPicker.frame.width, 40, "The picker keeps room to show something")
    }

    // MARK: Typing in the transcript

    func testTypingInTheTranscriptGoesToTheComposer() throws {
        let surface = surface()
        let window = NSWindow(contentRect: surface.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = surface
        defer { window.contentView = nil }
        let snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude,
                                         items: [AgentChatItem(id: "a", kind: .assistant, text: "Some selectable answer")])
        surface.render(snapshot)
        surface.layoutSubtreeIfNeeded()
        let body = try XCTUnwrap(descendants(surface.transcriptScroll).compactMap { $0 as? NSTextView }.first { $0.string == "Some selectable answer" })
        XCTAssertTrue(window.makeFirstResponder(body))
        func key(_ characters: String, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: characters,
                                           charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 4))
        }
        XCTAssertFalse(surface.performKeyEquivalent(with: try key("c", modifiers: .command)), "Shortcuts stay shortcuts")
        XCTAssertTrue(window.firstResponder === body)
        XCTAssertTrue(surface.performKeyEquivalent(with: try key("h")))
        XCTAssertTrue(window.firstResponder === surface.composer)
        XCTAssertEqual(surface.composer.string, "h")
        XCTAssertFalse(surface.performKeyEquivalent(with: try key("i")), "Once in the composer the key is its own")
    }
}
