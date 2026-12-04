import Foundation

/// A path on the server's computer, which may not be this one. It is never
/// resolved locally; the server checks it again before use.
public struct ServerPath: RawRepresentable, Hashable, Comparable, Codable, Sendable,
    CustomStringConvertible, ExpressibleByStringLiteral {
    /// The path as the server spells it.
    public var rawValue: String

    /// A path, unchecked.
    public init(rawValue: String) { self.rawValue = rawValue }
    /// A path, unchecked.
    public init(_ value: String) { self.rawValue = value }
    /// A path written as a literal, unchecked.
    public init(stringLiteral value: String) { self.rawValue = value }

    /// An absolute path, validated by `validateAbsolute()`.
    public init(absolute value: String) throws(ErrorCode) {
        self.rawValue = value
        try validateAbsolute()
    }

    /// The path as the server spells it.
    public var description: String { rawValue }
    /// Orders paths by their text.
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Whether it starts with `/`.
    public var isAbsolute: Bool { rawValue.hasPrefix("/") }
    /// Its length in UTF-8 bytes, the unit `AgentLimits.maxPathBytes` counts.
    public var byteCount: Int { rawValue.utf8.count }
    /// Whether the path contains a byte that cannot appear in a filesystem name.
    public var containsNul: Bool { rawValue.utf8.contains(0) }

    /// The last non-empty component, or the whole path when it has none.
    public var lastComponent: String {
        rawValue.split(separator: "/", omittingEmptySubsequences: true).last.map(String.init) ?? rawValue
    }

    /// The path with `component` added after a `/`.
    public func appending(_ component: String) -> ServerPath {
        if rawValue.hasSuffix("/") { return ServerPath(rawValue + component) }
        return ServerPath(rawValue + "/" + component)
    }

    /// Not empty. The rule for paths whose shape the server checks itself.
    public func validate() throws(ErrorCode) {
        if rawValue.isEmpty { throw .badPath }
    }

    /// Starts with `/`, has no NUL, and fits `AgentLimits.maxPathBytes`.
    public func validateAbsolute() throws(ErrorCode) {
        if !isAbsolute || byteCount > AgentLimits.maxPathBytes || containsNul { throw .badPath }
    }

    /// Relative to a project folder (empty is the folder itself), without NUL.
    public func validateRelative() throws(ErrorCode) {
        if isAbsolute || byteCount > AgentLimits.maxPathBytes || containsNul { throw .badPath }
    }

    /// One path component: not empty, `.` or `..`, and without `/` or NUL.
    public func validateComponent() throws(ErrorCode) {
        if rawValue.isEmpty || rawValue == "." || rawValue == ".." || rawValue.contains("/") || containsNul {
            throw .badPath
        }
    }
}
