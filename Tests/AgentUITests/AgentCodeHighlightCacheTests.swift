import AppKit
import XCTest
@testable import AgentUI

/// Long code blocks are highlighted off the main thread and kept, so mounting one never
/// stalls scrolling and mounting it again does not tokenize it again.
@MainActor
final class AgentCodeHighlightCacheTests: XCTestCase {
    private let theme = AgentTheme(systemIsDark: true)
    private let long = "```swift\n" + (1...1_200).map { "let value\($0) = compute(\($0)) // note \($0)" }.joined(separator: "\n") + "\n```"

    private func code(_ response: AgentResponseView) throws -> AgentResponseCode {
        try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
    }

    private func waitForColors(_ code: AgentResponseCode) {
        let deadline = Date().addingTimeInterval(10)
        while code.pendingHighlight, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    }

    private func color(_ code: AgentResponseCode, of word: String) -> NSColor? {
        let range = (code.text.string as NSString).range(of: word)
        return code.text.textStorage?.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
    }

    func testLongBlocksShowPlainThenColoredAndMatchASynchronousRender() throws {
        _ = NSApplication.shared
        let unique = long.replacingOccurrences(of: "// note", with: "// \(UUID().uuidString)")
        let response = AgentResponseView(frame: .zero)
        _ = response.height(for: 640)
        response.setContent("Intro", theme: theme)
        response.setContent("Intro\n\n" + unique, theme: theme)
        let block = try code(response)
        XCTAssertTrue(block.pendingHighlight, "A long finished block is highlighted in the background")
        XCTAssertEqual(color(block, of: "let"), theme.fg, "It shows plain meanwhile")
        let height = response.height(for: 640)
        XCTAssertGreaterThan(height, 0)
        var changed = 0
        response.onHeightChanged = { changed += 1 }
        waitForColors(block)
        XCTAssertFalse(block.pendingHighlight)
        XCTAssertNotEqual(color(block, of: "let"), theme.fg, "Keywords are colored once ready")
        XCTAssertEqual(changed, 1, "The row measures again once")

        let short = AgentResponseView(frame: .zero)
        short.setContent("```swift\nlet a = 1\n```", theme: theme)
        XCTAssertFalse(try code(short).pendingHighlight, "Short blocks are highlighted at once")
        XCTAssertNotEqual(color(try code(short), of: "let"), theme.fg)
    }

    func testRemountingALongBlockReusesItsHighlighting() throws {
        _ = NSApplication.shared
        let first = AgentResponseView(frame: .zero)
        first.setContent(long, theme: theme)
        let block = try code(first)
        waitForColors(block)
        let made = AgentCodeHighlightCache.shared.highlightCount
        let again = AgentResponseView(frame: .zero)
        again.setContent(long, theme: theme)
        let remounted = try code(again)
        XCTAssertFalse(remounted.pendingHighlight, "A block seen before is colored from the cache at once")
        XCTAssertEqual(AgentCodeHighlightCache.shared.highlightCount, made)
        XCTAssertTrue(remounted.text.attributedString().isEqual(to: block.text.attributedString()))
    }

    func testCacheKeepsTheMostRecentlyUsedBlocks() {
        let cache = AgentCodeHighlightCache(capacity: 2)
        _ = cache.highlightNow("a", language: .swift)
        _ = cache.highlightNow("b", language: .swift)
        _ = cache.highlightNow("a", language: .swift)
        _ = cache.highlightNow("c", language: .swift)
        XCTAssertNotNil(cache.snapshot("a", language: .swift))
        XCTAssertNil(cache.snapshot("b", language: .swift))
        XCTAssertNil(cache.snapshot("a", language: .python), "The language is part of the key")
        XCTAssertEqual(cache.highlightCount, 3)
    }
}
