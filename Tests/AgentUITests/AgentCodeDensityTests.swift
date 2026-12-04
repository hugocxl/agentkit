import AppKit
import XCTest
@testable import AgentUI

/// Code blocks in a narrow column show smaller code under a tighter header. The density
/// follows the width class: resizing within a class costs nothing, and crossing it restyles
/// the text without highlighting it again or measuring its lines again.
@MainActor
final class AgentCodeDensityTests: XCTestCase {
    private let source = "```swift\nfunc demo() {\n    let value = compute(\"a fairly long argument that needs room\", factor: 3)\n}\n```"

    private func font(_ code: AgentResponseCode) -> NSFont? {
        code.text.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    }

    func testNarrowColumnsUseCompactCodeAndResizingStaysCheap() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let response = AgentResponseView(frame: .zero)
        response.setContent(source, theme: theme)
        let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        let regular = response.height(for: 640)
        XCTAssertFalse(code.compact)
        XCTAssertEqual(font(code)?.pointSize, AgentFont.mono(13).pointSize)
        let scans = code.longestLineScanCount
        let updates = code.updateCount

        let narrow = response.height(for: 320)
        XCTAssertTrue(code.compact)
        XCTAssertEqual(font(code)?.pointSize, AgentFont.mono(12).pointSize)
        XCTAssertEqual(code.densityChangeCount, 1)
        XCTAssertEqual(code.longestLineScanCount, scans, "Line widths are scaled, not measured again")
        XCTAssertEqual(code.updateCount, updates, "The block is restyled in place, not rendered again")
        XCTAssertGreaterThan(narrow, 0)
        _ = regular

        for width: CGFloat in [300, 340, 380, 419] { _ = response.height(for: width) }
        XCTAssertEqual(code.densityChangeCount, 1, "Resizing within a class does not restyle")
        _ = response.height(for: 700)
        XCTAssertFalse(code.compact)
        XCTAssertEqual(code.densityChangeCount, 2)
        XCTAssertEqual(code.longestLineScanCount, scans)

        // The compact text matches a block rendered at that width from the start.
        _ = response.height(for: 320)
        let fresh = AgentResponseView(frame: .zero)
        _ = fresh.height(for: 320)
        fresh.setContent("Intro\n\n" + source, theme: theme)
        _ = fresh.height(for: 320)
        let freshCode = try XCTUnwrap(fresh.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        XCTAssertEqual(freshCode.densityChangeCount, 0, "A block added after the first measure starts compact")
        XCTAssertTrue(code.text.attributedString().isEqual(to: freshCode.text.attributedString()))
    }

    func testCompactUnwrappedCodeIsNarrowerByTheFontRatio() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: false)
        let response = AgentResponseView(frame: .zero)
        response.setContent(source, theme: theme)
        let code = try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseCode }.first)
        code.setWrapped(false)
        _ = response.height(for: 400)
        response.frame = NSRect(x: 0, y: 0, width: 400, height: response.height(for: 400))
        response.layoutSubtreeIfNeeded()
        let measured = ("    let value = compute(\"a fairly long argument that needs room\", factor: 3)" as NSString)
            .size(withAttributes: [.font: AgentFont.mono(12)]).width
        XCTAssertEqual(code.text.frame.width, ceil(measured) + 2, accuracy: 2)
    }
}
