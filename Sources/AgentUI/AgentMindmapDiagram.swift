import AgentCore
import AppKit

/// A Mermaid `mindmap`, drawn as an outline tree: the root on top and each branch indented
/// under its parent, joined by elbow lines in the color of its top-level branch. Unlike
/// Mermaid's radial layout it fits a narrow column; long labels wrap to the width offered.
struct AgentMindmapDiagram: AgentDiagramDocument {
    static let keywords: Set<String> = ["mindmap"]
    static let maxNodes = 400

    struct Node: Equatable {
        var label: String
        var depth: Int
        var parent: Int?
    }

    /// In reading order: each node follows its parent and precedes its later siblings.
    var nodes: [Node] = []

    init(source: String) throws {
        if source.utf16.count > AgentDiagramTextSource.maxCharacters {
            throw AgentDiagramError(message: "The diagram is too large to draw.", line: nil)
        }
        var sawHeader = false
        var inFrontMatter = false
        var stack: [(indent: Int, index: Int)] = []
        for (offset, rawLine) in source.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let number = offset + 1
            let text = rawLine.trimmingCharacters(in: .whitespaces)
            if inFrontMatter { if text == "---" { inFrontMatter = false }; continue }
            if text.isEmpty || text.hasPrefix("%%") { continue }
            if !sawHeader {
                if text == "---" { inFrontMatter = true; continue }
                guard AgentDiagramSource.keyword(of: text) == "mindmap" else {
                    throw AgentDiagramError(message: "Expected a mindmap header.", line: number)
                }
                sawHeader = true
                continue
            }
            // Icons and classes decorate the node before them.
            if text.hasPrefix("::icon(") || text.hasPrefix(":::") { continue }
            let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
            if stack.isEmpty, !nodes.isEmpty {
                throw AgentDiagramError(message: "A mindmap has one root; indent this line under it.", line: number)
            }
            guard nodes.count < Self.maxNodes else {
                throw AgentDiagramError(message: "The mindmap has too many nodes to draw.", line: number)
            }
            nodes.append(Node(label: Self.label(text), depth: stack.count, parent: stack.last?.index))
            stack.append((indent, nodes.count - 1))
        }
        guard sawHeader else { throw AgentDiagramError(message: "Expected a mindmap header.", line: nil) }
        guard !nodes.isEmpty else { throw AgentDiagramError(message: "The mindmap is empty.", line: nil) }
    }

    /// The text of a node written `id((text))`, `id(text)`, `id[text]`, `id))text((`, `id)text(`,
    /// `id{{text}}` or as plain text, without its quotes, backticks or a trailing `:::class`.
    static func label(_ line: String) -> String {
        var text = line
        if let classes = text.range(of: ":::") { text = String(text[..<classes.lowerBound]).trimmingCharacters(in: .whitespaces) }
        let shapes: [(String, String)] = [("((", "))"), ("))", "(("), ("{{", "}}"), ("(", ")"), (")", "("), ("[", "]")]
        for (open, close) in shapes {
            guard text.hasSuffix(close), let start = text.range(of: open) else { continue }
            let id = text[..<start.lowerBound]
            guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
                  start.upperBound <= text.index(text.endIndex, offsetBy: -close.count) else { continue }
            text = String(text[start.upperBound..<text.index(text.endIndex, offsetBy: -close.count)])
            break
        }
        text = AgentDiagramText.unquoted(text)
        if text.count >= 2, text.hasPrefix("`"), text.hasSuffix("`") { text = String(text.dropFirst().dropLast()) }
        return text.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
    }

    // MARK: Layout

    struct Geometry {
        var size: CGSize = .zero
        var boxes: [CGRect] = []
        var lines: [[String]] = []
    }

    static let margin: CGFloat = 12
    static let indent: CGFloat = 26
    static let rowGap: CGFloat = 8

    static func font(depth: Int, style: AgentDiagramStyle) -> NSFont {
        depth == 0 ? NSFontManager.shared.convert(style.font, toHaveTrait: .boldFontMask) : style.font
    }

    func geometry(maxWidth: CGFloat, style: AgentDiagramStyle) -> Geometry {
        var geometry = Geometry()
        var y = Self.margin
        var right: CGFloat = 0
        for node in nodes {
            let font = Self.font(depth: node.depth, style: style)
            let x = Self.margin + CGFloat(node.depth) * Self.indent
            // Labels wrap to the width left, but never narrower than a short phrase.
            let room = max(120, maxWidth - x - Self.margin - 20)
            let lines = AgentDiagramWrap.lines(node.label, font: font, width: room)
            let size = AgentDiagramText.size(lines: lines, font: font)
            let box = CGRect(x: x, y: y, width: ceil(size.width) + 20, height: max(24, ceil(size.height) + 10))
            geometry.boxes.append(box)
            geometry.lines.append(lines)
            right = max(right, box.maxX)
            y = box.maxY + Self.rowGap
        }
        geometry.size = CGSize(width: ceil(right + Self.margin), height: ceil(y - Self.rowGap + Self.margin))
        return geometry
    }

    /// The top-level branch a node belongs to, for its color; nil for the root.
    func branch(of index: Int) -> Int? {
        var current = index
        while let parent = nodes[current].parent {
            if nodes[parent].parent == nil { return current }
            current = parent
        }
        return nil
    }

    func layout(maxWidth: CGFloat, style: AgentDiagramStyle) -> AgentDiagramLayout {
        let geometry = geometry(maxWidth: maxWidth, style: style)
        let diagram = self
        return AgentDiagramLayout(size: geometry.size) { context in
            AgentDiagramText.withGraphics(context) { diagram.draw(geometry, style: style, in: context) }
        }
    }

    private func draw(_ geometry: Geometry, style: AgentDiagramStyle, in context: CGContext) {
        let branches = nodes.indices.filter { nodes[$0].depth == 1 }
        func color(_ index: Int) -> NSColor {
            guard let branch = branch(of: index), let slot = branches.firstIndex(of: branch) else { return style.accent }
            return style.series[(slot + 1) % max(1, style.series.count)]
        }
        for (index, node) in nodes.enumerated() {
            guard let parent = node.parent else { continue }
            let from = geometry.boxes[parent], to = geometry.boxes[index]
            let x = from.minX + 12
            AgentDiagramTextStroke.polyline(context, [CGPoint(x: x, y: from.maxY), CGPoint(x: x, y: to.midY), CGPoint(x: to.minX, y: to.midY)],
                                            color: AgentDiagramText.faded(color(index), 0.7), width: 1.2)
        }
        for (index, node) in nodes.enumerated() {
            let box = geometry.boxes[index]
            let tint = color(index)
            switch node.depth {
            case 0: AgentDiagramTextStroke.rect(context, box, radius: box.height / 2, fill: style.accentSoft, stroke: style.accent)
            case 1: AgentDiagramTextStroke.rect(context, box, radius: 6, fill: AgentDiagramText.faded(tint, 0.16), stroke: tint)
            default: AgentDiagramTextStroke.rect(context, box, radius: 6, fill: style.surface, stroke: AgentDiagramText.faded(tint, 0.55))
            }
            let font = Self.font(depth: node.depth, style: style)
            AgentDiagramText.draw(lines: geometry.lines[index], in: box.insetBy(dx: 10, dy: 5).offsetBy(dx: 0, dy: (box.height - 10 - AgentDiagramText.size(lines: geometry.lines[index], font: font).height) / 2),
                                  font: font, color: style.foreground, alignment: .left)
        }
    }
}

