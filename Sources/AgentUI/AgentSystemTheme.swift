import SwiftUI

/// A ready-made look for the SwiftUI conversations inside a view, drawn with the system's
/// colors and accent as the native app around them is: `.system`, the default, or `.glass`.
///
/// ```swift
/// .inspector(isPresented: $showsAgent) {
///     AgentChatView(folder: projectFolder)
///         .agentTheme(.glass)                      // blends with the inspector's background
/// }
///
/// // A dark-only app pins the look to its scheme, whatever the system's:
/// AgentChatView(folder: projectFolder).agentTheme(.glass.colorScheme(.dark))
/// ```
///
/// Each conversation makes its own `AgentTheme` for it, so changing the look redraws only
/// the conversations inside. Pass an `AgentTheme` to `.agentTheme(_:)` instead to share a
/// theme with AppKit conversations or choose AgentKit's palettes.
public struct AgentSystemTheme: Hashable, Sendable {
    /// Whether the panes are translucent, so the host's background shows through.
    public var glass: Bool
    /// The light or dark appearance the conversation keeps; nil follows its window and
    /// `.preferredColorScheme`, as the system look does by default.
    public var colorScheme: SwiftUI.ColorScheme?

    /// Opaque system colors, with the background left to the host's column: the default.
    public static let system = AgentSystemTheme(glass: false, colorScheme: nil)

    /// Translucent panes over the host's own background, the way the apps built on AgentKit
    /// show it in a SwiftUI `.inspector`: the cards and composer blend with the inspector's
    /// material with no seam at its edge. With Reduce Transparency on, the panes are opaque.
    public static let glass = AgentSystemTheme(glass: true, colorScheme: nil)

    /// This look kept in `scheme` whatever the window's appearance; nil follows the window.
    public func colorScheme(_ scheme: SwiftUI.ColorScheme?) -> AgentSystemTheme {
        var look = self
        look.colorScheme = scheme
        return look
    }
}

extension View {
    /// Draws the conversations inside with a ready-made system look: `.system`, the
    /// default, or `.glass`, translucent over the host's background. See `AgentSystemTheme`.
    ///
    /// ```swift
    /// AgentChatView(agent).agentTheme(.glass)
    /// ```
    public func agentTheme(_ look: AgentSystemTheme) -> some View {
        environment(\.agentSystemTheme, look)
    }
}

private struct AgentSystemThemeKey: EnvironmentKey { static let defaultValue = AgentSystemTheme.system }

extension EnvironmentValues {
    /// The look set with `.agentTheme(_:)` given an `AgentSystemTheme`; an `AgentTheme` set
    /// with `.agentTheme(_:)` takes precedence.
    public var agentSystemTheme: AgentSystemTheme {
        get { self[AgentSystemThemeKey.self] }
        set { self[AgentSystemThemeKey.self] = newValue }
    }
}
