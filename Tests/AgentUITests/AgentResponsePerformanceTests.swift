import AppKit
import AgentCore
import XCTest
@testable import AgentUI

@MainActor
final class AgentResponsePerformanceTests: XCTestCase {
    private let source = """
    A completed paragraph with **formatting**.

    ```swift
    let complete = true
    let longLine = "A deliberately long line that should wrap in a narrow response column and retain its own native text selection."
    ```

    | Name | State |
    | --- | --- |
    | Completed table | Ready |

    The streaming tail
    """

    func testTrailingStreamUpdatesOnlyOneSectionAndReusesCompletedMeasurements() throws {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        let theme = AgentTheme(systemIsDark: true)
        response.setContent(source, theme: theme)
        let height = response.height(for: 640)
        response.frame = NSRect(x: 0, y: 0, width: 640, height: height)
        response.layoutSubtreeIfNeeded()
        let code = try XCTUnwrap(response.subviews.compactMap { $0 as? AgentResponseCode }.first)
        code.text.setSelectedRange(NSRange(location: 0, length: 3))
        let initialUpdates = response.sectionUpdateCount
        let initialMeasurements = response.sectionMeasurementCount
        let initialLineScans = code.longestLineScanCount
        XCTAssertEqual(initialUpdates, 4, "The fixture has prose, code, table, and trailing prose")

        for _ in 0..<50 { _ = response.height(for: 640) }
        XCTAssertEqual(response.sectionMeasurementCount, initialMeasurements)
        for token in 1...25 {
            response.setContent(source + String(repeating: " token", count: token), theme: theme)
            _ = response.height(for: 640)
        }
        XCTAssertEqual(response.sectionUpdateCount - initialUpdates, 25,
                       "Completed prose, code and table must not rebuild attributed text")
        XCTAssertEqual(response.sectionMeasurementCount - initialMeasurements, 25,
                       "Only the growing tail should run TextKit measurement")
        XCTAssertEqual(code.longestLineScanCount, initialLineScans)
        XCTAssertEqual(code.text.selectedRange(), NSRange(location: 0, length: 3))
        XCTAssertTrue(code === response.subviews.compactMap { $0 as? AgentResponseCode }.first)

        let beforeResize = response.sectionMeasurementCount
        _ = response.height(for: 360)
        XCTAssertEqual(response.sectionMeasurementCount - beforeResize, 4)
        XCTAssertEqual(code.longestLineScanCount, initialLineScans,
                       "A width change must not rescan unchanged source lines")
        for _ in 0..<50 { _ = response.height(for: 360) }
        XCTAssertEqual(response.sectionMeasurementCount - beforeResize, 4)
    }

    func testWrapStateSurvivesEvictionAndRestoresSilently() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let original = AgentResponseView(frame: .zero)
        original.setContent(source, theme: theme)
        let code = try XCTUnwrap(original.subviews.compactMap { $0 as? AgentResponseCode }.first)
        XCTAssertTrue(code.wrapped, "Conversation defaults code blocks to wrapped text")
        code.setWrapped(false)
        let unwrappedHeight = original.height(for: 280)
        var userChanges = 0
        original.onHeightChanged = { userChanges += 1 }
        code.wrap.perform()
        XCTAssertEqual(userChanges, 1)
        XCTAssertTrue(code.wrapped)
        let metadata = original.wrappedCodeSections
        XCTAssertEqual(metadata, [1], "Indices address all response sections, not just code sections")

        let recreated = AgentResponseView(frame: .zero)
        recreated.setContent(source, theme: theme)
        var restoreCallbacks = 0
        recreated.onHeightChanged = { restoreCallbacks += 1 }
        recreated.wrappedCodeSections = metadata
        let wrappedHeight = recreated.height(for: 280)
        XCTAssertEqual(restoreCallbacks, 0, "Restoration must not recursively reflow the virtualizer")
        XCTAssertEqual(recreated.wrappedCodeSections, metadata)
        XCTAssertGreaterThan(wrappedHeight, unwrappedHeight)

