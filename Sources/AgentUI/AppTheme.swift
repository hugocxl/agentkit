import AgentCore
import AppKit
import Combine

extension ChromeColor {
    /// The color in sRGB.
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

extension AgentTheme {
    /// Hues a host can give its own icons, such as a conversation's, matched to the theme.
    public enum IconHue: String, CaseIterable, Sendable {
        case gray, red, vermilion, orange, yellow, green, mint, teal, cyan, blue, indigo, purple, pink, brown
    }

    /// `hue` as `#rrggbb`: shade 400 on dark themes, 600 on light
    /// themes, with neutral gray using shade 800 on light themes.
    public func iconHex(_ hue: IconHue) -> String {
        switch hue {
        case .gray: return isLight ? "#6c6c71" : "#adadb1"
        case .red: return isLight ? "#d52c36" : "#ff6762"
        case .vermilion: return isLight ? "#d5512f" : "#ff8c5b"
        case .orange: return isLight ? "#d47628" : "#ffa359"
        case .yellow: return isLight ? "#d5a910" : "#ffd452"
        case .green: return isLight ? "#199f43" : "#5ecc71"
        case .mint: return isLight ? "#16a994" : "#61d5c0"
        case .teal: return isLight ? "#17a5af" : "#64d1db"
        case .cyan: return isLight ? "#1ca1c7" : "#68cdf2"
        case .blue: return isLight ? "#1a85d4" : "#69b1ff"
        case .indigo: return isLight ? "#693acf" : "#9d6afb"
        case .purple: return isLight ? "#a631be" : "#d568ea"
        case .pink: return isLight ? "#d32a61" : "#ff678d"
        case .brown: return isLight ? "#956b4f" : "#c3987b"
        }
    }
}

extension AgentCore.RGBColor {
    public var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
    }

    /// The color nearest `color` in sRGB, dropping transparency.
    public init(_ color: NSColor) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        self.init(byte(rgb.redComponent) << 16 | byte(rgb.greenComponent) << 8 | byte(rgb.blueComponent) as UInt32)
    }
}

extension NSColor {
    /// `0xRRGGBB` in sRGB.
    public convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

/// The app's current colors: the chrome palette of the theme chosen for the
/// system's light or dark appearance. Views read its tokens and redraw when
/// `palette` publishes a change; nothing polls.
@MainActor
public final class AgentTheme: ObservableObject {
    /// The theme every view uses unless given another.
    public static let shared = AgentTheme()

    @Published public private(set) var palette: ChromePalette
    /// The terminal colors of the chosen theme.
    @Published public private(set) var scheme: AgentColorScheme
    /// Whether the system appearance is dark, choosing the dark theme.
    @Published public private(set) var systemIsDark: Bool
    @Published public private(set) var accessibility: AccessibilityOptions

    public private(set) var catalog: ThemeCatalog
    public private(set) var darkTheme: String
    public private(set) var lightTheme: String

    @Published public private(set) var interface = Appearance()
    /// Typography, spacing, radii and color overrides; see `AgentStyle`.
    @Published public private(set) var style = AgentStyle()

    /// Applies `style`: its color overrides to this theme, and its typography,
    /// spacing and radii to every view. Open conversations render again.
    public func setStyle(_ style: AgentStyle) {
        let layoutChanged = AgentStyle.current != style
        AgentStyle.current = style
        if self.style != style { self.style = style }
        recolor()
        if layoutChanged { AgentTextScale.invalidate() }
        if !style.colors.followsSystem {
            systemColorsObserver = nil
        } else if systemColorsObserver == nil {
            systemColorsObserver = SystemColorsObserver { [weak self] in
                Task { @MainActor in self?.recolor() }
            }
        }
    }

    /// Whether the theme draws with the system's colors rather than a theme's; see `useSystemAppearance(glass:)`.
    public private(set) var usesSystemAppearance = false

    /// Draws the conversation as the native Mac app around it does: the system's text,
    /// background, separator and accent colors, its red, green and yellow for diffs and
    /// terminal output, and its light or dark appearance, all followed as the person
    /// changes them. With `glass`, the host's own background shows through the panes.
    /// Keeps the style's typography, spacing and radii.
    public func useSystemAppearance(glass: Bool = true) {
        usesSystemAppearance = true
        var style = self.style
        style.colors = .system
        var appearance = Appearance()
        appearance.colorScheme = .auto
        appearance.interfaceStyle = glass ? .glass : interface.interfaceStyle
        appearance.glassPanes = glass
        appearance.animationStyle = interface.animationStyle
        interface = appearance
        followSystem()
        setStyle(style)
        apply()
    }

