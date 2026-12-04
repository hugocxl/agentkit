import CryptoKit
import Foundation

/// An identifier made of a UUID, written in lowercase.
public protocol UUIDIdentifier: Hashable, Comparable, Codable, Sendable, CustomStringConvertible {
    var uuid: UUID { get }
    init(uuid: UUID)
}

extension UUIDIdentifier {
    /// A new random identifier.
    public init() { self.init(uuid: UUID()) }

    /// Parses a UUID string in either case; `nil` when it isn't one.
    public init?(string: String) {
        guard let uuid = UUID(uuidString: string) else { return nil }
        self.init(uuid: uuid)
    }

    /// The UUID in lowercase, as identifiers are written.
    public var description: String { uuid.uuidString.lowercased() }

    /// Orders by the UUID's text, so sorted lists are the same on every build.
    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.uuid.uuidString < rhs.uuid.uuidString
    }

    /// Reads a UUID string; anything else throws.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let uuid = UUID(uuidString: text) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a UUID: \(text)")
        }
        self.init(uuid: uuid)
    }

    /// Writes the UUID in lowercase.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}

/// Identifies a project: the folder a set of conversations works in.
public struct ProjectId: UUIDIdentifier {
    /// The underlying UUID.
    public let uuid: UUID
    /// The project identified by `uuid`.
    public init(uuid: UUID) { self.uuid = uuid }

    /// The same ID every time for one folder, however its path is spelled: a host that keeps
    /// one workspace per document or folder needs no record of which ID it gave it.
    public init(stableFor directory: URL) {
        self.init(hashing: directory.resolvingSymlinksInPath().standardizedFileURL.path)
    }

    /// The same ID every time for one name, for a project that is no folder, such as an
    /// app-wide assistant. It is the first 16 bytes of the SHA-256 of the name's UTF-8, so
    /// an app that derived its own ID that way keeps its conversations.
    ///
    /// ```swift
    /// let project = ProjectId(named: Bundle.main.bundleIdentifier ?? "Planner")
    /// ```
    public init(named name: String) {
        self.init(hashing: name)
    }

    private init(hashing text: String) {
        let bytes = Array(SHA256.hash(data: Data(text.utf8)).prefix(16))
        var uuid: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &uuid) { $0.copyBytes(from: bytes) }
        self.init(uuid: UUID(uuid: uuid))
    }
}

/// Identifies a conversation.
public struct SessionId: UUIDIdentifier {
    /// The underlying UUID.
    public let uuid: UUID
    /// The conversation identified by `uuid`.
    public init(uuid: UUID) { self.uuid = uuid }
}

/// Identifies one operation, such as a request a client may send again.
public struct OperationId: UUIDIdentifier {
    /// The underlying UUID.
    public let uuid: UUID
    /// The operation identified by `uuid`.
    public init(uuid: UUID) { self.uuid = uuid }
}

extension UUIDIdentifier {
    /// Parses a UUID with or without hyphens, in any case, as hand-edited
    /// settings and `uuidgen` output spell them.
    public init?(_ text: String) {
        guard let uuid = parseUUID(text) else { return nil }
        self.init(uuid: uuid)
    }

    /// For `CodingKeyRepresentable`: ids are JSON object keys.
    public var codingKey: CodingKey { IdentifierCodingKey(stringValue: description) }

    /// For `CodingKeyRepresentable`: reads an identifier used as a JSON object key.
    public init?<T: CodingKey>(codingKey: T) { self.init(codingKey.stringValue) }
}


extension ProjectId: CodingKeyRepresentable {}
extension SessionId: CodingKeyRepresentable {}
extension OperationId: CodingKeyRepresentable {}

private struct IdentifierCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

func parseUUID(_ text: String) -> UUID? {
    if let uuid = UUID(uuidString: text) { return uuid }
    let hex = text.replacingOccurrences(of: "-", with: "")
    guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
    let characters = Array(hex)
    let groups = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(characters[$0]) }
    return UUID(uuidString: groups.joined(separator: "-"))
}
