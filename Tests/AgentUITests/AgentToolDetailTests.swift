import AgentCore
import AppKit
@testable import AgentCore
import XCTest
@testable import AgentUI

@MainActor
final class AgentToolDetailTests: XCTestCase {
    func testConversationIconTintRetainsTranslucentAlpha() throws {
        let icon = try XCTUnwrap(AppIcon.wrench.image(size: 24, color: .black.withAlphaComponent(0.4)))
        let bitmap = try XCTUnwrap(icon.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
        var maximumAlpha: CGFloat = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                maximumAlpha = max(maximumAlpha, bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0)
            }
        }
        XCTAssertGreaterThan(maximumAlpha, 0.3)
        XCTAssertLessThanOrEqual(maximumAlpha, 0.41, "Tinting must not leave an opaque black icon behind")
    }

    func testToolHeadersOnlyOfferDisclosureWhenContentExists() throws {
        let row = AgentActivityRow(frame: NSRect(x: 0, y: 0, width: 400, height: 28))
        row.update([.init(id: "tool", kind: .tool, text: "Read", tool: .init(category: .read))])
        row.layoutRow(width: 400)
        let header = try XCTUnwrap(descendants(row).compactMap { $0 as? AgentToolHeader }.first)
        XCTAssertFalse(header.isEnabled)
        XCTAssertEqual(header.activityIcon, .eye)
        XCTAssertEqual(header.font?.pointSize, 14)
        var toggles = 0
        row.onDisclosure = { toggles += 1 }
        header.performClick(nil)
        XCTAssertEqual(toggles, 0)
        row.update([.init(id: "tool", kind: .tool, text: "Read", tool: .init(category: .read, output: "File contents"))])
        XCTAssertTrue(header.isEnabled)
        let enter = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36))
        header.keyDown(with: enter)
        XCTAssertEqual(toggles, 1)
        XCTAssertTrue(row.captureState().toolExpandedIDs.contains("tool"))
    }

    func testHeaderNamesToolAndBoxesOpenResult() throws {
        let row = AgentActivityRow(frame: .zero)
        let item = AgentChatItem(id: "tool", kind: .tool, text: "Run command", tool: .init(
            name: "Bash", category: .command, input: #"{"command":"echo hello"}"#, output: "hello", startedAt: Date()))
        row.update([item])
        XCTAssertEqual(row.preferredHeight(for: 400), 30)
        row.frame = NSRect(x: 0, y: 0, width: 400, height: 30)
        row.layoutRow(width: 400)
        let header = try XCTUnwrap(descendants(row).compactMap { $0 as? AgentToolHeader }.first)
        XCTAssertEqual(header.title, "Run")
        XCTAssertEqual(header.operation, "echo hello")
        XCTAssertLessThan(header.frame.width, 400, "The header hugs the tool name and its operation")
        XCTAssertNotNil(header.timestampTooltip)
        row.restoreState(AgentTimelineRowState(toolExpandedIDs: [item.id]))
        let state = row.captureState()
        XCTAssertGreaterThan(row.preferredHeight(for: 400), 30 + 24, "The open result sits in a padded box")
        row.grouped = true
        XCTAssertEqual(row.captureState().toolExpandedIDs, state.toolExpandedIDs)
        row.restoreState(AgentTimelineRowState())
        XCTAssertEqual(row.preferredHeight(for: 400), 26, "A step under a line of work is a compact row")
        row.update([.init(id: "undated", kind: .tool, text: "Read", detail: "Output")])
        XCTAssertNil(header.timestampTooltip, "Reused tool rows must clear a previous activity's timestamp")
    }

    func testImageOnlyToolResultCanExpand() throws {
        let view = AgentToolDisclosure(frame: .zero)
        let attachment = AgentChatAttachment(name: "Result", mimeType: "image/png", data: Data())
        view.update(.init(id: "image", kind: .tool, text: "Render image", tool: .init(
            name: "render", status: .completed, presentation: .dynamicTool), attachments: [attachment.descriptor]),
                    expanded: false, theme: AgentTheme.shared)
        let header = try XCTUnwrap(descendants(view).compactMap { $0 as? AgentToolHeader }.first)
        XCTAssertTrue(header.isEnabled)
        var expanded = false
        view.onDisclosure = { expanded = true }
        header.performClick(nil)
        XCTAssertTrue(expanded)
    }

    func testToolFailuresKeepSourceLabelsAndOnlyTintCategoryIcons() throws {
        let cases: [(AgentToolActivity.Status, Int?, String, Bool)] = [
            (.failed, nil, "Command failed", true),
            (.denied, nil, "Permission denied", true),
            (.interrupted, nil, "Cancelled", false),
            (.completed, 2, "Process finished", true),
            (.completed, 0, "No error found", false),
            (.completed, nil, "The word error is documentation", false),
        ]
        for dark in [false, true] {
            let theme = AgentTheme(catalog: ThemeCatalog.load(customDirectory: nil), systemIsDark: dark)
            let view = AgentToolDisclosure(frame: .zero)
            for (status, code, output, failure) in cases {
                let activity = AgentToolActivity(category: .command, input: "check", output: output,
                    status: status, startedAt: Date(timeIntervalSince1970: 100), exitCode: code)
                view.update(.init(id: "tool", kind: .tool, text: "Run check", tool: activity), expanded: false, theme: theme)
                let header = try XCTUnwrap(descendants(view).compactMap { $0 as? AgentToolHeader }.first)
                XCTAssertEqual(header.title, "Run")
                XCTAssertEqual(header.operation, "check", "Command rows display the command input without an added lifecycle suffix")
                XCTAssertEqual(header.labelColor, theme.fg)
                XCTAssertEqual(header.activityIcon, .terminal)
                XCTAssertEqual(header.iconColor, failure ? AgentToolRowPresentation.failureIconColor(theme: theme) : theme.fgDim)
                XCTAssertTrue(header.toolTip?.contains(status.rawValue.capitalized) == true)
                XCTAssertEqual(header.accessibilityLabel()?.contains("tool call failed"), failure)
                XCTAssertTrue(header.accessibilityLabel()?.contains(status.rawValue.capitalized) == true)
                let tooltip = header.toolTip
                view.refresh(theme: theme)
                XCTAssertEqual(header.toolTip, tooltip, "Streaming refreshes must not duplicate the date tooltip")
            }
        }
    }

    /// Running, interrupted and finished tools used to look the same.
    func testToolLifecycleIsVisibleInTheHeader() throws {
        let view = AgentToolDisclosure(frame: NSRect(x: 0, y: 0, width: 500, height: 30))
        let start = Date(timeIntervalSince1970: 100)
        func header(_ item: AgentChatItem, expanded: Bool = false) throws -> AgentToolHeader {
            view.update(item, expanded: expanded, theme: .shared)
            return try XCTUnwrap(descendants(view).compactMap { $0 as? AgentToolHeader }.first)
        }
        func glyphShown(_ header: AgentToolHeader) -> Bool {
            header.subviews.contains { $0 is ActivityGlyph && !$0.isHidden }
        }
        let running = AgentToolActivity(category: .command, input: "swift build", status: .running, startedAt: start)
        var item = AgentChatItem(id: "t", kind: .tool, text: "Bash", isComplete: false, tool: running)
        var shown = try header(item)
        XCTAssertTrue(shown.running)
        XCTAssertTrue(glyphShown(shown), "A running tool shows the activity glyph in its icon slot")
        XCTAssertNil(shown.suffix)

        // An older server finished the turn without updating the tool.
        item.isComplete = true
        shown = try header(item)
        XCTAssertEqual(AgentToolRowPresentation.status(item), .interrupted)
        XCTAssertFalse(glyphShown(shown))
        XCTAssertEqual(shown.suffix, "Interrupted")
        XCTAssertEqual(shown.iconColor, AgentTheme.shared.fgDim, "Interrupted is not a failure")
        item.tool?.status = .queued
        shown = try header(item)
        XCTAssertEqual(shown.suffix, "Interrupted", "A recovered queued call is no longer pending")
        XCTAssertEqual(AgentCommandPresentation.output(AgentToolActivity(status: .interrupted), theme: .shared).string,
                       "Interrupted before output")
        XCTAssertEqual(AgentCommandPresentation.output(AgentToolActivity(status: .completed), theme: .shared).string, "No output.")

        var failed = running
        failed.status = .failed
        failed.exitCode = 2
        failed.completedAt = start.addingTimeInterval(4)
        shown = try header(.init(id: "t", kind: .tool, text: "Bash", tool: failed))
        XCTAssertEqual(shown.suffix, "exit 2 · 4s")
        failed.exitCode = nil
        failed.category = .read
        failed.completedAt = start.addingTimeInterval(0.4)
        shown = try header(.init(id: "t", kind: .tool, text: "Read", tool: failed))
        XCTAssertEqual(shown.suffix, "Failed", "Under a second shows no duration")
        var done = running
        done.status = .completed
        done.completedAt = start.addingTimeInterval(75)
        shown = try header(.init(id: "t", kind: .tool, text: "Bash", tool: done))
        XCTAssertEqual(shown.suffix, "1m 15s")
    }

    private func workSummary(_ items: [AgentChatItem], duration: TimeInterval? = nil, width: CGFloat = .greatestFiniteMagnitude,
                             turnEnded: Bool = true) -> NSAttributedString {
        let steps = items.map { AgentWorkPresentation.step($0, root: "/repo", turnEnded: turnEnded) }
        let style = AgentWorkPresentation.Style(font: .systemFont(ofSize: 13), code: .monospacedSystemFont(ofSize: 12, weight: .regular),
                                                digits: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), text: .gray, strong: .black,
                                                danger: .red, added: .green, removed: .orange)
        return AgentWorkPresentation.summary(steps, tools: items.filter(AgentWorkPresentation.isToolCall).compactMap(\.tool),
                                             duration: duration, width: width, style: style)
    }

    func testWorkSummaryCountsCallsAndLeadsWithWhatFailed() throws {
        let items: [AgentChatItem] = [
            .init(id: "think", kind: .tool, text: "Thinking", detail: "Hmm", isComplete: true, workContext: .init(itemType: "reasoning")),
            .init(id: "ok", kind: .tool, text: "Read", tool: .init(category: .read, status: .completed)),
            .init(id: "bad", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command, input: #"{"command":"swift test"}"#,
                                                                     status: .completed, exitCode: 1)),
            .init(id: "more", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command, input: #"{"command":"ls"}"#, status: .completed)),
        ]
        let summary = workSummary(items, duration: 32)
        XCTAssertEqual(summary.string, "swift test failed · Ran 2 commands, read 1 file · 32s",
                       "The failure leads; thinking counts in the time, not as an action; commands outrank reads")
        let failure = (summary.string as NSString).range(of: "failed")
        XCTAssertEqual(summary.attribute(.foregroundColor, at: failure.location, effectiveRange: nil) as? NSColor, .red)
        for width: CGFloat in [160, 120, 60] {
            let narrow = workSummary(items, duration: 32, width: width)
            XCTAssertTrue(narrow.string.contains("failed"), "Any width keeps the failure: \(narrow.string)")
            XCTAssertFalse(narrow.string.hasSuffix("…"))
        }
    }

    func testWorkSummarySaysWhatTheWorkDidAndCountsChangedLines() throws {
        let items: [AgentChatItem] = [
            .init(id: "r1", kind: .tool, text: "Read", tool: .init(category: .read, status: .completed, filePaths: ["a.swift"])),
            .init(id: "r2", kind: .tool, text: "Read", tool: .init(category: .read, status: .completed, filePaths: ["b.swift"])),
            .init(id: "e1", kind: .tool, text: "Edit", tool: .init(category: .edit, status: .completed,
                fileChanges: [.init(path: "a.swift", diff: "--- a\n+++ b\n+one\n+two\n-old")])),
            .init(id: "e2", kind: .tool, text: "Edit", tool: .init(category: .edit, status: .completed,
                fileChanges: [.init(path: "a.swift", diff: "+three")])),
            .init(id: "s", kind: .tool, text: "Grep", tool: .init(category: .search, status: .completed)),
        ]
        XCTAssertEqual(workSummary(items).string, "Edited 1 file, read 2 files and 1 more  +3 −1", "Edits of one file count it once")
        let lines = try XCTUnwrap(AgentWorkPresentation.changedLines(items.compactMap(\.tool)))
        XCTAssertEqual(lines.added, 3)
        XCTAssertEqual(lines.removed, 1)
        XCTAssertEqual(AgentWorkPresentation.compactCount(999), "999")
        XCTAssertEqual(AgentWorkPresentation.compactCount(1_234), "1.2k")
        XCTAssertEqual(AgentWorkPresentation.compactCount(12_000), "12k")
        XCTAssertEqual(AgentWorkPresentation.compactCount(2_000_000), "2m")
    }

    func testWorkSummaryChoosesItsFormByWidth() throws {
        let items: [AgentChatItem] = ["a", "b", "c"].map {
            .init(id: $0, kind: .tool, text: "Read", tool: .init(category: .read, status: .completed, filePaths: [$0 + ".swift"]))
        } + [.init(id: "x", kind: .tool, text: "Bash", tool: .init(name: "Bash", category: .command, input: #"{"command":"make"}"#, status: .completed)),
             .init(id: "w", kind: .tool, text: "WebFetch", tool: .init(name: "WebFetch", category: .web, status: .completed, urls: ["https://example.com"]))]
        var forms: [String] = []
        for width: CGFloat in [1000, 300, 230, 150, 80] {
            let summary = workSummary(items, duration: 95, width: width)
            if width < 1000 { XCTAssertLessThanOrEqual(ceil(summary.size().width), width, summary.string) }
            forms.append(summary.string)
        }
        XCTAssertEqual(forms, ["Ran 1 command, browsed 1 page and 3 more · 1m 35s",
                               "Ran 1 command, browsed 1 page and 3 more",
                               "Ran 1 command and 4 more · 1m 35s",
                               "5 steps · 1m 35s",
                               "5 steps"], "What the work did gives way last, after its time")
    }

    func testOneStepSummaryNamesItAndShortensItsTargetInTheMiddle() throws {
        let command = "swift test --filter AgentUITests --parallel --num-workers 8"
        let item = AgentChatItem(id: "b", kind: .tool, text: "Bash",
                                 tool: .init(name: "Bash", category: .command, input: "{\"command\":\"\(command)\"}", status: .completed))
        XCTAssertEqual(workSummary([item], duration: 12).string, "Ran " + command + " · 12s")
        let narrow = workSummary([item], duration: 12, width: 220).string
        XCTAssertTrue(narrow.hasPrefix("Ran swift test"), narrow)
        XCTAssertTrue(narrow.contains("…"), narrow)
        XCTAssertTrue(narrow.hasSuffix(" · 12s"), "The time survives; the target gives way in the middle: \(narrow)")
        let thought = AgentChatItem(id: "t", kind: .tool, text: "Thinking", detail: "x", isComplete: true, workContext: .init(itemType: "reasoning"))
        XCTAssertEqual(workSummary([thought], duration: 23).string, "Thought for 23s")
        let stopped = AgentChatItem(id: "s", kind: .tool, text: "Bash", isComplete: false,
                                    tool: .init(name: "Bash", category: .command, input: #"{"command":"swift build"}"#, status: .running))
        XCTAssertEqual(workSummary([stopped]).string, "swift build interrupted",
                       "A step a finished turn left running was cut off, and says so")
    }

    func testLiveLineSaysWhatTheAgentIsDoingNow() throws {
        func live(_ items: [AgentChatItem]) -> String {
            AgentWorkPresentation.live(items.map { AgentWorkPresentation.step($0, root: "/repo", turnEnded: false) }).plain
        }
        let thinking = AgentChatItem(id: "t", kind: .tool, text: "Thinking", detail: "**Planning the fix**\n\nFirst", isComplete: false,
                                     workContext: .init(itemType: "reasoning"))
        XCTAssertEqual(live([thinking]), "Planning the fix", "A thought's heading is what it is about")
        let read = AgentChatItem(id: "r", kind: .tool, text: "Read", isComplete: false,
                                 tool: .init(name: "Read", category: .read, input: #"{"file_path":"/repo/Sources/Pane.swift"}"#, status: .running))
        XCTAssertEqual(live([thinking, read]), "Reading Pane.swift")
        let grep = AgentChatItem(id: "g", kind: .tool, text: "Grep", isComplete: false,
                                 tool: .init(name: "Grep", category: .search, input: #"{"pattern":"declineAlways"}"#, status: .running))
        XCTAssertEqual(live([grep]), "Searching for declineAlways")
        var reads = (1...3).map { index -> AgentChatItem in
            var copy = read
            copy.id = "r\(index)"
            return copy
        }
        XCTAssertEqual(live(reads), "Reading 3 files")
        reads.append(grep)
        XCTAssertEqual(live(reads), "Running 4 steps")
        var finished = read
        finished.isComplete = true
        finished.tool?.status = .completed
        XCTAssertEqual(live([finished]), "Reading Pane.swift", "Between steps the newest stays, so the line doesn't flicker")
    }

    func testEditsAreTitledByWhatTheyDidAndCountTheirLines() throws {
        func title(_ name: String, kind: String) -> String {
            AgentToolPresentation.displayName(.init(name: name, category: .edit, fileChanges: [.init(path: "a.swift", diff: "+x", kind: kind)]))
        }
        XCTAssertEqual(title("apply_patch", kind: "add"), "Create")
        XCTAssertEqual(title("Write", kind: "write"), "Write")
        XCTAssertEqual(title("Edit", kind: "update"), "Edit")
        XCTAssertEqual(title("apply_patch", kind: "delete"), "Delete")
        let view = AgentToolDisclosure(frame: NSRect(x: 0, y: 0, width: 600, height: 30))
        view.update(.init(id: "e", kind: .tool, text: "Edit", tool: .init(name: "Edit", category: .edit, status: .completed,
            fileChanges: [.init(path: "a.swift", diff: "-old\n+new\n+more", kind: "update")], presentation: .fileChange)),
                    expanded: false, theme: .shared)
        let header = try XCTUnwrap(descendants(view).compactMap { $0 as? AgentToolHeader }.first)
        XCTAssertEqual(header.suffix, "+2 −1", "The collapsed row says how big the edit is")
    }

    /// Paths and commands in tool rows were inert; the header now offers what the tool touched.
    func testToolRowsOfferTheirActionsAndLinkPathLines() throws {
        let view = AgentToolDisclosure(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        var ran: String?, shown: String?, opened: (String, Int?)?
        view.onRunShellCommand = { ran = $0 }
        view.onShowFullOutput = { shown = $0 }
        view.onOpenFile = { opened = ($0, $1) }
        var tool = AgentToolActivity(name: "Bash", category: .command, input: #"{"command":"swift build"}"#,
                                     output: "Sources/App.swift:12:5: error: missing", status: .failed, presentation: .command)
        tool.fullOutputBytes = 40_000
        view.update(.init(id: "b", kind: .tool, text: "Bash", tool: tool), expanded: true, theme: .shared)
        view.layoutSubtreeIfNeeded()
        let menu = try XCTUnwrap(view.actionsMenu())
        XCTAssertEqual(menu.items.map(\.title), ["Copy Command", "Run in Terminal", "Copy Output", "Show Full Output"])
        for title in ["Run in Terminal", "Show Full Output", "Copy Command"] {
            let item = try XCTUnwrap(menu.items.first { $0.title == title })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        XCTAssertEqual(ran, "swift build")
        XCTAssertEqual(shown, "b")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "swift build")
        XCTAssertTrue(descendants(view).contains { ($0 as? NSButton)?.title == "Show full output" && !$0.isHidden })

        let linked = AgentToolText.linkingPathLines(NSAttributedString(string: "Sources/App.swift:12:5: error and origin/main:3"), theme: .shared)
        let url = try XCTUnwrap(linked.attribute(.link, at: 0, effectiveRange: nil) as? URL)
        XCTAssertEqual(url.scheme, "agent-file")
        XCTAssertTrue(url.absoluteString.contains("line=12"))
        let branch = (linked.string as NSString).range(of: "origin/main:3")
        XCTAssertNil(linked.attribute(.link, at: branch.location, effectiveRange: nil), "Not a file")
        _ = opened
    }

    func testSmallerToolPresentationDetails() {
        func title(_ name: String, _ category: AgentToolActivity.Category? = nil) -> String {
            AgentToolPresentation.displayName(.init(name: name, category: category ?? AgentToolActivity.category(for: name)))
        }
        XCTAssertEqual(title("mcp__linear__create_issue"), "Create issue (Linear)")
        XCTAssertEqual(title("mcp__claude_ai_Notion__notion-search"), "Notion search", "The tool already names its server")
        XCTAssertEqual(title("Bash"), "Run")
        XCTAssertEqual(title("WebSearch"), "Search web")
        XCTAssertEqual(title("WebFetch"), "Fetch")
        XCTAssertEqual(title("Glob"), "Find files")
        XCTAssertEqual(title("ToolSearch"), "Load tools")
        XCTAssertEqual(title("ScheduleWakeup"), "Schedule wakeup")
        XCTAssertEqual(title("LSP"), "Code intelligence")
        XCTAssertEqual(AgentToolPresentation.words("URLFetch_now"), "URL fetch now")
        let load = AgentToolActivity(name: "ToolSearch", input: #"{"query":"select:Read,WebSearch","max_results":2}"#)
        XCTAssertEqual(AgentToolPresentation.operation(load, root: nil), "Read, WebSearch")
        let fetch = AgentToolActivity(name: "WebFetch", category: .web, input: #"{"url":"https://example.com/a","prompt":"x"}"#)
        XCTAssertEqual(AgentToolPresentation.operation(fetch, root: nil), "example.com/a")
        XCTAssertEqual(AgentWebSearchPanel.paragraphs("First   line\nsame paragraph\n\n\nSecond\tparagraph"),
                       "First line same paragraph\n\nSecond paragraph")
        let thinking = AgentChatItem(id: "r", kind: .tool, text: "Thinking", detail: "…", isComplete: true,
                                     createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: 12),
                                     workContext: .init(itemType: "reasoning"))
        XCTAssertEqual(AgentToolDisclosure.thinkingTime(thinking), "12s")
        let usage = AgentTurnUsage(inputTokens: 12_300, outputTokens: 900, costUSD: 0.02, model: "claude-opus-5-5", stopReason: "max_tokens")
        XCTAssertEqual(AgentMessageRow.describe(usage), ["claude-opus-5-5", "12.3k tokens in · 900 out", "$0.0200", "Stopped: reached a limit (max_tokens)"])
    }

    func testACutDiffIsMarkedTruncated() {
        let parsed = AgentToolDiff.parse("@@ -1,2 +1,2 @@\n-old\n+new\n" + AgentToolActivity.diffTruncationMarker)
        XCTAssertTrue(parsed.truncated)
        XCTAssertEqual(parsed.rows.map(\.text), ["@@ -1,2 +1,2 @@", "-old", "+new"])
        XCTAssertFalse(AgentToolDiff.parse("@@ -1 +1 @@\n-a\n+b").truncated)
    }

    func testFailureIconUsesSelectedAppDangerColorWithQuietOpacity() throws {
        for dark in [false, true] {
            let scheme = AgentColorScheme(background: RGBColor(dark ? 0x102030 : 0xF0E0D0), foreground: RGBColor(dark ? 0xD0E0F0 : 0x203040), palette: [1: RGBColor(0xAA3377)])
            let theme = AgentTheme(catalog: ThemeCatalog(entries: [ThemeEntry(name: "Custom", scheme: scheme)]), darkTheme: "Custom", lightTheme: "Custom", systemIsDark: dark)
            XCTAssertEqual(AgentToolRowPresentation.failureIconColor(theme: theme), theme.danger.withAlphaComponent(0.28))
        }
    }

    func testRecordedCommandOutputUsesTerminalColorsAndCarriageReturn() {
        let theme = AgentTheme(systemIsDark: true)
        let text = AgentToolText.terminalText("\u{1b}[32mstream line 2\u{1b}[0m\nprogress 50%\rprogress 100%\n", theme: theme, terminal: true)
        XCTAssertEqual(text.string, "stream line 2\nprogress 100%\n")
        XCTAssertEqual(text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .systemGreen)
        XCTAssertNotNil(text.attribute(.backgroundColor, at: 0, effectiveRange: nil))
    }

    func testInputOutputDiffAndFileLinksArePresentedTogether() {
        let theme = AgentTheme(systemIsDark: true)
        var item = AgentChatItem(id: "edit", kind: .tool, text: "Edit")
        item.tool = AgentToolActivity(name: "Edit", category: .edit, input: #"{"file_path":"Sources/main.swift"}"#,
                                      output: "Updated", status: .completed, filePaths: ["Sources/main.swift"],
                                      fileChanges: [.init(path: "Sources/main.swift", diff: "-old\n+new", kind: "update")])
        let text = AgentToolText.content(item, theme: theme)
        XCTAssertTrue(text.string.contains("Input"))
        XCTAssertTrue(text.string.contains("Updated"))
        let added = (text.string as NSString).range(of: "+new")
        XCTAssertEqual(text.attribute(.foregroundColor, at: added.location, effectiveRange: nil) as? NSColor, theme.diffAdd)
        let removed = (text.string as NSString).range(of: "-old")
        XCTAssertEqual(text.attribute(.foregroundColor, at: removed.location, effectiveRange: nil) as? NSColor, theme.diffRemove)
        let path = (text.string as NSString).range(of: "Sources/main.swift")
        XCTAssertEqual((text.attribute(.link, at: path.location, effectiveRange: nil) as? URL)?.scheme, "agent-file")
    }

    func testDisclosureTriggersParentReflowAndMeasuresExpandedContent() async throws {
        let view = AgentActivityRow(frame: .zero)
        view.update([.init(kind: .tool, text: "Read", detail: "File contents")])
        let collapsed = view.preferredHeight(for: 500)
        view.frame = NSRect(x: 0, y: 0, width: 500, height: collapsed)
        view.layoutRow(width: 500)
        var disclosures = 0
        view.onDisclosure = { disclosures += 1 }
        let button = try XCTUnwrap(descendants(view).compactMap { $0 as? AgentToolHeader }.first)
        button.onPress?()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertGreaterThan(disclosures, 0)
        XCTAssertGreaterThan(view.preferredHeight(for: 500), collapsed)
        let beforeCollapse = disclosures
        button.onPress?()
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertGreaterThan(disclosures, beforeCollapse)
        XCTAssertEqual(view.preferredHeight(for: 500), collapsed)
    }

    private func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
}
