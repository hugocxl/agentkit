import AppKit
import AgentCore
import XCTest
@testable import AgentUI

/// A long answer's prose is cut into sections for streaming speed. What the user copies,
/// searches and cites must read exactly as one text view would show it.
@MainActor
final class AgentProseSectionTextTests: XCTestCase {
    private let theme = AgentTheme(systemIsDark: false)
    private let markdown = (1...60).map { "Paragraph \($0) says **something** useful." }.joined(separator: "\n\n")
        + "\n\n```sh\necho done\n```\n\nAfter the code."

    private func render() -> AgentResponseView {
        _ = NSApplication.shared
        let response = AgentResponseView(frame: .zero)
        response.setContent(markdown, theme: theme)
        _ = response.height(for: 640)
        return response
    }

    /// The prose before the code block as one unsplit text view renders it.
    private func unsplitProse() -> String {
        let blocks = AgentResponseParser.parse(markdown)
        guard case .prose(let prose, let indents, _)? = AgentResponsePart.partition(blocks).first else { return "" }
        return AgentMarkdown.render(prose, theme: theme, fileLinks: true, listIndents: indents, rawHTML: true).string
    }

    func testSectionsJoinWithOneLineBreakInTheMessageText() throws {
        let response = render()
        let prose = response.sectionViews.compactMap { $0 as? AgentResponseProse }
        XCTAssertEqual(prose.count, 4, "Three cut sections and the prose after the code")
        XCTAssertEqual(prose.map(\.text.continuesPreviousText), [false, true, true, false])
        let map = AgentMessageTextMap(views: response.textViews)
        let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        XCTAssertEqual(map.plainText, unsplitProse() + "\n\n" + code.text.string + "\n\nAfter the code.")
        XCTAssertFalse(map.plainText.contains("useful.\n\nParagraph"))
    }

    /// VoiceOver reads a run of cut sections as one text: they share their text, each at its
    /// place in it, and only the first says it is a text area.
    func testCutSectionsReadAsOneTextToVoiceOver() throws {
        let response = render()
        let prose = response.sectionViews.compactMap { $0 as? AgentResponseProse }.map(\.text)
        let run = Array(prose.prefix(3))
        for text in run {
            let shared = try XCTUnwrap(text.accessibilitySharedTextUIElements() as? [AgentRichTextView])
            XCTAssertTrue(shared.elementsEqual(run, by: ===))
        }
        XCTAssertEqual(run[0].accessibilitySharedCharacterRange().location, 0)
        XCTAssertEqual(run[1].accessibilitySharedCharacterRange().location, (run[0].string as NSString).length + 1)
        XCTAssertEqual(run[2].accessibilitySharedCharacterRange().length, (run[2].string as NSString).length)
        XCTAssertNotEqual(run[0].accessibilityRoleDescription(), "")
        XCTAssertEqual(run[1].accessibilityRoleDescription(), "", "A cut is not announced")
        XCTAssertNil(prose[3].sharedText, "Prose after the code block is a text of its own")
        XCTAssertEqual(prose[3].accessibilitySharedTextUIElements()?.count ?? 1, 1)
    }

    func testSelectionAcrossASectionBoundaryCopiesOneLineBreak() throws {
        let response = render()
        let prose = response.sectionViews.compactMap { $0 as? AgentResponseProse }
        let first = prose[0].text, second = prose[1].text
        let firstLength = first.string.utf16.count
        first.setSelectedRange(NSRange(location: firstLength - 7, length: 7))
        second.setSelectedRange(NSRange(location: 0, length: 12))
        let map = AgentMessageTextMap(views: response.textViews)
        XCTAssertEqual(map.selectedRanges.count, 1, "One continuous selection")
        let item = AgentChatItem(id: "a", kind: .assistant, text: markdown)
        let selection = AgentTranscriptSelection(messages: [.init(item: item, map: map, ranges: map.selectedRanges)])
        XCTAssertEqual(selection.plainText, "useful.\nParagraph 25")
        XCTAssertEqual(selection.attributedText.string, "useful.\nParagraph 25")
        XCTAssertEqual(selection.markdown, "useful.\n\nParagraph 25", "Copy as Markdown keeps the source")
        // Selecting a whole section's text on into the code block still joins with a blank line.
        prose[2].text.setSelectedRange(NSRange(location: prose[2].text.string.utf16.count - 7, length: 7))
        first.setSelectedRange(NSRange(location: 0, length: 0))
        second.setSelectedRange(NSRange(location: 0, length: 0))
        let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        code.text.setSelectedRange(NSRange(location: 0, length: 4))
        let mixed = AgentMessageTextMap(views: response.textViews)
        let both = AgentTranscriptSelection(messages: [.init(item: item, map: mixed, ranges: mixed.selectedRanges)])
        XCTAssertEqual(both.plainText, "useful.\n\necho")
        XCTAssertEqual(both.attributedText.string, "useful.\n\necho")
    }

    func testSeparateSelectionsStillJoinWithABlankLine() {
        let response = render()
        let prose = response.sectionViews.compactMap { $0 as? AgentResponseProse }
        prose[0].text.setSelectedRange(NSRange(location: 0, length: 9))
        prose[1].text.setSelectedRange(NSRange(location: 0, length: 9))
        let map = AgentMessageTextMap(views: response.textViews)
        XCTAssertEqual(map.selectedRanges.count, 2)
        let item = AgentChatItem(id: "a", kind: .assistant, text: markdown)
        let selection = AgentTranscriptSelection(messages: [.init(item: item, map: map, ranges: map.selectedRanges)])
        XCTAssertEqual(selection.plainText, "Paragraph\n\nParagraph")
    }

    /// Find searches the message text: a phrase across the cut is found and painted in both views.
    func testFindMatchesAcrossASectionBoundary() throws {
        let response = render()
        let map = AgentMessageTextMap(views: response.textViews)
        let range = (map.plainText as NSString).range(of: "useful.\nParagraph 25 says")
        XCTAssertNotEqual(range.location, NSNotFound)
        let parts = map.viewRanges(for: range)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.map { ($0.view.string as NSString).substring(with: $0.range) }, ["useful.", "Paragraph 25 says"])
        // The off-screen render Find uses for unmounted rows is the same text.
        XCTAssertEqual(AgentMessageTextMap.render(markdown, theme: theme).plainText, map.plainText)
    }
}