    /// The terminal and diff colors of the system's `dark` or light appearance, over
    /// `base`'s 256-color palette.
    public static func systemScheme(dark: Bool, over base: AgentColorScheme) -> AgentColorScheme {
        var scheme = base
        guard let appearance = NSAppearance(named: dark ? .darkAqua : .aqua) else { return scheme }
        appearance.performAsCurrentDrawingAppearance {
            func rgb(_ color: NSColor) -> AgentCore.RGBColor {
                let color = color.usingColorSpace(.sRGB) ?? .gray
                func channel(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
                return AgentCore.RGBColor(channel(color.redComponent) << 16 | channel(color.greenComponent) << 8 | channel(color.blueComponent))
            }
            scheme.background = rgb(.windowBackgroundColor)
            scheme.foreground = rgb(.labelColor)
            scheme.selectionBackground = .rgb(rgb(.selectedTextBackgroundColor))
            scheme.palette[1] = rgb(.systemRed)
            scheme.palette[2] = rgb(.systemGreen)
            scheme.palette[3] = rgb(.systemYellow)
            scheme.palette[4] = rgb(.controlAccentColor)
        }
        return scheme
    }

    /// Recolors the scheme in use, which a host may have resolved itself.
    private func recolor() {
        if usesSystemAppearance {
            let base = Self.resolve(catalog: catalog, darkTheme: darkTheme, lightTheme: lightTheme, dark: interfaceIsDark).0
            let scheme = Self.systemScheme(dark: interfaceIsDark, over: base)
            if self.scheme != scheme { self.scheme = scheme }
        }
        let palette = style.colors.apply(to: ChromePalette(scheme: scheme), dark: interfaceIsDark)
        if self.palette != palette { self.palette = palette }
    }

    /// Recolors when the user changes the accent or another system color, while the style follows them.
    private(set) var systemColorsObserver: SystemColorsObserver?

    public var glassEnabled: Bool { interface.interfaceStyle == .glass && !accessibility.reduceTransparency }
    public var glassPanes: Bool { glassEnabled && interface.glassPanes }
    public var paneBackground: NSColor { glassPanes ? .clear : card }
    public var interfaceIsDark: Bool { interface.colorScheme == .auto ? systemIsDark : interface.colorScheme == .dark }

    public func setInterface(_ appearance: Appearance) {
        guard interface.colorScheme != appearance.colorScheme || interface.interfaceStyle != appearance.interfaceStyle ||
              interface.glassPanes != appearance.glassPanes || interface.animationStyle != appearance.animationStyle else { return }
        interface = appearance
        apply()
    }

    private var appearanceObservation: NSKeyValueObservation?
    private var accessibilityObserver: NSObjectProtocol?

    /// A theme that follows the system appearance once `followSystem()` runs.
    /// `systemIsDark` fixes the appearance, for tests and previews.
    public init(
        catalog: ThemeCatalog = ThemeCatalog(entries: []),
        darkTheme: String = ThemeCatalog.defaultDark,
        lightTheme: String = ThemeCatalog.defaultLight,
        systemIsDark: Bool? = nil
    ) {
        let dark = systemIsDark ?? Self.currentSystemIsDark()
        let (scheme, palette) = Self.resolve(catalog: catalog, darkTheme: darkTheme, lightTheme: lightTheme, dark: dark)
        self.catalog = catalog
        self.darkTheme = darkTheme
        self.lightTheme = lightTheme
        self.systemIsDark = dark
        self.scheme = scheme
        self.palette = palette
        self.accessibility = AccessibilityOptions.current()
    }

    /// The colors for `dark` or light appearance; AgentKit's own theme stands in
    /// for a name the catalog does not have.
    public nonisolated static func resolve(
        catalog: ThemeCatalog,
        darkTheme: String,
        lightTheme: String,
        dark: Bool
    ) -> (AgentColorScheme, ChromePalette) {
        catalog.resolve(darkTheme: darkTheme, lightTheme: lightTheme, dark: dark)
    }

    /// Starts following the system appearance and accessibility options.
    public func followSystem() {
        if appearanceObservation == nil, let app = NSApp {
            appearanceObservation = app.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in
                    // A theme shown by a SwiftUI conversation takes its window's appearance instead.
                    guard let self, !self.followsHostAppearance else { return }
                    self.setSystemDark(Self.currentSystemIsDark())
                }
            }
        }
        if accessibilityObserver == nil {
            accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.refreshAccessibility() }
            }
        }
        if !followsHostAppearance { setSystemDark(Self.currentSystemIsDark()) }
        refreshAccessibility()
    }

    /// Whether the view showing the theme sets its light or dark appearance, as a SwiftUI
    /// conversation does from its window and `.preferredColorScheme`, rather than the app's.
    /// The conversation then leaves its appearance to the host instead of forcing the theme's.
    private(set) var followsHostAppearance = false

    /// Takes the light or dark appearance of the view the theme is shown in.
    func followHostAppearance(dark: Bool) {
        followsHostAppearance = true
        setSystemDark(dark)
    }

    /// A theme drawn as the native app around it is, following the appearance of the view
    /// it is shown in: the default of a SwiftUI conversation. Opaque system colors rather than
    /// glass, which would show the windows behind through an inspector; the conversation
    /// leaves its background to the host's column instead.
    static func hostSystem(dark: Bool) -> AgentTheme {
        hostSystem(.system, dark: dark)
    }

    /// The same in `look`: glass panes over the host's background when it asks, and its
    /// pinned light or dark appearance, which the conversation then sets on itself.
    static func hostSystem(_ look: AgentSystemTheme, dark: Bool) -> AgentTheme {
        let pinned = look.colorScheme.map { $0 == .dark }
        let theme = AgentTheme(systemIsDark: pinned ?? dark)
        theme.followsHostAppearance = pinned == nil
        theme.useSystemAppearance(glass: look.glass)
        if let pinned {
            var interface = theme.interface
            interface.colorScheme = pinned ? .dark : .light
            theme.setInterface(interface)
        }
        return theme
    }

    /// Reads the bundled and custom themes off the main thread, then applies
    /// them.
    public func loadCatalog(customDirectory: URL?) async {
        let catalog = await Task.detached(priority: .userInitiated) {
            ThemeCatalog.load(customDirectory: customDirectory)
        }.value
        setCatalog(catalog)
    }

    /// Applies colors already resolved by the host, including custom themes.
    public func setResolvedScheme(_ scheme: AgentColorScheme, interface: Appearance) {
        if self.interface != interface { self.interface = interface }
        if self.scheme != scheme { self.scheme = scheme }
        let palette = style.colors.apply(to: ChromePalette(scheme: scheme), dark: interfaceIsDark)
        if self.palette != palette { self.palette = palette }
        refreshAccessibility()
    }

    public func setCatalog(_ catalog: ThemeCatalog) {
        self.catalog = catalog
        apply()
    }

    /// Applies the theme names saved in Appearance.
    public func setThemes(dark: String, light: String) {
        guard dark != darkTheme || light != lightTheme else { return }
        darkTheme = dark
        lightTheme = light
        apply()
    }

    public func setSystemDark(_ dark: Bool) {
        guard dark != systemIsDark else { return }
        systemIsDark = dark
        apply()
    }

    private func refreshAccessibility() {
        let options = AccessibilityOptions.current()
        if options != accessibility { accessibility = options }
    }

    private func apply() {
        if usesSystemAppearance { recolor(); return }
        let (scheme, resolved) = Self.resolve(catalog: catalog, darkTheme: darkTheme, lightTheme: lightTheme, dark: interfaceIsDark)
        let palette = style.colors.apply(to: resolved, dark: interfaceIsDark)
        if scheme != self.scheme { self.scheme = scheme }
        if palette != self.palette { self.palette = palette }
    }

    /// The name of the theme in use.
    public var currentThemeName: String { interfaceIsDark ? darkTheme : lightTheme }

    private static func currentSystemIsDark() -> Bool {
        let appearance = NSApp?.effectiveAppearance ?? NSAppearance.currentDrawing()
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: Tokens

    public var bg: NSColor { palette.bg.nsColor.withAlphaComponent(glassEnabled ? 0.12 : 1) }
    public var fg: NSColor { palette.fg.nsColor }
    /// Secondary text. Stronger with Increase Contrast.
    public var fgMuted: NSColor {
        increasesContrast ? palette.fg.blended(over: palette.fgMuted, amount: 0.5).nsColor : palette.fgMuted.nsColor
    }
    /// Tertiary text, such as timestamps and placeholders. Secondary text's strength with Increase Contrast.
    public var fgDim: NSColor { increasesContrast ? palette.fgMuted.nsColor : palette.fgDim.nsColor }
    /// Whether the person asked for Increase Contrast, which strengthens dimmed text, borders and fills.
    var increasesContrast: Bool { accessibility.increaseContrast }
    public var surface: NSColor { palette.surface.nsColor.withAlphaComponent(glassEnabled ? 0.28 : palette.surface.alpha) }
    public var border: NSColor {
        increasesContrast ? palette.fg.blended(over: palette.border, amount: 0.35).nsColor : palette.border.nsColor
    }
    public var hover: NSColor { palette.hover.nsColor }
    public var accent: NSColor { palette.accent.nsColor }
    public var accentSoft: NSColor { palette.accentSoft.nsColor }
    public var accentForeground: NSColor { palette.accentForeground.nsColor }
    public var warning: NSColor { palette.warning.nsColor }
    public var danger: NSColor { palette.danger.nsColor }
    /// Information and progress: the system's blue, whatever the theme's accent.
    public var info: NSColor { .systemBlue }
    /// Something finished well: the theme's green.
    public var success: NSColor { palette.diffAdd.nsColor }
    public var diffAdd: NSColor { palette.diffAdd.nsColor }
    public var diffRemove: NSColor { palette.diffRemove.nsColor }
    public var diffHunk: NSColor { palette.diffHunk.nsColor }

    /// The foreground at `alpha`.
    /// Hairlines and fills drawn this way double in strength with Increase Contrast.
    public func fg(alpha: CGFloat) -> NSColor { palette.fg.withAlpha(increasesContrast ? min(alpha * 2, 1) : alpha).nsColor }

    /// Pane cards: lighter than the window in dark themes, and the theme's own
    /// background in light ones, where the window darkens instead.
    public var card: NSColor { Self.card(palette).nsColor.withAlphaComponent(glassPanes ? 0.12 : 1) }
    /// The window background behind the pane cards, shared by the sidebar.
    public var chrome: NSColor { Self.chrome(palette).nsColor.withAlphaComponent(glassEnabled ? 0.18 : 1) }
    /// Card borders: 95% border over the background (about `#282827`).
    public var cardBorder: NSColor { Self.cardBorder(palette).nsColor }
    /// Raised surfaces such as the Settings sidebar and popovers.
    public var raised: NSColor { palette.raised.nsColor.withAlphaComponent(glassEnabled ? 0.25 : 1) }
    /// Surfaces floating over the window, such as the command palette: a
    /// faint tint of the background in light themes, raised in dark ones.
    public var floating: NSColor { (Self.isLight(palette) ? Self.tint(palette) : palette.raised).nsColor.withAlphaComponent(glassEnabled ? 0.3 : 1) }
    /// A stable readability tint for the palette, independent of Interface style.
    public var commandPaletteBackground: NSColor {
        floating.withAlphaComponent(accessibility.reduceTransparency ? 1 : (isLight ? 0.78 : 0.72))
    }
    /// Composer elevation brightens light themes while retaining the dark surface.
    var agentComposer: NSColor {
        let color = isLight ? ChromeColor(red: 1, green: 1, blue: 1).blended(over: palette.bg, amount: 0.65).nsColor : floating
        return glassEnabled ? color.withAlphaComponent(0.3) : color
    }
    /// What lies under every glass surface in the Glass interface style:
    /// HUD vibrancy sampling the desktop, under a plate that desaturates it
    /// toward the raised color in dark themes or whitens it with the canvas
    /// in light ones. Panes sample this, so the desktop's colors still
    /// project through their glass.
    public func windowBackdrop(isKey: Bool) -> GlassRecipe {
        let canvas = palette.bg.nsColor
        if isLight {
            return GlassRecipe(tint: .clear, fill: GlassPlane(canvas.withAlphaComponent(isKey ? 0.8 : 0.85)))
        }
        return GlassRecipe(tint: .clear, fill: GlassPlane(palette.raised.nsColor.withAlphaComponent(isKey ? 0.75 : 0.8)))
    }

    /// The window chrome between the glass surfaces: a canvas tint over the
    /// backdrop, darkened further in dark themes. It is cut out under every
    /// pane, so their glass sees the backdrop alone.
    public func windowVeil(isKey: Bool) -> GlassRecipe {
        let canvas = palette.bg.nsColor
        if isLight {
            return GlassRecipe(tint: canvas.withAlphaComponent(isKey ? 0.75 : 0.8))
        }
        return GlassRecipe(
            tint: canvas.withAlphaComponent(0.85),
            fill: isKey ? GlassPlane(NSColor.black.withAlphaComponent(0.3), blend: "overlayBlendMode") : GlassPlane(NSColor.black.withAlphaComponent(0.2))
        )
    }

    /// A pane's glass when glass panes are on: glass with a faint canvas
    /// tint and no border, so the desktop's colors project through it and
    /// its edges catch the light. The active pane in a light theme sits on
    /// a raised plate; other panes sit under a darker or lighter veil.
    public func paneGlass(isKey: Bool, isActive: Bool) -> GlassRecipe {
        let canvas = palette.bg.nsColor
        if isLight {
            let raised = palette.raised.nsColor
            let fill: GlassPlane? = switch (isKey, isActive) {
            case (true, true): GlassPlane(raised.withAlphaComponent(0.5))
            case (true, false): GlassPlane(fg(alpha: 0.05), blend: "plusD")
            case (false, _): GlassPlane(raised.withAlphaComponent(0.4))
            }
            return GlassRecipe(tint: canvas.withAlphaComponent(0.1), backdrop: isKey && isActive ? GlassPlane(raised.withAlphaComponent(0.85)) : nil, fill: fill)
        }
        return GlassRecipe(
            tint: canvas.withAlphaComponent(0.35),
            backdrop: GlassPlane(NSColor.black.withAlphaComponent(isKey ? 0.2 : 0.6)),
            fill: isKey && !isActive ? GlassPlane(NSColor.black.withAlphaComponent(0.2)) : nil
        )
    }

    /// Whether the palette is a light one.
    public var isLight: Bool { Self.isLight(palette) }
    /// Pills and chips at rest.
    public var pill: NSColor { surface }
    /// Pills and chips under the pointer.
    public var pillHover: NSColor { hover }
    /// The selected sidebar card's fill: the classic surface, opaque in the
    /// glass interface too.
    public var sidebarSelection: NSColor { palette.surface.nsColor }
    /// The fill of rows in an inset settings card.
    public var rowFill: NSColor { fg(alpha: 0.065) }
    /// The edge of an inset settings card.
    public var rowBorder: NSColor { fg(alpha: 0.06) }
    /// Lines between rows of an inset card.
    public var separator: NSColor { fg(alpha: 0.10) }
    /// A selected list or sidebar row.
    public var selection: NSColor { fg(alpha: 0.10) }
    /// The off track of a switch and a selected segment.
    public var control: NSColor { fg(alpha: 0.18) }
    /// Button fill.
    public var button: NSColor { fg(alpha: 0.16) }

    public nonisolated static func card(_ palette: ChromePalette) -> ChromeColor {
        isLight(palette) ? palette.bg : tint(palette)
    }

    public nonisolated static func chrome(_ palette: ChromePalette) -> ChromeColor {
        isLight(palette) ? tint(palette) : palette.bg
    }

    /// 2.5% foreground over the background (about `#161616` in the default theme).
    private nonisolated static func tint(_ palette: ChromePalette) -> ChromeColor {
        palette.fg.blended(over: palette.bg, amount: 0.025)
    }

    private nonisolated static func isLight(_ palette: ChromePalette) -> Bool {
        palette.bg.lightness > palette.fg.lightness
    }

    public nonisolated static func cardBorder(_ palette: ChromePalette) -> ChromeColor {
        palette.border.blended(over: palette.bg, amount: 0.95)
    }

    /// The window appearance matching the palette, so system controls and
    /// menus draw light or dark like the theme.
    public var nsAppearance: NSAppearance? { Self.nsAppearance(palette) }

    /// The appearance for `palette`. `$palette` publishes before the new
    /// value is stored, so its subscribers pass the value they receive.
    public nonisolated static func nsAppearance(_ palette: ChromePalette) -> NSAppearance? {
        NSAppearance(named: palette.isLight ? .aqua : .darkAqua)
    }
}

/// The accessibility display options the chrome follows.
public struct AccessibilityOptions: Equatable, Sendable {
    public var reduceTransparency: Bool
    public var increaseContrast: Bool
    public var reduceMotion: Bool

    public init(reduceTransparency: Bool = false, increaseContrast: Bool = false, reduceMotion: Bool = false) {
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        self.reduceMotion = reduceMotion
    }

    @MainActor
    public static func current() -> AccessibilityOptions {
        let workspace = NSWorkspace.shared
        return AccessibilityOptions(
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion
        )
    }
}

/// How one glass surface is layered: the glass's tint, a plate under the
/// glass and a blend over it.
public struct GlassRecipe: Equatable {
    public var tint: NSColor
    public var backdrop: GlassPlane?
    public var fill: GlassPlane?

    public init(tint: NSColor, backdrop: GlassPlane? = nil, fill: GlassPlane? = nil) {
        self.tint = tint
        self.backdrop = backdrop
        self.fill = fill
    }
}

extension GlassView {
    /// Applies `recipe`'s tint and planes.
    func apply(_ recipe: GlassRecipe) {
        tint = recipe.tint
        backdrop = recipe.backdrop
        fill = recipe.fill
    }
}
