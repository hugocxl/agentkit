import Foundation

/// Whether the interface follows the system's light or dark appearance or keeps one.
public enum InterfaceColorScheme: String, Codable, Sendable, CaseIterable {
    case auto, light, dark
}

/// The interface's look: classic, or glass materials.
public enum InterfaceStyle: String, Codable, Sendable, CaseIterable {
    case classic, glass
}

/// How the interface animates: snappy, natural, or not at all.
public enum InterfaceAnimation: String, Codable, Sendable, CaseIterable {
    case snappy, natural, off
}

/// Appearance options shared by all conversation surfaces.
public struct Appearance: Equatable, Sendable {
    /// Light, dark, or following the system.
    public var colorScheme: InterfaceColorScheme = .auto
    /// Classic, or glass materials.
    public var interfaceStyle: InterfaceStyle = .classic
    /// Whether panes show the glass material too, rather than only the chrome around them.
    public var glassPanes = false
    /// How the interface animates.
    public var animationStyle: InterfaceAnimation = .natural
    /// The default appearance: following the system, classic, with natural animation.
    public init() {}
}