/// A Mermaid `timeline`: periods down the left of an axis, their events beside them, under
/// optional sections. Laid out vertically so it reads in a narrow column; events wrap.
struct AgentTimelineDiagram: AgentDiagramDocument {
    static let keywords: Set<String> = ["timeline"]
    static let maxPeriods = 300

    struct Period: Equatable {
        var label: String
        var events: [String]
        var section: String?
    }

    var title: String?
    var periods: [Period] = []

    init(source: String) throws {
        let split = try AgentDiagramTextSource.split(source)
        guard AgentDiagramSource.keyword(of: split.header.text) == "timeline" else {
            throw AgentDiagramError(message: "Expected a timeline header.", line: split.header.number)
        }
        var section: String?
        for line in split.body {
            if let rest = AgentDiagramTextSource.remainder(of: line.text, afterKeyword: "title") { title = rest; continue }
            if let rest = AgentDiagramTextSource.remainder(of: line.text, afterKeyword: "section") { section = rest; continue }
            let parts = line.text.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            if line.text.hasPrefix(":"), !periods.isEmpty {
                // `: event` continues the period above.
                periods[periods.count - 1].events += parts.dropFirst().filter { !$0.isEmpty }
                continue
            }
            guard periods.count < Self.maxPeriods else {
                throw AgentDiagramError(message: "The timeline has too many periods to draw.", line: line.number)
            }
            periods.append(Period(label: parts[0], events: parts.dropFirst().filter { !$0.isEmpty }, section: section))
        }
        title = title ?? split.frontMatterTitle
        guard !periods.isEmpty else { throw AgentDiagramError(message: "The timeline has no periods.", line: nil) }
    }

    struct Row {
        var section: (text: String, rect: CGRect)?
        var label: [String]
        var labelRect: CGRect
        var events: [(lines: [String], rect: CGRect)]
        var dot: CGPoint
    }

