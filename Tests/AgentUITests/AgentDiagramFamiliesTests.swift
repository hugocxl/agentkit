import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// ER diagrams, mindmaps and timelines, and diagrams wider than the column.
@MainActor
final class AgentDiagramFamiliesTests: XCTestCase {
    private let theme = AgentTheme(systemIsDark: false)

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() async throws {
        await finishAgentNativeFixtureCleanup()
        try await super.tearDown()
    }

    private func section(_ source: String, width: CGFloat) throws -> AgentResponseDiagram {
        let response = AgentResponseView(frame: .zero)
        response.setContent("```mermaid\n" + source + (source.hasSuffix("\n") ? "" : "\n") + "```", theme: theme)
        let height = response.height(for: width)
        response.frame = NSRect(x: 0, y: 0, width: width, height: height)
        response.layoutSubtreeIfNeeded()
        return try XCTUnwrap(response.sectionViews.compactMap { $0 as? AgentResponseDiagram }.first)
    }

    func testERDiagramsReadEntitiesAttributesAndCrowsFootCardinalities() throws {
        let source = """
        erDiagram
            CUSTOMER ||--o{ ORDER : places
            ORDER ||--|{ LINE-ITEM : contains
            CUSTOMER }|..|{ "Delivery address" : uses
            p[Person] |o--|| CUSTOMER : "is"
            CUSTOMER {
                string name
                string id PK "the account number"
                int age
            }
            ORDER { int id PK, FK }

        """
        let diagram = try AgentERDiagram(source: source)
        XCTAssertEqual(diagram.entities.map(\.name), ["CUSTOMER", "ORDER", "LINE-ITEM", "Delivery address", "p"])
        XCTAssertEqual(diagram.entities[4].label, "Person")
        XCTAssertEqual(diagram.entities[0].attributes, ["string name", "string id PK · the account number", "int age"])
        XCTAssertEqual(diagram.entities[1].attributes, ["int id PK FK"])
        XCTAssertEqual(diagram.relationships.map { "\($0.fromCardinality)-\($0.toCardinality)" }, ["1-0..*", "1-1..*", "1..*-1..*", "0..1-1"])
        XCTAssertEqual(diagram.relationships.map(\.identifying), [true, true, false, true])
        XCTAssertEqual(diagram.relationships.map(\.label), ["places", "contains", "uses", "is"])
        let words = try AgentERDiagram(source: "erDiagram\n  CAR only one to zero or more WHEEL : has\n")
        XCTAssertEqual(words.relationships.first.map { "\($0.fromCardinality)-\($0.toCardinality)" }, "1-0..*")
        let drawn = try section(source, width: 760)
        XCTAssertTrue(drawn.showsDiagram)
        XCTAssertEqual(drawn.fullTitle, "ER diagram")
        XCTAssertThrowsError(try AgentERDiagram(source: "erDiagram\n  CUSTOMER {\n  string name\n"), "An open entity is an error")
    }

    func testMindmapsBuildATreeFromIndentation() throws {
        let source = """
        mindmap
          root((Release plan))
            Build
              ::icon(fa fa-book)
              id1[Compile **all** targets]
              Run the tests
            "Ship"
              Notes)Write release notes(
        """
        let mindmap = try AgentMindmapDiagram(source: source)
        XCTAssertEqual(mindmap.nodes.map(\.label), ["Release plan", "Build", "Compile all targets", "Run the tests", "Ship", "Write release notes"])
        XCTAssertEqual(mindmap.nodes.map(\.depth), [0, 1, 2, 2, 1, 2])
        XCTAssertEqual(mindmap.nodes.map(\.parent), [nil, 0, 1, 1, 0, 4])
        XCTAssertThrowsError(try AgentMindmapDiagram(source: "mindmap\n  one\n  two\n"), "A mindmap has one root")
        // An outline tree fits a narrow column.
        let drawn = try section(source, width: 320)
        XCTAssertTrue(drawn.showsDiagram)
        XCTAssertLessThanOrEqual(drawn.canvas.frame.width, 320 - AgentResponseDiagram.inset * 2 + 0.5)
    }

