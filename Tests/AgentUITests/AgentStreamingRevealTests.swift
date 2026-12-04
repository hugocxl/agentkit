import AppKit
import AgentCore
import XCTest
@testable import AgentUI

/// Streamed text arrives in chunks about 80 ms apart. Each chunk's words fade in one after
/// another over that time, so the text reads as a steady reveal instead of popping in a
/// sentence at a time, without holding any text back.
@MainActor
final class AgentStreamingRevealTests: XCTestCase {
    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    func testWordGroupsKeepTheSpaceAfterEachWordAndCapTheirCount() {
        let text = "one two  three\nfour" as NSString
        let words = AgentRichTextView.revealWordGroups(in: text, range: NSRange(location: 0, length: text.length), limit: 24)
        XCTAssertEqual(words.map { text.substring(with: $0) }, ["one ", "two  ", "three\n", "four"])
        let suffix = AgentRichTextView.revealWordGroups(in: text, range: NSRange(location: 5, length: text.length - 5), limit: 24)
        XCTAssertEqual(suffix.map { text.substring(with: $0) }, ["wo  ", "three\n", "four"])
        let long = (1...100).map { "w\($0)" }.joined(separator: " ") as NSString
        let groups = AgentRichTextView.revealWordGroups(in: long, range: NSRange(location: 0, length: long.length), limit: 24)
        XCTAssertLessThanOrEqual(groups.count, 24)
        XCTAssertEqual(groups.first?.location, 0)
        XCTAssertEqual(groups.last.map(NSMaxRange), long.length, "Groups cover the whole range")
        for (previous, next) in zip(groups, groups.dropFirst()) { XCTAssertEqual(NSMaxRange(previous), next.location) }
    }

    func testAChunksWordsFadeInOneAfterAnother() throws {
        try XCTSkipIf(reducesMotion, "Reduce Motion shows streamed text without fading")
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        response.isStreaming = true
        response.setContent("Hello", theme: theme)
        let prose = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseProse }.first)
        response.setContent("Hello brave new world", theme: theme)
        let spans = prose.text.tokenFadeSpans.filter { $0.range.location >= 5 }
        let text = prose.text.string as NSString
        XCTAssertEqual(spans.map { text.substring(with: $0.range) }, [" brave ", "new ", "world"])
        let starts = spans.map(\.start)
        XCTAssertEqual(starts, starts.sorted())
        XCTAssertLessThan(try XCTUnwrap(starts.first), try XCTUnwrap(starts.last), "Later words start later")
        XCTAssertLessThanOrEqual(try XCTUnwrap(starts.last) - (starts.first ?? 0), 0.1 + 1e-6,
                                 "A chunk is revealed before the next one is due")
    }

    func testFinishingTheMessageShowsEveryWordAtOnce() throws {
        try XCTSkipIf(reducesMotion, "Reduce Motion shows streamed text without fading")
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: false)
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        response.isStreaming = true
        response.setContent("Start", theme: theme)
        response.setContent("Start of a reply\n\n```swift\nlet a = 1\n", theme: theme)
        let prose = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseProse }.first)
        let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        response.setContent("Start of a reply\n\n```swift\nlet a = 1\nlet b = 2\n", theme: theme)
        XCTAssertTrue(prose.text.hasActiveTokenFades)
        XCTAssertTrue(code.text.hasActiveTokenFades, "Code fades in like prose")
        response.isStreaming = false
        XCTAssertFalse(prose.text.hasActiveTokenFades, "The finished message does not wait for a fade")
        XCTAssertFalse(code.text.hasActiveTokenFades)
    }

    /// A row mounted in the middle of a long stream shows its text as one fade, not a
    /// slow wave through thousands of characters.
    func testALongCatchUpFadesAsOne() throws {
        try XCTSkipIf(reducesMotion, "Reduce Motion shows streamed text without fading")
        _ = NSApplication.shared
        let response = AgentResponseView(frame: NSRect(x: 0, y: 0, width: 480, height: 200))
        response.isStreaming = true
        response.setContent(String(repeating: "word ", count: 600), theme: AgentTheme(systemIsDark: true))
        let prose = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseProse }.first)
        XCTAssertEqual(prose.text.tokenFadeSpans.count, 1)
    }
}
