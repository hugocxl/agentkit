import AgentCore
import AppKit

/// A Mermaid `erDiagram`: entities with typed attributes and keys, and relationships in
/// crow's-foot notation (`||--o{`) with their labels. Agents draw these to explain a schema.
/// Entities are drawn as the class diagram draws classes, with each end's cardinality written
/// beside it (`1`, `0..1`, `0..*`, `1..*`); a non-identifying relationship (`..`) is dashed.
struct AgentERDiagram: AgentDiagramDocument {
    static let keywords: Set<String> = ["erdiagram"]

    struct Entity: Equatable {
        var name: String
        var label: String
        var attributes: [String] = []
    }

    struct Relationship: Equatable {
        var from: Int
        var to: Int
        var fromCardinality: String
        var toCardinality: String
        var identifying: Bool
        var label: String
    }

    var title: String?
    var direction: AgentClassDiagram.Direction = .topToBottom
    var entities: [Entity] = []
    var relationships: [Relationship] = []

    init(source: String) throws {
        let split = try AgentDiagramTextSource.split(source)
        guard let keyword = AgentDiagramSource.keyword(of: split.header.text), Self.keywords.contains(keyword) else {
            throw AgentDiagramError(message: "Expected an erDiagram header.", line: split.header.number)
        }
        var indexByName: [String: Int] = [:]
        var open: (index: Int, line: Int)?
        func entity(_ raw: String, line: Int) throws -> Int {
            let (name, label) = try Self.entityName(raw, line: line)
            if let index = indexByName[name] {
                if label != name { entities[index].label = label }
                return index
            }
            guard entities.count < AgentClassDiagram.maxClasses else {
                throw AgentDiagramError(message: "The diagram has too many entities to draw.", line: line)
            }
            entities.append(Entity(name: name, label: label))
            indexByName[name] = entities.count - 1
            return entities.count - 1
        }
        for line in split.body {
            var text = line.text
            if let body = open {
                if text == "}" { open = nil; continue }
                if text.hasSuffix("}") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces); open = nil }
                if !text.isEmpty {
                    guard entities[body.index].attributes.count < AgentClassDiagram.maxMembers else {
                        throw AgentDiagramError(message: "Entity `\(entities[body.index].name)` has too many attributes to draw.", line: line.number)
                    }
                    entities[body.index].attributes.append(Self.attribute(text))
                }
                continue
            }
            if let rest = AgentDiagramTextSource.remainder(of: text, afterKeyword: "title") { title = rest; continue }
            if let rest = AgentDiagramTextSource.remainder(of: text, afterKeyword: "direction") {
                guard let value = AgentClassDiagram.Direction(rawValue: rest.uppercased()) else {
                    throw AgentDiagramError(message: "Unknown direction `\(rest)`.", line: line.number)
                }
                direction = value
                continue
            }
            if ["style", "classDef", "class", "accTitle", "accDescr"].contains(where: { AgentDiagramTextSource.remainder(of: text, afterKeyword: $0) != nil }) {
                continue
            }
            if let relationship = try Self.relationship(text, line: line.number, entity: entity) {
                guard relationships.count < AgentClassDiagram.maxRelations else {
                    throw AgentDiagramError(message: "The diagram has too many relationships to draw.", line: line.number)
                }
                relationships.append(relationship)
                continue
            }
            if text.hasSuffix("{") {
                let name = String(text.dropLast()).trimmingCharacters(in: .whitespaces)
                open = (try entity(name, line: line.number), line.number)
                continue
            }
            if text.hasSuffix("}"), let brace = text.firstIndex(of: "{") {
                // `NAME { type name }` on one line.
                let index = try entity(String(text[..<brace]).trimmingCharacters(in: .whitespaces), line: line.number)
                let body = text[text.index(after: brace)..<text.index(before: text.endIndex)].trimmingCharacters(in: .whitespaces)
                if !body.isEmpty { entities[index].attributes.append(Self.attribute(body)) }
                continue
            }
            _ = try entity(text, line: line.number)
        }
        if let body = open {
            throw AgentDiagramError(message: "Entity `\(entities[body.index].name)` is not closed with `}`.", line: body.line)
        }
        guard !entities.isEmpty else { throw AgentDiagramError(message: "The diagram has no entities.", line: nil) }
        title = title ?? split.frontMatterTitle
    }

    /// The class diagram that draws this schema.
    var classDiagram: AgentClassDiagram {
        AgentClassDiagram(
            direction: direction, title: title,
            classes: entities.map { AgentClassDiagram.ClassBox(id: $0.name, label: $0.label, fields: $0.attributes, isEntity: true) },
            relations: relationships.map {
                AgentClassDiagram.Relation(from: $0.from, to: $0.to, fromEnd: .none, toEnd: .none, dashed: !$0.identifying,
                                           label: $0.label, fromCardinality: $0.fromCardinality, toCardinality: $0.toCardinality)
            })
    }

    func layout(maxWidth: CGFloat, style: AgentDiagramStyle) -> AgentDiagramLayout {
        classDiagram.layout(maxWidth: maxWidth, style: style)
    }

    // MARK: Parsing

    /// An entity's name and the label shown for it: `CUSTOMER`, `"Line item"`, `p[Person]`, `p["A person"]`.
    static func entityName(_ raw: String, line: Int) throws -> (String, String) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        if let open = text.firstIndex(of: "["), text.hasSuffix("]") {
            let name = String(text[..<open]).trimmingCharacters(in: .whitespaces)
            let label = AgentDiagramText.unquoted(String(text[text.index(after: open)..<text.index(before: text.endIndex)]))
            guard isName(name) else { throw AgentDiagramError(message: "`\(text)` is not an entity name.", line: line) }
            return (name, label.isEmpty ? name : label)
        }
        let name = AgentDiagramText.unquoted(text)
        guard !name.isEmpty, text.hasPrefix("\"") || isName(name) else {
            throw AgentDiagramError(message: "`\(text)` is not an entity name.", line: line)
        }
        return (name, name)
    }

    static func isName(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
    }

    /// `type name PK, FK "comment"` as shown in the entity: `type name PK FK`, then the comment.
    static func attribute(_ text: String) -> String {
        var parts: [String] = []
        var comment: String?
        if let quote = text.firstIndex(of: "\""), let close = text[text.index(after: quote)...].firstIndex(of: "\"") {
            comment = String(text[text.index(after: quote)..<close])
            parts = text[..<quote].split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        } else {
            parts = text.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        }
        var shown = parts.joined(separator: " ")
        if let comment, !comment.isEmpty { shown += " · " + comment }
        return shown
    }

    /// The cardinality a left end (`|o`, `||`, `}o`, `}|`) or right end (`o|`, `||`, `o{`, `|{`) stands for.
    static func cardinality(_ end: String) -> String? {
        switch end {
        case "|o", "o|": return "0..1"
        case "||": return "1"
        case "}o", "o{": return "0..*"
        case "}|", "|{": return "1..*"
        default: return nil
        }
    }

    /// The words Mermaid also accepts for a cardinality.
    static let cardinalityWords: [String: String] = [
        "one or zero": "0..1", "zero or one": "0..1", "one or more": "1..*", "one or many": "1..*", "many(1)": "1..*",
        "1+": "1..*", "zero or more": "0..*", "zero or many": "0..*", "many(0)": "0..*", "0+": "0..*", "only one": "1", "1": "1",
    ]

    /// `A ||--o{ B : label`, or nil when `text` is not a relationship.
    static func relationship(_ text: String, line: Int, entity: (String, Int) throws -> Int) throws -> Relationship? {
        let colon = text.firstIndex(of: ":")
        let head = colon.map { String(text[..<$0]) } ?? text
        let label = colon.map { AgentDiagramText.unquoted(String(text[text.index(after: $0)...])) } ?? ""
        let characters = Array(head)
        for index in characters.indices.dropFirst(2) where index + 3 < characters.count {
            let link = String(characters[index...index + 1])
            guard link == "--" || link == "..",
                  let left = cardinality(String(characters[index - 2..<index])),
                  let right = cardinality(String(characters[index + 2...index + 3])) else { continue }
            let from = String(characters[..<(index - 2)]).trimmingCharacters(in: .whitespaces)
            let to = String(characters[(index + 4)...]).trimmingCharacters(in: .whitespaces)
            guard !from.isEmpty, !to.isEmpty else {
                throw AgentDiagramError(message: "A relationship needs an entity on each side.", line: line)
            }
            return Relationship(from: try entity(from, line), to: try entity(to, line), fromCardinality: left, toCardinality: right,
                                identifying: link == "--", label: label)
        }
        // `A only one to zero or more B : label`
        let lowered = head.lowercased()
        for (separator, identifying) in [(" to ", true), (" optionally to ", false)] {
            guard let range = lowered.range(of: separator) else { continue }
            let leftText = String(head[..<range.lowerBound]), rightText = String(head[range.upperBound...])
            guard let left = cardinalityWords.keys.filter({ leftText.lowercased().hasSuffix(" " + $0) }).max(by: { $0.count < $1.count }),
                  let right = cardinalityWords.keys.filter({ rightText.lowercased().hasPrefix($0 + " ") }).max(by: { $0.count < $1.count }) else { continue }
            let from = String(leftText.dropLast(left.count)).trimmingCharacters(in: .whitespaces)
            let to = String(rightText.dropFirst(right.count)).trimmingCharacters(in: .whitespaces)
            guard !from.isEmpty, !to.isEmpty else { continue }
            return Relationship(from: try entity(from, line), to: try entity(to, line), fromCardinality: cardinalityWords[left] ?? left,
                                toCardinality: cardinalityWords[right] ?? right, identifying: identifying, label: label)
        }
        return nil
    }
}
