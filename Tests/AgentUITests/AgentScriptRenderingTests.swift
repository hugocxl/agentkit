import AppKit
import XCTest
@testable import AgentUI

/// Text in scripts the CommonMark rules were not written for: Chinese and Japanese emphasis
/// and line breaks, and right-to-left paragraphs with their list and quote decorations.
@MainActor
final class AgentScriptRenderingTests: XCTestCase {
    private let theme = AgentTheme(systemIsDark: false)

    private func inline(_ source: String) -> NSAttributedString {
        AgentMarkdown.inline(source, theme: theme, rawHTML: true)
    }

    private func isBold(_ text: NSAttributedString, _ substring: String) -> Bool {
        let range = (text.string as NSString).range(of: substring)
        guard range.location != NSNotFound, let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont,
              let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
              let weight = traits[.weight] as? NSNumber else { return false }
        return weight.doubleValue >= NSFont.Weight.medium.rawValue
    }

    private func isItalic(_ text: NSAttributedString, _ substring: String) -> Bool {
        let range = (text.string as NSString).range(of: substring)
        guard range.location != NSNotFound, let font = text.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return false }
        return font.fontDescriptor.symbolicTraits.contains(.italic)
    }

    // MARK: CJK

    func testStrongEmphasisNextToFullWidthPunctuationApplies() {
        for (source, plain, bold) in [
            ("**注意：**这是重要的", "注意：这是重要的", "注意："),
            ("**「重要」**です", "「重要」です", "「重要」"),
            ("これは**「重要」**な点です。", "これは「重要」な点です。", "「重要」"),
            ("**중요:**한국어", "중요:한국어", "중요:"),
        ] {
            let text = inline(source)
            XCTAssertEqual(text.string, plain, source)
            XCTAssertTrue(isBold(text, bold), source)
        }
        let italic = inline("这是*「斜体」*文字")
        XCTAssertEqual(italic.string, "这是「斜体」文字")
        XCTAssertTrue(isItalic(italic, "「斜体」"))
    }

    func testRelaxedEmphasisLeavesOtherAsterisksAlone() {
        XCTAssertEqual(inline("`**注意：**这`").string, "**注意：**这", "Code keeps its asterisks")
        XCTAssertEqual(inline("\\*\\*注意：\\*\\*这").string, "**注意：**这", "Escaped asterisks stay literal")
        XCTAssertEqual(inline("2 * 3 = 6 and 4 * 5").string, "2 * 3 = 6 and 4 * 5")
        XCTAssertEqual(inline("**a** and **b**").string, "a and b")
        XCTAssertEqual(inline("注意 ** 这").string, "注意 ** 这", "Spaced asterisks are not emphasis")
    }

    func testSoftBreaksBetweenChineseOrJapaneseJoinWithoutASpace() {
        XCTAssertEqual(inline("中文\n中文").string, "中文中文")
        XCTAssertEqual(inline("日本語の文。\n次の文").string, "日本語の文。次の文")
        XCTAssertEqual(inline("English\nwords").string, "English words")
        XCTAssertEqual(inline("中文\nEnglish").string, "中文 English")
        XCTAssertEqual(inline("한국어\n한국어").string, "한국어 한국어", "Korean is written with spaces")
    }

    // MARK: Right to left

    private func render(_ source: String) -> NSAttributedString {
        AgentMarkdown.render(AgentResponseParser.parse(source), theme: theme, rawHTML: true)
    }

    private func direction(_ text: NSAttributedString, at index: Int = 0) -> NSWritingDirection? {
        (text.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)?.baseWritingDirection
    }

    func testEachParagraphTakesTheDirectionOfItsFirstLetter() {
        let text = render("مرحبا بالعالم\n\nHello world\n\n- **שלום** עולם\n- English item with עברית\n\n1. ١٢ مرحبا")
        let string = text.string as NSString
        XCTAssertEqual(direction(text, at: string.range(of: "مرحبا بالعالم").location), .rightToLeft)
        XCTAssertEqual(direction(text, at: string.range(of: "Hello").location), .natural)
        XCTAssertEqual(direction(text, at: string.range(of: "שלום").location), .rightToLeft, "Markers and emphasis are not letters")
        XCTAssertEqual(direction(text, at: string.range(of: "English item").location), .natural)
        XCTAssertEqual(direction(text, at: string.range(of: "مرحبا", options: .backwards).location), .rightToLeft, "Digits are not strong")
        XCTAssertEqual(direction(render("<p dir=\"ltr\">مرحبا</p>")), .leftToRight, "An explicit direction wins")
    }

    func testRightToLeftListItemsStartFromTheRight() throws {
        _ = NSApplication.shared
        let view = AgentRichTextView(frame: .zero)
        view.setContent(render("- مرحبا بالعالم\n- عنصر ثان"))
        _ = view.height(for: 400)
        let manager = try XCTUnwrap(view.layoutManager)
        // The tab after the marker ends where the text starts: the marker's indent from the right.
        let tab = (view.string as NSString).range(of: "\t").location
        let start = manager.location(forGlyphAt: manager.glyphIndexForCharacter(at: tab)).x
        XCTAssertEqual(start, 380, accuracy: 0.5, "The item's text starts at the right, inside its marker's indent")
        let english = AgentRichTextView(frame: .zero)
        english.setContent(render("- hello"))
        _ = english.height(for: 400)
        let item = (english.string as NSString).range(of: "hello").location
        XCTAssertEqual(try XCTUnwrap(english.layoutManager).location(forGlyphAt: item).x, 20, accuracy: 0.5, "Left-to-right items are unchanged")
    }

    func testRightToLeftQuotesAndRichListItemsMirrorTheirDecorations() throws {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        response.setContent("> اقتباس باللغة العربية\n\n1. خطوة أولى\n\n   ```sh\n   ls\n   ```\n\n> An English quote", theme: theme)
        let height = response.height(for: 400)
        response.frame = NSRect(x: 0, y: 0, width: 400, height: height)
        response.layoutSubtreeIfNeeded()
        let containers = response.sectionViews.compactMap { $0 as? AgentResponseContainer }
        XCTAssertEqual(containers.count, 3)
        XCTAssertEqual(containers[0].response.frame.minX, 0, "The quote's rule and indent are on the right")
        XCTAssertLessThan(containers[0].response.frame.maxX, 400)
        XCTAssertEqual(containers[1].response.frame.minX, 0, "So are the list item's")
        XCTAssertGreaterThan(containers[2].response.frame.minX, 0, "A left-to-right quote is unchanged")
    }
}
