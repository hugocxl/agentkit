import AppKit
import XCTest
@testable import AgentUI

/// A compact CommonMark and GFM corpus of what agent answers actually contain: the text a
/// reader sees (and copies) for each case, and the blocks it is read as.
@MainActor
final class AgentMarkdownConformanceTests: XCTestCase {
    private let theme = AgentTheme(systemIsDark: false)

    /// The text of `markdown` as the transcript shows it, sections joined as copied.
    private func text(_ markdown: String) -> String {
        _ = NSApplication.shared
        return AgentMessageTextMap.render(markdown, theme: theme).plainText
    }

    private func views(_ markdown: String) -> [AgentRichTextView] {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        response.setContent(markdown, theme: theme)
        _ = response.height(for: 600)
        return response.textViews
    }

    private func attribute(_ key: NSAttributedString.Key, of substring: String, in markdown: String) -> Any? {
        for view in views(markdown) {
            guard let storage = view.textStorage else { continue }
            let range = (storage.string as NSString).range(of: substring)
            if range.location != NSNotFound { return storage.attribute(key, at: range.location, effectiveRange: nil) }
        }
        return nil
    }

    private func isBold(_ substring: String, in markdown: String) -> Bool {
        guard let font = attribute(.font, of: substring, in: markdown) as? NSFont,
              let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
              let weight = traits[.weight] as? NSNumber else { return false }
        return weight.doubleValue >= NSFont.Weight.medium.rawValue
    }

    // MARK: Lists

    func testListsTightLooseNestedAndTasks() {
        XCTAssertEqual(text("- a\n- b\n- c"), "•\ta\n•\tb\n•\tc")
        guard case .list(_, _, _, let tight)? = AgentResponseParser.parse("- a\n- b").first,
              case .list(_, _, _, let loose)? = AgentResponseParser.parse("- a\n\n- b").first else { return XCTFail() }
        XCTAssertEqual(tight?.isLoose, false)
        XCTAssertEqual(loose?.isLoose, true)
        XCTAssertEqual(text("- a\n  - b\n    - c\n      1. d"), "•\ta\n◦\tb\n▪\tc\n1.\td")
        XCTAssertEqual(text("1. a\n1. b\n1. c"), "1.\ta\n2.\tb\n3.\tc", "Repeated numbers count up")
        XCTAssertEqual(text("3. start\n4. next"), "3.\tstart\n4.\tnext", "A list keeps its start")
        XCTAssertEqual(text("1) one\n2) two"), "1.\tone\n2.\ttwo")
        XCTAssertEqual(text("- [ ] todo\n- [x] done\n  - [X] nested"), "☐\ttodo\n☑\tdone\n☑\tnested")
        XCTAssertEqual(text("* one\n+ two"), "•\tone\n•\ttwo")
    }

    func testListItemsHoldingCodeBlocks() {
        let blocks = AgentResponseParser.parse("1. Install:\n\n   ```sh\n   npm i\n   ```\n\n2. Run it")
        guard case .listBlock(_, let body, _, _)? = blocks.first else { return XCTFail("\(blocks)") }
        XCTAssertEqual(body, "Install:\n\n```sh\nnpm i\n```")
        XCTAssertEqual(blocks.count, 2)
        let nested = AgentResponseParser.parse("1. Step\n   - sub with `code`\n     ```py\n     print(1)\n     ```\n2. Next")
        guard case .listBlock(_, let step, _, _)? = nested.first else { return XCTFail("\(nested)") }
        XCTAssertTrue(step.contains("```py\n  print(1)\n  ```"), step)
        XCTAssertTrue(text("- a\n\n  ```js\n  x()\n  ```\n- b").contains("x()"))
    }

    func testComparisonsInListItemsAreNotQuotes() {
        XCTAssertEqual(text("- > 25 ms p95\n- >= 2 retries\n- < 3 MB"), "•\t> 25 ms p95\n•\t>= 2 retries\n•\t< 3 MB")
        guard case .listBlock? = AgentResponseParser.parse("- > A real quote\n- b").first else {
            return XCTFail("A quote inside an item is still a quote")
        }
    }

    // MARK: Blocks

    func testHeadingsAfterListsAndSetext() {
        XCTAssertEqual(AgentResponseParser.parse("- item\n# Heading after list").last, .heading(1, "Heading after list"))
        XCTAssertEqual(text("# Title\n- a\n- b\n## Next\ntext"), "Title\n•\ta\n•\tb\nNext\ntext")
        XCTAssertEqual(AgentResponseParser.parse("Heading\n---\ntext"), [.heading(2, "Heading"), .paragraph("text")])
    }

    func testBlockquotesNestListsAndContinueLazily() {
        XCTAssertEqual(text("> - quoted item\n> - another\n>\n> para"), "•\tquoted item\n•\tanother\npara")
        XCTAssertEqual(text("> 1. one\n> 2. two"), "1.\tone\n2.\ttwo")
        XCTAssertEqual(AgentResponseParser.parse("> Note: this\ncontinues here"), [.quote("Note: this\ncontinues here")])
        XCTAssertEqual(AgentResponseParser.parse("> Note\n\nAfter a blank line"), [.quote("Note"), .paragraph("After a blank line")])
        let listAfter = AgentResponseParser.parse("> Note\n- a list ends it")
        XCTAssertEqual(listAfter.first, .quote("Note"))
        guard case .list(_, "a list ends it", _, _)? = listAfter.last else { return XCTFail("\(listAfter)") }
        XCTAssertEqual(AgentResponseParser.parse("> Note\n# Heading").last, .heading(1, "Heading"))
        XCTAssertEqual(AgentResponseParser.parse("> ```\n> code\nnot code"), [.quote("```\ncode"), .paragraph("not code")],
                       "A fence open in the quote does not continue lazily")
    }