    func testTimelinesReadPeriodsEventsAndSections() throws {
        let source = "timeline\n  title History\n  section Early\n  2002 : LinkedIn\n  2004 : Facebook : Google\n  : Flickr\n  section Later\n  2006 : Twitter\n"
        let timeline = try AgentTimelineDiagram(source: source)
        XCTAssertEqual(timeline.title, "History")
        XCTAssertEqual(timeline.periods.map(\.label), ["2002", "2004", "2006"])
        XCTAssertEqual(timeline.periods.map(\.events), [["LinkedIn"], ["Facebook", "Google", "Flickr"], ["Twitter"]])
        XCTAssertEqual(timeline.periods.map(\.section), ["Early", "Early", "Later"])
        let drawn = try section(source, width: 320)
        XCTAssertTrue(drawn.showsDiagram)
        XCTAssertLessThanOrEqual(drawn.canvas.frame.width, 320 - AgentResponseDiagram.inset * 2 + 0.5)
    }

    func testUnsupportedFamiliesShowTheirSourceWithANote() throws {
        let drawn = try section("gitGraph\n  commit\n  branch develop\n", width: 320)
        XCTAssertFalse(drawn.showsDiagram)
        XCTAssertFalse(drawn.text.isHidden, "The source is shown")
        XCTAssertTrue(drawn.text.string.contains("branch develop"))
        XCTAssertTrue(drawn.error?.unsupported == true)
    }

    /// A diagram slightly wider than the column is drawn a little smaller to fit; a much wider
    /// one keeps its size and scrolls, with a bar showing there is more.
    func testWideDiagramsFitOrScrollWithACue() throws {
        let slightly = AgentDiagramLayout(size: CGSize(width: 330, height: 100)) { _ in }
        XCTAssertEqual(AgentResponseDiagram.fitScale(slightly, contentWidth: 300), 300 / 330, accuracy: 0.001)
        let far = AgentDiagramLayout(size: CGSize(width: 600, height: 100)) { _ in }
        XCTAssertEqual(AgentResponseDiagram.fitScale(far, contentWidth: 300), 1)
        XCTAssertEqual(AgentResponseDiagram.fitScale(far, contentWidth: 700), 1)

        let flowchart = "flowchart LR\n  A[Start] --> B{Is it working?} --> C[Debug the very long labelled node] --> D[Ship it to everyone]\n"
        let drawn = try section(flowchart, width: 320)
        XCTAssertGreaterThan(drawn.canvas.frame.width, drawn.scroll.frame.width)
        drawn.scroll.layoutSubtreeIfNeeded()
        drawn.scroll.updateOverflowFade()
        XCTAssertNotNil(drawn.scroll.indicatorFrame, "A position bar shows the diagram goes on")
        XCTAssertGreaterThan(drawn.scroll.trailingFade, 0, "Its cut edge fades")
    }

    func testANarrowHeaderNamesTheFamilyInOneWord() throws {
        let font = AppFont.mono(11)
        XCTAssertEqual(AgentResponseDiagram.title("Sequence diagram", fitting: 60, font: font), "Sequence")
        XCTAssertEqual(AgentResponseDiagram.title("Sequence diagram", fitting: 400, font: font), "Sequence diagram")
        XCTAssertEqual(AgentResponseDiagram.title("Flowchart", fitting: 10, font: font), "Flowchart")
        let drawn = try section("sequenceDiagram\n  User->>Agent: Do it\n", width: 300)
        XCTAssertLessThanOrEqual((drawn.titleLabel.stringValue as NSString).size(withAttributes: [.font: font]).width,
                                 drawn.titleLabel.frame.width + 1)
    }
}
