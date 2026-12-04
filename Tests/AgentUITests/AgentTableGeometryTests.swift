import AgentCore
import AppKit
import XCTest
@testable import AgentUI

@MainActor
final class AgentTableGeometryTests: XCTestCase {
    func testFractionalCellPaddingDoesNotAccumulateWholePointRounding() throws {
        _ = NSApplication.shared
        let table = AgentResponseTable()
        table.apply(.table(["A", "B"], [["one", "two"], ["three", "four"], ["five", "six"]], [.left, .right]),
                    theme: AgentTheme(systemIsDark: false), delegate: Delegate())
        let height = table.height(for: 200)
        let manager = try XCTUnwrap(table.text.layoutManager)
        var positions: [CGFloat] = []
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { rect, _, _, _, _ in
            positions.append(rect.minY)
        }
        XCTAssertEqual(positions.count, 8)
        let expected: [CGFloat] = [8.796875, 48.53125, 86.65625, 124.78125]
        for (index, value) in positions.enumerated() {
            XCTAssertEqual(value, expected[index / 2], accuracy: 0.001)
        }
        XCTAssertEqual(height, 177.71875, accuracy: 0.001)
    }

    func testUnequalWrappedCellsShareRowTopAndKeepSelectionOnResize() throws {
        _ = NSApplication.shared
        let table = AgentResponseTable()
        table.apply(.table(["A", "B"], [["one two three four five six seven eight nine ten", "short"], ["last", "last"]], [.center, .right]),
                    theme: AgentTheme(systemIsDark: false), delegate: Delegate())
        _ = table.height(for: 200)
        let storage = try XCTUnwrap(table.text.textStorage)
        let manager = try XCTUnwrap(table.text.layoutManager)
        let source = storage.string as NSString
        let first = source.range(of: "one")
        let second = source.range(of: "short")
        func y(_ range: NSRange) -> CGFloat {
            manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: range.location), effectiveRange: nil).minY
        }
        XCTAssertEqual(y(first), y(second), accuracy: 0.001)
        XCTAssertEqual(y(first), 48.53125, accuracy: 0.001)
        table.text.setSelectedRange(NSRange(location: first.location, length: second.location + second.length - first.location))
        let selected = table.text.selectedRange()
        let narrowHeight = table.height(for: 140)
        XCTAssertEqual(table.text.selectedRange(), selected)
        XCTAssertGreaterThan(narrowHeight, table.height(for: 500))
        XCTAssertEqual(table.text.selectedRange(), selected)
    }

    func testExtremeColumnCapIncludesPaddingAndCopyExtendsIntoLaneGutter() throws {
        _ = NSApplication.shared
        let table = AgentResponseTable()
        table.apply(.table(["A", "B"], [[String(repeating: "x", count: 180), "two"]], [.left, .left]),
                    theme: AgentTheme(systemIsDark: false), delegate: Delegate())
        let height = table.height(for: 140)
        table.frame = NSRect(x: 0, y: 0, width: 140, height: height)
        table.layoutSection(width: 140)
        let storage = try XCTUnwrap(table.text.textStorage)
        let style = try XCTUnwrap(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        let block = try XCTUnwrap(style.textBlocks.first as? NSTextTableBlock)
        XCTAssertEqual(block.value(for: .width), 384 - 12, accuracy: 0.001, "The block holds the content; its padding is outside")
        XCTAssertGreaterThan(table.text.frame.width, 140)
        XCTAssertEqual(table.copy.frame, NSRect(x: 120, y: height - 22, width: 24, height: 22),
                       "Overflowing: the copy button sits below the scroller band")
    }

    /// At 320 pt a six-column table broke `gamm`/`a` and `cod`/`e`: block widths were given
    /// with their padding, so TextKit squeezed every column below its longest word. It now
    /// scrolls sideways with whole words, shows where it is, and keeps a short footer.
    func testNarrowTablesScrollWithWholeWordsAndAPositionCue() throws {
        _ = NSApplication.shared
        let table = AgentResponseTable()
        table.apply(.table(["A", "B", "C", "D", "E", "F"], [["alpha", "beta", "gamma", "delta", "epsilon", "zeta"],
                                                            ["`code`", "**bold**", "[link](https://x.com)", "~~s~~", "🚀", "中文"]],
                           Array(repeating: .left, count: 6)), theme: AgentTheme(systemIsDark: false), delegate: Delegate())
        let height = table.height(for: 320)
        table.frame = NSRect(x: 0, y: 0, width: 320, height: height)
        table.layoutSection(width: 320)
        let storage = try XCTUnwrap(table.text.textStorage)
        let manager = try XCTUnwrap(table.text.layoutManager)
        var location = 0
        while location < storage.length {
            let paragraph = (storage.string as NSString).paragraphRange(for: NSRange(location: location, length: 0))
            let glyphs = manager.glyphRange(forCharacterRange: paragraph, actualCharacterRange: nil)
            var lines = 0
            manager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, _, _ in lines += 1 }
            XCTAssertEqual(lines, 1, "\((storage.string as NSString).substring(with: paragraph).debugDescription) wrapped")
            location = NSMaxRange(paragraph)
        }
        XCTAssertGreaterThan(table.text.frame.width, 320, "The grid scrolls instead")
        XCTAssertNotNil(table.scroll.indicatorFrame, "An overflowing table shows its position")
        XCTAssertEqual(table.copy.frame.maxY, height, accuracy: 0.5, "The copy action sits in the short footer")
        XCTAssertLessThanOrEqual(table.scroll.frame.maxY, table.copy.frame.minY, "The scroller band and the copy action never overlap")

        let fitting = AgentResponseTable()
        fitting.apply(.table(["A", "B"], [["one", "two"]], [.left, .left]), theme: AgentTheme(systemIsDark: false), delegate: Delegate())
        let fittingHeight = fitting.height(for: 320)
        fitting.frame = NSRect(x: 0, y: 0, width: 320, height: fittingHeight)
        fitting.layoutSection(width: 320)
        XCTAssertNil(fitting.scroll.indicatorFrame)
    }

    private final class Delegate: NSObject, NSTextViewDelegate {}
}