    func testHardBreaksAndEscapes() {
        XCTAssertEqual(text("line one  \nline two\\\nline three"), "line one\nline two\nline three")
        XCTAssertEqual(text("soft\nbreak"), "soft break")
        XCTAssertEqual(text("\\*not emph\\* a\\_b \\# not heading"), "*not emph* a_b # not heading")
        XCTAssertEqual(text("Trailing backslash \\"), "Trailing backslash \\")
    }

    // MARK: Tables

    func testTablesWithInlineCodeEscapedPipesAndAlignment() {
        guard case .table(let headers, let rows, let alignments)? = AgentResponseParser.parse(
            "| a | b | c |\n|:--|--:|:-:|\n| `x \\| y` | a\\|b | **c** |\n| [l](http://x.com) | 2 |").first else { return XCTFail() }
        XCTAssertEqual(headers, ["a", "b", "c"])
        XCTAssertEqual(alignments, [.left, .right, .center])
        XCTAssertEqual(rows, [["`x | y`", "a|b", "**c**"], ["[l](http://x.com)", "2", ""]], "Short rows are padded")
        XCTAssertEqual(AgentResponseParser.parse("| a | b |\n|---|\n| 1 | 2 |").count, 1, "A delimiter row that doesn't match is not a table")
        guard case .paragraph? = AgentResponseParser.parse("| a | b |\n|---|\n| 1 | 2 |").first else { return XCTFail() }
    }

    // MARK: Inline

    func testAutolinksAndURLsWithParenthesesAndUnderscores() {
        let markdown = "Visit https://example.com/x_(y)_z. Then <https://a.b/c?d=e&f=g>, <user@example.com> and [wiki](https://en.wikipedia.org/wiki/Foo_(bar))."
        XCTAssertEqual(text(markdown), "Visit https://example.com/x_(y)_z. Then https://a.b/c?d=e&f=g, user@example.com and wiki.")
        XCTAssertEqual((attribute(.link, of: "https://example.com/x_(y)_z", in: markdown) as? URL)?.absoluteString, "https://example.com/x_(y)_z")
        XCTAssertEqual((attribute(.link, of: "wiki", in: markdown) as? URL)?.absoluteString, "https://en.wikipedia.org/wiki/Foo_(bar)")
        XCTAssertEqual((attribute(.link, of: "user@example.com", in: markdown) as? URL)?.absoluteString, "mailto:user@example.com")
        XCTAssertNil(attribute(.link, of: "main.rs", in: "Edit main.rs now"), "File names are not web hosts")
    }

    func testUnderscoresInIdentifiersAndPathsStayLiteral() {
        XCTAssertEqual(text("call snake_case_name and my_var_name"), "call snake_case_name and my_var_name")
        XCTAssertEqual(text("edit src/__tests__/a_b.ts and pkg/__init__.py"), "edit src/__tests__/a_b.ts and pkg/__init__.py")
        XCTAssertEqual(text("the __init__ method and __main__.py and __name__."), "the __init__ method and __main__.py and __name__.")
        XCTAssertEqual(text("call __init__() first"), "call __init__() first")
        XCTAssertEqual(text("_italic_word_ and __strong__ and _src/a.py_"), "italic_word and strong and src/a.py")
        XCTAssertTrue(isBold("strong", in: "a __strong__ word"), "Real emphasis still applies")
        XCTAssertEqual(text("[src/__init__.py](src/__init__.py)"), "src/__init__.py")
        XCTAssertEqual(text("`a__b__c` and `__init__`"), "a__b__c and __init__")
    }

    func testEmphasisEdgeCases() {
        XCTAssertEqual(text("use *args and **kwargs here"), "use *args and **kwargs here")
        XCTAssertEqual(text("**bold**text and text**bold**"), "boldtext and textbold")
        XCTAssertTrue(isBold("Note:", in: "**Note:** label"))
        XCTAssertEqual(text("~~strike~~ and ~approx and vs~3x"), "strike and ~approx and vs~3x")
        XCTAssertEqual(text("a * b * c"), "a * b * c")
    }

    func testHTMLEntitiesAndFootnotes() {
        XCTAssertEqual(text("&copy; &amp; &lt;tag&gt; &#x41; &mdash;"), "© & <tag> A —")
        XCTAssertEqual(text("`&lt;` stays"), "&lt; stays", "Code keeps entities as written")
        XCTAssertEqual(text("Done.[^note]\n\n[^note]: The note."), "Done.1\n\n1.\n\nThe note. ↩")
        XCTAssertEqual(text("git checkout <branch> and Promise<void>"), "git checkout <branch> and Promise<void>")
    }
}