    func layout(maxWidth: CGFloat, style: AgentDiagramStyle) -> AgentDiagramLayout {
        let margin: CGFloat = 12
        let bold = NSFontManager.shared.convert(style.font, toHaveTrait: .boldFontMask)
        let labelWidth = min(max(60, maxWidth * 0.3), periods.map { AgentDiagramText.width($0.label, font: bold) }.max() ?? 60)
        let axis = margin + labelWidth + 14
        let eventsX = axis + 14
        let eventsWidth = max(120, maxWidth - eventsX - margin)
        var y = margin
        var titleRect: CGRect?
        if let title, !title.isEmpty {
            let size = AgentDiagramText.size(title, font: bold)
            titleRect = CGRect(x: margin, y: y, width: size.width, height: size.height)
            y += size.height + 12
        }
        var rows: [Row] = []
        var lastSection: String?
        var right = titleRect?.maxX ?? 0
        let lineHeight = AgentDiagramText.lineHeight(style.font)
        for period in periods {
            var sectionRect: (String, CGRect)?
            if let section = period.section, section != lastSection {
                let size = AgentDiagramText.size(section, font: bold)
                sectionRect = (section, CGRect(x: margin, y: y, width: size.width, height: size.height))
                y += size.height + 8
            }
            lastSection = period.section
            let label = AgentDiagramWrap.lines(period.label, font: bold, width: labelWidth)
            let labelSize = AgentDiagramText.size(lines: label, font: bold)
            var events: [(lines: [String], rect: CGRect)] = []
            var eventY = y
            for event in period.events {
                let lines = AgentDiagramWrap.lines(event, font: style.font, width: eventsWidth - 16)
                let size = AgentDiagramText.size(lines: lines, font: style.font)
                let rect = CGRect(x: eventsX, y: eventY, width: ceil(size.width) + 16, height: max(lineHeight, ceil(size.height)) + 8)
                events.append((lines, rect))
                right = max(right, rect.maxX)
                eventY = rect.maxY + 6
            }
            let height = max(labelSize.height + 8, (events.last?.rect.maxY ?? y) - y)
            rows.append(Row(section: sectionRect.map { (text: $0.0, rect: $0.1) }, label: label,
                            labelRect: CGRect(x: margin, y: y + 4, width: labelWidth, height: labelSize.height),
                            events: events, dot: CGPoint(x: axis, y: y + 4 + lineHeight / 2)))
            y += height + 14
        }
        let size = CGSize(width: ceil(max(right, axis) + margin), height: ceil(y - 14 + margin))
        return AgentDiagramLayout(size: size) { context in
            AgentDiagramText.withGraphics(context) {
                if let title, let titleRect { AgentDiagramText.draw(title, in: titleRect, font: bold, color: style.foreground, alignment: .left) }
                if let first = rows.first, let last = rows.last {
                    AgentDiagramTextStroke.line(context, from: CGPoint(x: axis, y: first.dot.y), to: CGPoint(x: axis, y: last.dot.y), color: style.border, width: 2)
                }
                for (index, row) in rows.enumerated() {
                    let tint = style.series[index % max(1, style.series.count)]
                    if let section = row.section {
                        AgentDiagramText.draw(section.text, in: section.rect, font: bold, color: style.muted, alignment: .left)
                    }
                    AgentDiagramText.draw(lines: row.label, in: row.labelRect, font: bold, color: style.foreground, alignment: .right)
                    AgentDiagramTextStroke.rect(context, CGRect(x: row.dot.x - 5, y: row.dot.y - 5, width: 10, height: 10), radius: 5, fill: tint, stroke: style.surface, width: 2)
                    for event in row.events {
                        AgentDiagramTextStroke.rect(context, event.rect, radius: 6, fill: AgentDiagramText.faded(tint, 0.14), stroke: AgentDiagramText.faded(tint, 0.5))
                        AgentDiagramText.draw(lines: event.lines, in: event.rect.insetBy(dx: 8, dy: 4), font: style.font, color: style.foreground, alignment: .left)
                    }
                }
            }
        }
    }
}

/// Greedy word wrapping for diagram labels, honoring Mermaid's explicit `<br>` breaks.
enum AgentDiagramWrap {
    static func lines(_ label: String, font: NSFont, width: CGFloat) -> [String] {
        var result: [String] = []
        for line in AgentDiagramText.lines(label) {
            guard AgentDiagramText.width(line, font: font) > width else { result.append(line); continue }
            var current = ""
            for word in line.split(separator: " ") {
                let candidate = current.isEmpty ? String(word) : current + " " + word
                if current.isEmpty || AgentDiagramText.width(candidate, font: font) <= width { current = candidate }
                else { result.append(current); current = String(word) }
            }
            if !current.isEmpty { result.append(current) }
        }
        return result.isEmpty ? [""] : result
    }
}
