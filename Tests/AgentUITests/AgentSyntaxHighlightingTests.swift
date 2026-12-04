import XCTest
@testable import AgentUI

/// Highlighting of the code agents write in answers: fence aliases, JavaScript regular
/// expressions and template literals, and terminal sessions.
import AppKit

final class AgentSyntaxHighlightingTests: XCTestCase {
    /// The text of each token of `kind`.
    private func tokens(_ code: String, _ language: SyntaxLanguage, _ kind: TokenKind) -> [String] {
        let text = code as NSString
        return SyntaxHighlighter.highlight(code, language: language).filter { $0.kind == kind }.map { text.substring(with: $0.range) }
    }

    func testFenceAliasesAgentsUse() {
        let expected: [String: SyntaxLanguage] = [
            "typescriptreact": .tsx, "javascriptreact": .javaScript, "ipython": .python, "starlark": .python,
            "cuda": .cpp, "mssql": .sql, "duckdb": .sql, "jinja2": .html, "erb": .html, "luau": .lua, "ps": .powershell,
            "dotenv": .shell, "console": .console, "shellsession": .console, "sh-session": .console, "terminal": .console,
            "bash": .shell, "zsh": .shell,
        ]
        for (alias, language) in expected { XCTAssertEqual(SyntaxLanguage.forFence(alias), language, alias) }
    }

    func testRegularExpressionLiteralsAreOneTokenAndDoNotOpenStrings() {
        let code = "const quote = /[\"'/]/g; const next = \"done\";"
        XCTAssertEqual(tokens(code, .javaScript, .string), ["/[\"'/]/g", "\"done\""])
        XCTAssertEqual(tokens("if (/^\\d+$/.test(x)) return /a\\/b/i", .typeScript, .string), ["/^\\d+$/", "/a\\/b/i"])
        XCTAssertEqual(tokens("const half = total / 2 / count;", .javaScript, .string), [], "Division is not a pattern")
        XCTAssertEqual(tokens("const r = (a) / b; // c", .javaScript, .comment), ["// c"])
        XCTAssertEqual(tokens("x = a[i] / b[j] / c", .javaScript, .string), [])
    }

    func testTemplateLiteralInterpolationsAreCode() {
        let code = "const s = `Hello ${user.name}, you have ${count + 1} items`;"
        XCTAssertEqual(tokens(code, .javaScript, .string), ["`Hello ", ", you have ", " items`"])
        XCTAssertEqual(tokens(code, .javaScript, .number), ["1"])
        XCTAssertEqual(tokens("`a ${ fn({ b: `inner ${c}` }) } d`", .typeScript, .string), ["`a ", "`inner ", "`", " d`"])
        // A template across lines stays a string, and its interpolations are code there too.
        let multiline = "const t = `line one\nline ${two} three\n`;\nconst after = 'x';"
        XCTAssertEqual(tokens(multiline, .javaScript, .string), ["`line one", "line ", " three", "`", "'x'"])
    }

    @MainActor
    func testCopyDropsEveryTrailingLineBreakButKeepsInteriorOnes() throws {
        let theme = AgentTheme(systemIsDark: true)
        for (body, expected) in [("rm -rf x\r\n", "rm -rf x"), ("a\r\nb\r\n\r\n", "a\r\nb"), ("a\n\nb\n\n", "a\n\nb")] {
            let response = AgentResponseView(frame: .zero)
            response.setContent("```sh\n\(body)```", theme: theme)
            let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
            XCTAssertFalse(code.copiedCode.hasSuffix("\n") || code.copiedCode.hasSuffix("\r") || code.copiedCode.hasSuffix("\r\n"), body.debugDescription)
            XCTAssertEqual(code.copiedCode.replacingOccurrences(of: "\r\n", with: "\n"), expected.replacingOccurrences(of: "\r\n", with: "\n"))
        }
    }

    @MainActor
    func testAnsiFencesShowColorsInsteadOfEscapeCodes() throws {
        let theme = AgentTheme(systemIsDark: true)
        for fence in ["ansi", "console", ""] {
            let response = AgentResponseView(frame: .zero)
            response.setContent("```\(fence)\n\u{1B}[31mFAIL\u{1B}[0m tests/a.test.ts\n\u{1B}[32mPASS\u{1B}[0m b\n```", theme: theme)
            let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
            XCTAssertFalse(code.text.string.contains("\u{1B}"), fence)
            XCTAssertTrue(code.text.string.hasPrefix("FAIL tests/a.test.ts\nPASS b"), fence)
            XCTAssertEqual(code.copiedCode, "FAIL tests/a.test.ts\nPASS b", "Copy takes the text shown")
            let red = try XCTUnwrap(code.text.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
            let plain = try XCTUnwrap(code.text.textStorage?.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? NSColor)
            XCTAssertNotEqual(red, plain, "FAIL keeps its color")
        }
        let swift = AgentResponseView(frame: .zero)
        swift.setContent("```swift\nlet escape = \"\u{1B}[31m\"\n```", theme: theme)
        let code = try XCTUnwrap(swift.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        XCTAssertTrue(code.text.string.contains("\u{1B}"), "Code that writes escape codes shows them")
    }

    func testConsoleHighlightsCommandsAfterPromptsAndLeavesOutputPlain() {
        let session = """
        $ git commit -m "Fix it"
        [main 1a2b3c] Fix it
         1 file changed, 2 insertions(+)
        me@mac:~/src$ echo $HOME \\
          --flag
        # whoami
        root
        """
        let text = session as NSString
        let tokens = SyntaxHighlighter.highlight(session, language: .console)
        let prompts = tokens.filter { $0.kind == .punctuation && $0.range.location == text.lineRange(for: $0.range).location }
            .map { text.substring(with: $0.range) }
        XCTAssertEqual(prompts, ["$ ", "me@mac:~/src$ ", "# "])
        XCTAssertTrue(tokens.contains { $0.kind == .string && text.substring(with: $0.range) == "\"Fix it\"" })
        XCTAssertTrue(tokens.contains { $0.kind == .attribute && text.substring(with: $0.range) == "$HOME" })
        let output = text.range(of: "[main 1a2b3c] Fix it\n 1 file changed, 2 insertions(+)")
        XCTAssertFalse(tokens.contains { NSIntersectionRange($0.range, output).length > 0 }, "Output is plain")
        let continued = text.range(of: "--flag")
        XCTAssertTrue(tokens.contains { NSIntersectionRange($0.range, continued).length > 0 }, "A continued command is still the command")
        XCTAssertFalse(tokens.contains { text.substring(with: $0.range) == "root" })
    }
}