        let measured = recreated.sectionMeasurementCount
        recreated.wrappedCodeSections = metadata
        _ = recreated.height(for: 280)
        XCTAssertEqual(recreated.sectionMeasurementCount, measured, "Idempotent restore must not invalidate caches")
        recreated.wrappedCodeSections = []
        _ = recreated.height(for: 280)
        XCTAssertEqual(recreated.sectionMeasurementCount, measured + 1, "Only the changed code section is remeasured")
        XCTAssertEqual(restoreCallbacks, 0)
    }

    func testThemeInvalidatesSectionCachesButDoesNotRescanCodeWidth() throws {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        let catalog = ThemeCatalog.load(customDirectory: nil)
        let dark = AgentTheme(catalog: catalog, systemIsDark: true)
        let light = AgentTheme(catalog: catalog, systemIsDark: false)
        XCTAssertNotEqual(dark.palette, light.palette)
        response.setContent(source, theme: dark)
        _ = response.height(for: 640)
        let code = try XCTUnwrap(response.subviews.compactMap { $0 as? AgentResponseCode }.first)
        let updates = response.sectionUpdateCount
        let measurements = response.sectionMeasurementCount
        let lineScans = code.longestLineScanCount
        response.setContent(source, theme: light)
        _ = response.height(for: 640)
        XCTAssertEqual(response.sectionUpdateCount, updates + 4)
        XCTAssertEqual(response.sectionMeasurementCount, measurements + 4)
        XCTAssertEqual(code.longestLineScanCount, lineScans)
        let afterTheme = response.sectionMeasurementCount
        _ = response.height(for: 640)
        XCTAssertEqual(response.sectionMeasurementCount, afterTheme)
    }

    /// A long answer of plain paragraphs is cut into bounded prose sections; streaming its
    /// last paragraph must render that paragraph alone and leave the earlier text in place.
    func testLongProseStreamingRendersOnlyTheTail() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let paragraphs = (1...200).map { "Paragraph \($0) with **bold** text and a `code` span that wraps across a line or two." }
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        response.setContent(paragraphs.joined(separator: "\n\n"), theme: theme)
        _ = response.height(for: 640)
        let sections = response.subviews.compactMap { $0 as? AgentResponseProse }
        XCTAssertEqual(sections.count, 9, "200 paragraphs make sections of 24")
        let prose = try XCTUnwrap(sections.last)
        let before = prose.renderCache.renderedBlocks
        let measured = response.sectionMeasurementCount
        let start = Date()
        for token in 1...25 {
            response.setContent(paragraphs.joined(separator: "\n\n") + String(repeating: " more", count: token), theme: theme)
            _ = response.height(for: 640)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(prose.renderCache.renderedBlocks - before, 25, "Each update renders only the growing paragraph")
        XCTAssertEqual(response.sectionMeasurementCount - measured, 25, "Only the growing section is measured again")
        // About 0.1 s on Apple silicon in a debug build; a full re-render of every paragraph took 2 s.
        XCTAssertLessThan(elapsed, 1, "25 updates of a 200-paragraph answer took \(elapsed) s")
        let fresh = AgentResponseView(frame: .zero)
        fresh.isStreaming = true
        fresh.setContent(paragraphs.joined(separator: "\n\n") + String(repeating: " more", count: 25), theme: theme)
        let references = fresh.subviews.compactMap { $0 as? AgentResponseProse }
        XCTAssertEqual(references.count, sections.count)
        for (streamed, reference) in zip(sections, references) {
            XCTAssertTrue(streamed.text.attributedString().isEqual(to: reference.text.attributedString()), "Reused blocks must render exactly as a fresh render")
        }
    }

    /// Cutting prose into sections happens only before a paragraph, where the section gap
    /// is the paragraph gap: the cut text stands exactly where one section would put it.
    func testLongProseSectionsKeepTheSingleSectionGeometry() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: false)
        let blocks = (1...60).map { index -> String in
            index % 7 == 0 ? "## Heading \(index)" : index % 5 == 0 ? "- item \(index)\n- next" : "Paragraph \(index) with words that wrap at a narrow width."
        }.joined(separator: "\n\n")
        let split = AgentResponseView(frame: .zero)
        split.setContent(blocks, theme: theme)
        let parts = AgentResponsePart.partition(AgentResponseParser.parse(blocks))
        XCTAssertEqual(parts.count, 1, "Without splitting, it is one prose section")
        let rendered = AgentRichTextView(frame: .zero)
        guard case .prose(let all, let indents, _) = try XCTUnwrap(parts.first) else { return XCTFail("Expected prose") }
        rendered.setContent(AgentMarkdown.render(all, theme: theme, fileLinks: true, listIndents: indents, rawHTML: true))
        for width: CGFloat in [320, 760] {
            XCTAssertGreaterThan(split.subviews.compactMap { $0 as? AgentResponseProse }.count, 1)
            XCTAssertEqual(split.height(for: width), rendered.height(for: width), accuracy: 1, "At \(width) pt")
        }
    }

    func testOnlyTheChangedParagraphsAreReplaced() {
        let old = NSAttributedString(string: "First\nSecond\nThird")
        XCTAssertEqual(AgentRichTextView.unchangedParagraphs(old, NSAttributedString(string: "First\nSecond\nThird and more")), 13)
        XCTAssertEqual(AgentRichTextView.unchangedParagraphs(old, NSAttributedString(string: "First\nSecond\nThird\nFourth")), 13)
        XCTAssertEqual(AgentRichTextView.unchangedParagraphs(old, NSAttributedString(string: "Other")), 0)
        let restyled = NSMutableAttributedString(string: "First\nSecond\nThird more")
        restyled.addAttribute(.foregroundColor, value: NSColor.red, range: NSRange(location: 0, length: 2))
        XCTAssertEqual(AgentRichTextView.unchangedParagraphs(old, restyled), 0, "Changed attributes in the prefix replace everything")
    }

    func testTextScaleSizesConversationText() throws {
        _ = NSApplication.shared
        defer { AgentTextScale.set(1) }
        let theme = AgentTheme(systemIsDark: true)
        let normal = AgentMarkdown.render(AgentMarkdown.blocks("Body"), theme: theme)
        XCTAssertTrue(AgentTextScale.step(larger: true))
        let larger = AgentMarkdown.render(AgentMarkdown.blocks("Body"), theme: theme)
        let normalSize = try XCTUnwrap(normal.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize
        let largerSize = try XCTUnwrap(larger.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize
        XCTAssertGreaterThan(largerSize, normalSize)
        AgentTextScale.set(AgentTextScale.steps.last ?? 1)
        XCTAssertFalse(AgentTextScale.step(larger: true), "The scale stops at its largest step")
    }

    /// A long streamed answer of mixed Markdown, the workload profiled for parse cost
    /// against layout and drawing: 24 sections, each a heading, two paragraphs with
    /// emphasis, code spans and reference links, a five-item list, a 12-line Swift fence
    /// and a 6-row table, with every reference defined at the end (about 35 KB).
    static func longStreamedWorkload() -> String {
        var parts: [String] = []
        for section in 1...24 {
            parts.append("## Section \(section): measured work")
            parts.append("This paragraph explains step \(section) with **bold**, *emphasis*, `inline code`, and a [reference link][ref\(section)] "
                + "that resolves only once its definition, at the very end, arrives. It is long enough to wrap across several lines.")
            parts.append((1...5).map { "- Item \($0) of section \(section) with `code` and a [link](https://example.com/\(section)/\($0))" }
                .joined(separator: "\n"))
            parts.append("```swift\n" + (1...12).map { "let value\($0) = compute(\(section), \($0)) // line \($0)" }.joined(separator: "\n") + "\n```")
            parts.append("| Name | Value | Notes |\n| --- | --- | --- |\n"
                + (1...6).map { "| row \($0) | \($0 * section) | note for **\($0)** |" }.joined(separator: "\n"))
            parts.append("A closing paragraph for section \(section), with a footnote-free summary and ~~struck~~ text.")
        }
        parts.append((1...24).map { "[ref\($0)]: https://example.com/reference/\($0)" }.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }

    /// T7: profiles the response surface on a long streamed answer, timing the parse
    /// (tail hold-back, block parse, tail repair, references and footnotes) separately
    /// from building sections, layout and drawing, for identical cumulative updates.
    ///
    /// Recorded November 2026 on an Apple silicon Mac, 34,924 bytes in 175 cumulative
    /// updates of 200 bytes (the server publishes at most one update per 50 ms), 640 pt wide:
    ///
    /// | Build   | Parse total / p95 / last | Build sections | Layout total / p95 | Draw total / p95 |
    /// | ------- | ------------------------ | -------------- | ------------------ | ---------------- |
    /// | debug   | 967 ms / 10.1 / 12.0 ms  | 1,263 ms       | 1,637 / 12.9 ms    | 1,618 / 14.1 ms  |
    /// | release | 425 ms / 4.4 / 5.6 ms    | 912 ms         | 1,530 / 12.2 ms    | 1,554 / 13.8 ms  |
    ///
    /// Parsing is about a tenth of each update in release and grows linearly with the
    /// answer; layout and drawing dominate. The one costly update is the last, where the
    /// reference definitions arrive and every paragraph citing them renders again
    /// (88 ms building, 68 ms layout in release), which is section work, not parsing. The
    /// parser doesn't stall the main thread, so it is kept as it is; this test guards that
    /// measured result and that late definitions resolve like a nonstreamed render.
    func testLongStreamedResponseParsingStaysASmallShareOfLayoutAndDrawing() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let source = Self.longStreamedWorkload()
        let bytes = Array(source.utf8)
        let chunk = 200
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 640, height: 600))
        response.isStreaming = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 600), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView?.addSubview(response)
        var parse: [Double] = [], apply: [Double] = [], layout: [Double] = [], draw: [Double] = []
        func time(_ work: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            work()
            return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        }
        var end = 0
        while end < bytes.count {
            end = min(bytes.count, end + chunk)
            let prefix = String(decoding: bytes[..<end], as: UTF8.self)
            // The parse phase exactly as `setContent` runs it.
            parse.append(time {
                let held = AgentStreamingCompletion.holdingBackAmbiguousTail(prefix)
                let blocks = AgentStreamingCompletion.completingLastBlock(AgentResponseParser.parse(held))
                _ = AgentMarkdownReferences.collect(blocks, parseRawHTML: true)
                _ = AgentMarkdownFootnotes.prepare(blocks, parseRawHTML: true)
            })
            apply.append(time { response.setContent(prefix, theme: theme) } - (parse.last ?? 0))
            layout.append(time {
                let height = response.height(for: 640)
                response.frame.size.height = height
                response.layoutSubtreeIfNeeded()
            })
            // The visible tail, as the transcript draws it while following the stream.
            let visible = NSRect(x: 0, y: max(0, response.frame.height - 600), width: 640, height: min(600, response.frame.height))
            draw.append(time {
                guard let rep = response.bitmapImageRepForCachingDisplay(in: visible) else { return }
                response.cacheDisplay(in: visible, to: rep)
            })
        }
        func summary(_ values: [Double]) -> String {
            let sorted = values.sorted()
            return String(format: "total %.0f ms, last %.2f ms, p95 %.2f ms, max %.2f ms", values.reduce(0, +), values.last ?? 0,
                          sorted[Int(Double(sorted.count - 1) * 0.95)], sorted.last ?? 0)
        }
        let report = """
        T7 workload: \(bytes.count) bytes in \(parse.count) updates of \(chunk) bytes, 640 pt wide
          parse:  \(summary(parse))
          build:  \(summary(apply))
          layout: \(summary(layout))
          draw:   \(summary(draw))
        """
        print(report)
        XCTContext.runActivity(named: report) { _ in }
        // The finished answer resolves the late references like a nonstreamed render.
        response.isStreaming = false
        response.setContent(source, theme: theme)
        _ = response.height(for: 640)
        let fresh = AgentResponseView(frame: .zero)
        fresh.setContent(source, theme: theme)
        _ = fresh.height(for: 640)
        XCTAssertEqual(response.textViews.map(\.string), fresh.textViews.map(\.string))
        func links(_ view: AgentResponseView) -> [String] {
            view.textViews.flatMap { text -> [String] in
                guard let storage = text.textStorage else { return [] }
                var found: [String] = []
                storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
                    if let value { found.append("\(value)") }
                }
                return found
            }
        }
        XCTAssertEqual(links(response), links(fresh), "Late reference definitions resolve in blocks that streamed before them")
        XCTAssertTrue(links(response).contains("https://example.com/reference/1"))
        // Parsing the whole answer stays well inside the 50 ms between published updates at
        // the end of the stream, and a minority of the work the updates do.
        let lastParse = parse.suffix(10).reduce(0, +) / 10
        XCTAssertLessThan(lastParse, 50, report)
        XCTAssertLessThan(parse.reduce(0, +), (apply.reduce(0, +) + layout.reduce(0, +) + draw.reduce(0, +)) / 2, report)
    }

    func testCheckpointedStreamingParserMatchesFreshParseAndOnlyParsesTail() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let workload = Self.longStreamedWorkload() + "\n\nA note with a footnote[^1].\n\n[^1]: Footnote body."
        let bytes = Array(workload.utf8)
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true

        var end = 0
        var maxTailBytes = 0
        while end < bytes.count {
            end = min(bytes.count, end + 200)
            let prefix = String(decoding: bytes[..<end], as: UTF8.self)
            response.setContent(prefix, theme: theme)
            if response.streamingTailParseCount > 0 {
                maxTailBytes = max(maxTailBytes, response.streamingLastTailBytes)
            }
        }
        XCTAssertGreaterThan(response.streamingTailParseCount, 50, "Long streams must reuse committed block checkpoints")
        XCTAssertLessThan(maxTailBytes, bytes.count / 4, "Checkpointed tail should stay a small fraction of the full document")

        response.isStreaming = false
        response.setContent(workload, theme: theme)
        _ = response.height(for: 640)

        let fresh = AgentResponseView(frame: .zero)
        fresh.setContent(workload, theme: theme)
        _ = fresh.height(for: 640)
        XCTAssertEqual(response.sectionViews.map(\.part), fresh.sectionViews.map(\.part),
                       "Checkpointed streaming sections must match a fresh parse block-for-block")
        XCTAssertEqual(response.textViews.map(\.string), fresh.textViews.map(\.string))
        for (streamed, reference) in zip(response.sectionViews, fresh.sectionViews) {
            if let prose = streamed as? AgentResponseProse, let ref = reference as? AgentResponseProse {
                XCTAssertTrue(prose.text.attributedString().isEqual(to: ref.text.attributedString()),
                              "Checkpointed streaming prose must match a fresh render exactly")
            } else if let code = streamed as? AgentResponseCode, let ref = reference as? AgentResponseCode {
                XCTAssertTrue(code.text.attributedString().isEqual(to: ref.text.attributedString()),
                              "Checkpointed streaming code must match a fresh render exactly")
            }
        }

        // Replacing the prefix resets the checkpoint cleanly.
        response.isStreaming = true
        response.setContent("Brand new response", theme: theme)
        response.isStreaming = false
        response.setContent("Brand new response", theme: theme)
        XCTAssertEqual(response.textViews.map(\.string), ["Brand new response"])
    }

    func testCheckpointedStreamingParserMatchesFreshParseForEveryStreamedPrefix() {
        let tricky = """
        Intro with a [late][r1] link and [another][R2].

        - one
        - two

        - three, after a blank, makes the list loose

        Paragraph between lists.

        $$
        x = 1

        Text after an unclosed math opener.

        <details>
        <summary>More</summary>

        Inside details

        </details>

        | a | b |
        | - | - |
        | 1 | 2 |

        Setext
        ===

        1. first

           continued, indented

        2. second

        <pre>
        code

        </pre>

        ~~~
        tilde

        ```
        ~~~

        [^1]: A footnote
            continued

            more

        Back to text.[^1]

        [r1]: https://example.com/late
        [R2]: <https://example.com/second> "Title"

        """
        for rawHTML in [true, false] {
            let streamed = AgentStreamingParser()
            var prefix = ""
            for character in tricky {
                prefix.append(character)
                let resumed = streamed.parse(prefix, isStreaming: true, parseRawHTML: rawHTML)
                let fresh = AgentStreamingParser().parse(prefix, isStreaming: true, parseRawHTML: rawHTML)
                guard resumed.blocks == fresh.blocks, resumed.references == fresh.references else {
                    return XCTFail("Checkpointed parse differs at \(prefix.count) characters (raw HTML \(rawHTML)): \(prefix.suffix(60).debugDescription)")
                }
            }
            XCTAssertGreaterThan(streamed.tailParseCount, 0, "Finished blocks are reused")
            let finished = streamed.parse(tricky, isStreaming: false, parseRawHTML: rawHTML)
            let reference = AgentStreamingParser().parse(tricky, isStreaming: false, parseRawHTML: rawHTML)
            XCTAssertEqual(finished.blocks, reference.blocks)
            XCTAssertEqual(finished.references, reference.references)
        }
    }

    /// Property: however a message arrives, in chunks of any size, every streamed state
    /// matches a fresh streaming parse of the same text, and the finished message matches a
    /// fresh parse of the whole.
    func testStreamingInAnyChunkSizesThenFinishingMatchesAFreshParse() {
        let corpus = [
            "<pre>\na\n\nb\n</pre>\n\nAfter the block.\n",
            "Intro\n\n<pre><code class=\"language-swift\">let a = 1\n\nlet b = 2\n</code></pre>\n\nTail\n",
            "<table>\n<tr><th>A</th><th>B</th></tr>\n\n<tr><td>1</td><td>2</td></tr>\n</table>\n\nNext paragraph\n",
            "<table>\n<tr><td>never closed</td></tr>\n\nText that follows\n\nMore text\n",
            "# Title\n\nSome **bold** and `code`.\n\n- a\n- b\n\n  continued\n\n1. one\n2. two\n\n> quote\n> more\n\nEnd.\n",
            "```swift\nlet x = 1\n\nlet y = 2\n```\n\nAfter code\n\n~~~\nraw\n\n~~~\n",
            "Para with [ref][r].\n\n| a | b |\n| - | - |\n| 1 | 2 |\n\n[r]: https://example.com\n\nLast.\n",
            "<details>\n<summary>More</summary>\n\nInside\n\n</details>\n\nOutside\n",
            "Text $x^2$ and\n\n$$\na = b\n$$\n\nDone[^1].\n\n[^1]: Note\n",
            "<p>html paragraph</p>\n\n<pre>\nfirst\n\n\nsecond\n</pre>\n<pre>\nagain\n\nend\n</pre>\n\nTrailing\n",
            "> Note: a quote\ncontinued lazily\n> and quoted again\n\n- > 25 ms p95\n- >= 2 retries\n\nAfter.\n",
            "**注意：**这是重要的\n中文\n中文\n\n- مرحبا بالعالم\n- [ ] עברית\n\n> اقتباس\n",
            "Edit src/__tests__/a_b.ts and pkg/__init__.py, then call __init__().\n\n```console\n$ npm test\nok\n```\n",
            "```mermaid\nerDiagram\n  CUSTOMER ||--o{ ORDER : places\n```\n\n```mermaid\nmindmap\n  root((Plan))\n    Build\n```\n\nDone.\n",
            "```js\nconst re = /[\"']/g; const s = `a ${b} c`;\n```\n\n```ansi\n\u{1B}[31mFAIL\u{1B}[0m\n```\n",
        ]
        var seed: UInt64 = 0x9E3779B97F4A7C15
        func nextChunk() -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int(seed >> 59) + 1
        }
        for source in corpus {
            for rawHTML in [true, false] {
                for _ in 0..<4 {
                    let streamed = AgentStreamingParser()
                    let characters = Array(source)
                    var end = 0
                    while end < characters.count {
                        end = min(characters.count, end + nextChunk())
                        let prefix = String(characters[..<end])
                        let resumed = streamed.parse(prefix, isStreaming: true, parseRawHTML: rawHTML)
                        let fresh = AgentStreamingParser().parse(prefix, isStreaming: true, parseRawHTML: rawHTML)
                        guard resumed.blocks == fresh.blocks else {
                            return XCTFail("Streamed parse differs at \(end) characters (raw HTML \(rawHTML)): \(prefix.debugDescription)")
                        }
                    }
                    let finished = streamed.parse(source, isStreaming: false, parseRawHTML: rawHTML)
                    let whole = AgentResponseParser.parse(source, parseRawHTML: rawHTML)
                    let reference = AgentStreamingParser().parse(source, isStreaming: false, parseRawHTML: rawHTML)
                    XCTAssertEqual(finished.blocks, reference.blocks, source.debugDescription)
                    XCTAssertEqual(finished.references, reference.references)
                    if !source.contains("[^1]") { XCTAssertEqual(finished.blocks, whole, source.debugDescription) }
                }
            }
        }
        // The case that used to keep two paragraphs and stray tags after the stream ended.
        let response = AgentStreamingParser()
        _ = response.parse("<pre>\na\n\nb\n", isStreaming: true, parseRawHTML: true)
        _ = response.parse("<pre>\na\n\nb\nc\n", isStreaming: true, parseRawHTML: true)
        XCTAssertEqual(response.parse("<pre>\na\n\nb\nc\n</pre>", isStreaming: false, parseRawHTML: true).blocks,
                       [.code("", "a\n\nb\nc\n")])
    }

    /// A stray `<table` opener that never closes must not hold every later block uncommitted.
    func testUnclosedHTMLOpenerStopsHoldingCommitsAfterABudget() {
        let body = (0..<300).map { "Paragraph \($0)." }.joined(separator: "\n\n")
        for opener in ["<table>", "<pre> keeps whitespace"] {
            let source = "Intro\n\n\(opener)\n\n" + body + "\n"
            let parsed = AgentResponseParser.parseForStreaming(source, parseRawHTML: true, lineOffset: 0, captureCommit: true)
            XCTAssertGreaterThan(parsed.commitLine ?? 0, 300, "Commits resume well before the end of the message")
            let streamed = AgentStreamingParser()
            _ = streamed.parse(source, isStreaming: true, parseRawHTML: true)
            let finished = streamed.parse(source, isStreaming: false, parseRawHTML: true)
            XCTAssertEqual(finished.blocks, AgentResponseParser.parse(source, parseRawHTML: true))
        }
    }

    func testStreamingCodeBlockUpdatesTailIncrementallyAndMatchesFreshRender() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let lines = [
            "func demo(items: [Int]) -> Int {",
            "    /* start a multiline",
            "       comment that spans lines */",
            "    var total = 0",
            "    for item in items {",
            "        total += item * 2 // inline comment",
            "    }",
            "    let veryLongAppendedLine = \"This line is deliberately much wider than every earlier line in the code block so unwrapped width must grow.\"",
            "    return total + veryLongAppendedLine.count",
            "}",
        ]
        let response = AgentResponseView(frame: .zero)
        response.isStreaming = true
        var accumulated = "```swift\n" + lines[0] + "\n"
        response.setContent(accumulated, theme: theme)
        _ = response.height(for: 480)
        let code = try XCTUnwrap(response.subviews.compactMap { $0 as? AgentResponseCode }.first)
        code.setWrapped(false)
        _ = response.height(for: 480)
        let initialScans = code.longestLineScanCount
        let initialWidth = code.text.frame.width
        code.text.setSelectedRange(NSRange(location: 0, length: 4))

        for line in lines.dropFirst() {
            accumulated += line + "\n"
            response.setContent(accumulated, theme: theme)
            _ = response.height(for: 480)
        }
        XCTAssertEqual(code.incrementalUpdateCount, lines.count - 1,
                       "Each append-only code chunk should take the incremental tail path")
        XCTAssertEqual(code.longestLineScanCount, initialScans,
                       "Appending lines must update longestCodeWidth incrementally without rescanning earlier lines")
        XCTAssertEqual(code.text.selectedRange(), NSRange(location: 0, length: 4))
        XCTAssertGreaterThan(code.text.frame.width, initialWidth,
                             "Unwrapped code width must grow when a longer line streams in")

        accumulated += "```\n"
        response.isStreaming = false
        response.setContent(accumulated, theme: theme)
        _ = response.height(for: 480)

        let fresh = AgentResponseView(frame: .zero)
        fresh.setContent(accumulated, theme: theme)
        let freshCode = try XCTUnwrap(fresh.subviews.compactMap { $0 as? AgentResponseCode }.first)
        freshCode.setWrapped(false)
        _ = fresh.height(for: 480)

        XCTAssertTrue(code.text.attributedString().isEqual(to: freshCode.text.attributedString()),
                      "Incrementally highlighted code must match a fresh render attribute-for-attribute")
        XCTAssertEqual(code.text.frame.width, freshCode.text.frame.width, accuracy: 0.5)
    }

    func testTokenFadeTracksStreamedAppendsWithoutMutatingTextStorage() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        response.isStreaming = true
        response.setContent("Hello", theme: theme)
        let prose = try XCTUnwrap(response.subviews.compactMap { $0 as? AgentResponseProse }.first)
        response.setContent("Hello world", theme: theme)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            XCTAssertTrue(prose.text.hasActiveTokenFades, "Streamed appends should schedule a token fade")
        }

        // Token fades draw at render time and must never alter NSTextStorage attributes.
        let fresh = AgentResponseView(frame: .zero)
        fresh.setContent("Hello world", theme: theme)
        let freshProse = try XCTUnwrap(fresh.subviews.compactMap { $0 as? AgentResponseProse }.first)
        XCTAssertTrue(prose.text.attributedString().isEqual(to: freshProse.text.attributedString()))

        // Non-streaming updates do not schedule token fades.
        XCTAssertFalse(freshProse.text.hasActiveTokenFades)
    }

    /// Laying out a line must cost O(line), not O(document): a long, highlighted, wrapped
    /// code block once took seconds because every line fragment walked every attribute run.
    func testLongWrappedHighlightedCodeBlockLaysOutInLinearTime() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let lines = (1...2_000).map { index in
            "    let value\(index) = compute(\"item \(index)\", factor: \(index) * 3.5) // wraps in a narrow inspector column"
        }
        let response = AgentResponseView(frame: .zero)
        response.setContent("```swift\n" + lines.joined(separator: "\n") + "\n```", theme: theme)
        let code = try XCTUnwrap(response.subviews.compactMap { $0 as? AgentResponseCode }.first)
        // A block this long is highlighted in the background; lay it out with its colors' many runs.
        let deadline = Date().addingTimeInterval(10)
        while code.pendingHighlight, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertFalse(code.pendingHighlight)
        let start = Date()
        _ = response.height(for: 280)
        let elapsed = Date().timeIntervalSince(start)
        let manager = try XCTUnwrap(code.text.layoutManager), container = try XCTUnwrap(code.text.textContainer)
        XCTAssertGreaterThan(manager.usedRect(for: container).height, 2_000 * 2 * 17, "Every line wraps at least once")
        // About 0.3 s on Apple silicon in a debug build; whole-document attribute lookups per line took 21 s.
        XCTAssertLessThan(elapsed, 4, "Laying out 2,000 wrapped code lines at 280 pt took \(elapsed) s")
    }
}
