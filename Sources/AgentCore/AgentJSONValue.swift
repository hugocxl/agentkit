import Foundation

/// A JSON value for application tool schemas, arguments, and structured results.
public enum AgentJSONValue: Hashable, Sendable, Codable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([AgentJSONValue])
    case object([String: AgentJSONValue])

    /// Reads any JSON value; numbers are read as `Double`, so integers beyond 2^53 lose precision.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AgentJSONValue].self) {
            self = .array(value)
        } else {
            self = .object(try container.decode([String: AgentJSONValue].self))
        }
    }

    /// Writes the value as JSON; whole numbers below 1e15 are written without a fraction.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            // Whole numbers go out without a fraction, so request IDs echo exactly.
            if value.rounded() == value, abs(value) < 1e15 {
                try container.encode(Int64(value))
            } else {
                try container.encode(value)
            }
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// The member named `key` when the value is an object, else nil.
    public subscript(key: String) -> AgentJSONValue? {
        if case .object(let object) = self { object[key] } else { nil }
    }

    /// The string, when the value is one.
    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    /// The number, when the value is one; JSON integers arrive as `Double`.
    public var number: Double? {
        if case .number(let value) = self { value } else { nil }
    }

    /// The Boolean, when the value is one.
    public var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    /// The elements, when the value is an array.
    public var array: [AgentJSONValue]? {
        if case .array(let value) = self { value } else { nil }
    }

    /// The members, when the value is an object.
    public var object: [String: AgentJSONValue]? {
        if case .object(let value) = self { value } else { nil }
    }

    /// Whether the value is JSON `null`.
    public var isNull: Bool { self == .null }

    /// One line of compact JSON with sorted keys.
    public func encoded() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    /// The compact JSON text of `encoded()`.
    public var text: String { String(decoding: encoded(), as: UTF8.self) }

    /// Reads JSON from `data`; throws when it isn't valid JSON.
    public static func decode(_ data: Data) throws -> AgentJSONValue {
        try JSONDecoder().decode(AgentJSONValue.self, from: data)
    }
}

extension AgentJSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, ExpressibleByArrayLiteral,
    ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral
{
    /// A string literal is a JSON string.
    public init(stringLiteral value: String) { self = .string(value) }
    /// A Boolean literal is a JSON Boolean.
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    /// A floating-point literal is a JSON number.
    public init(floatLiteral value: Double) { self = .number(value) }
    /// An integer literal is a JSON number, held as a `Double`.
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    /// An array literal is a JSON array.
    public init(arrayLiteral elements: AgentJSONValue...) { self = .array(elements) }
    /// `nil` is JSON `null`.
    public init(nilLiteral: ()) { self = .null }

    /// A dictionary literal is a JSON object; a repeated key keeps the last value.
    public init(dictionaryLiteral elements: (String, AgentJSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
}
