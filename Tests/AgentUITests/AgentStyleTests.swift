import AgentCore
import AppKit
import XCTest
@testable import AgentUI

@MainActor
final class AgentStyleTests: XCTestCase {
    override func tearDown() {
        AgentTheme(systemIsDark: true).setStyle(AgentStyle())
        super.tearDown()
    }

    func testSystemAppearanceDrawsWithSystemColorsAndKeepsTheStyle() throws {
        let theme = AgentTheme(systemIsDark: true)
        var style = AgentStyle()
        style.spacing.gutter = 12
        theme.setStyle(style)
        theme.useSystemAppearance()
        XCTAssertTrue(theme.usesSystemAppearance)
        XCTAssertEqual(theme.style.spacing.gutter, 12, "Typography and spacing stay the host's")
        XCTAssertTrue(theme.style.colors.followsSystem)
        XCTAssertTrue(theme.interface.glassPanes)
        let appearance = try XCTUnwrap(NSAppearance(named: theme.interfaceIsDark ? .darkAqua : .aqua))
        var green = NSColor.clear
        appearance.performAsCurrentDrawingAppearance { green = NSColor.systemGreen.usingColorSpace(.sRGB) ?? .clear }
        let shown = try XCTUnwrap(theme.scheme.palette[2])
        XCTAssertEqual(CGFloat((shown.value >> 8) & 0xff) / 255, green.greenComponent, accuracy: 0.01,
                       "Diffs and terminal output use the system's green")
        XCTAssertNotNil(theme.scheme.selectionBackground)
    }

    func testDefaultStyleKeepsTheDesktopGeometryAndFonts() {
        AgentTheme(systemIsDark: true).setStyle(AgentStyle())
        XCTAssertEqual(Metrics.gutter, 8)
        XCTAssertEqual(Metrics.cardRadius, 10)
        XCTAssertEqual(Metrics.controlHeight, 24)
        XCTAssertEqual(GlassView.Style.agentComposer.cornerRadius, 20)
        XCTAssertEqual(AppFont.body.pointSize, 13)
        XCTAssertEqual(AppFont.body.familyName, NSFont.systemFont(ofSize: 13).familyName)
        XCTAssertEqual(AgentFont.system(14).pointSize, 14)
    }

    func testStyleSetsGeometryRadiiAndChromeFontSizes() {
        var style = AgentStyle()
        style.spacing.gutter = 12
        style.radii = .uniform(0)
        style.controls.height = 30
        style.typography.fontSize = 15
        AgentTheme(systemIsDark: true).setStyle(style)
        XCTAssertEqual(Metrics.gutter, 12)
        XCTAssertEqual(Metrics.cardRadius, 0)
        XCTAssertEqual(AgentMessageShape.radius, 0)
        XCTAssertEqual(GlassView.Style.agentPanel.cornerRadius, 0)
        XCTAssertEqual(AgentPanelMetrics.rowRadius, 0, "A row's radius never goes negative")
        XCTAssertEqual(Metrics.controlHeight, 30)
        XCTAssertEqual(AppFont.body.pointSize, 15)
        XCTAssertEqual(AppFont.footnote.pointSize, 12.5, "Smaller sizes keep their proportion on a half-point grid")
    }

    func testFontFamiliesApplyAndMissingFamiliesFallBack() {
        var style = AgentStyle()
        style.typography.fontFamily = "Helvetica Neue"
        style.typography.monospacedFontFamily = "Menlo"
        AgentTheme(systemIsDark: true).setStyle(style)
        XCTAssertEqual(AppFont.body.familyName, "Helvetica Neue")
        XCTAssertEqual(AgentFont.system(14).familyName, "Helvetica Neue")
        XCTAssertEqual(AppFont.mono(12).familyName, "Menlo")
        XCTAssertEqual(AgentInlineCodeLayout.font(size: 12).familyName, "Menlo")
        let bold = AppFont.system(13, weight: .bold)
        XCTAssertTrue(bold.fontDescriptor.symbolicTraits.contains(.bold), "The nearest face to the weight is chosen")

        style.typography.fontFamily = "No Such Family 7d1e"
        AgentTheme(systemIsDark: true).setStyle(style)
        XCTAssertEqual(AppFont.body.familyName, NSFont.systemFont(ofSize: 13).familyName)
    }

    func testConversationFontSizeRendersMarkdownAgain() throws {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let cache = AgentMarkdownRenderCache()
        let blocks = AgentMarkdown.blocks("Body")
        let normal = AgentMarkdown.render(blocks, theme: theme, cache: cache)
        XCTAssertEqual(try XCTUnwrap(normal.attribute(.font, at: 0, effectiveRange: nil) as? NSFont).pointSize, 14)
        var style = AgentStyle()
        style.typography.conversationFontSize = 16
        style.typography.fontFamily = "Helvetica Neue"
        theme.setStyle(style)
        let restyled = AgentMarkdown.render(blocks, theme: theme, cache: cache)
        let font = try XCTUnwrap(restyled.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(font.pointSize, 16)
        XCTAssertEqual(font.familyName, "Helvetica Neue", "A cached render is not reused after the style changes")
    }

    func testColorOverridesRecolorTheThemeAndDeriveTints() {
        let theme = AgentTheme(systemIsDark: true)
        let original = theme.palette
        let accent = ChromeColor(hex: 0xFF_FF_FF)
        let background = ChromeColor(hex: 0x10_20_30)
        theme.setStyle(AgentStyle(colors: .init(dark: ChromePaletteOverrides(background: background, accent: accent))))
        XCTAssertEqual(theme.palette.accent, accent)
        XCTAssertEqual(theme.palette.accentSoft, accent.withAlpha(0.1))
        XCTAssertEqual(theme.palette.accentForeground, ChromeColor(red: 0, green: 0, blue: 0), "Text on a light accent turns dark")
        XCTAssertEqual(theme.palette.bg, background)
        XCTAssertEqual(theme.palette.border, original.fg.blended(over: background, amount: 0.12))
        XCTAssertEqual(theme.palette.fg, original.fg)
        XCTAssertEqual(theme.palette.danger, original.danger)

        theme.setStyle(AgentStyle(colors: .init(light: ChromePaletteOverrides(accent: accent))))
        XCTAssertEqual(theme.palette, original, "A dark theme ignores light overrides")
        theme.setStyle(AgentStyle())
        XCTAssertEqual(theme.palette, original)
    }

    func testSystemColorsFollowTheAppearanceUnderExplicitOverrides() throws {
        func resolved(_ color: NSColor, dark: Bool) throws -> ChromeColor {
            var result: ChromeColor?
            try XCTUnwrap(NSAppearance(named: dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
                let rgb = color.usingColorSpace(.sRGB) ?? color
                result = ChromeColor(red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: rgb.alphaComponent)
            }
            return try XCTUnwrap(result)
        }
        for dark in [true, false] {
            let theme = AgentTheme(systemIsDark: dark)
            theme.setStyle(AgentStyle(colors: .system))
            XCTAssertEqual(theme.palette.bg, try resolved(.windowBackgroundColor, dark: dark))
            XCTAssertEqual(theme.palette.fg, try resolved(.labelColor, dark: dark))
            XCTAssertEqual(theme.palette.fgMuted, try resolved(.secondaryLabelColor, dark: dark))
            XCTAssertEqual(theme.palette.accent, try resolved(.controlAccentColor, dark: dark))
            XCTAssertEqual(theme.palette.warning, try resolved(.systemOrange, dark: dark))
            XCTAssertEqual(theme.isLight, !dark, "The window background keeps the theme's lightness")
        }

        let theme = AgentTheme(systemIsDark: true)
        let accent = ChromeColor(hex: 0xFF_00_FF)
        var colors = AgentStyle.Colors.system
        colors.dark.accent = accent
        theme.setStyle(AgentStyle(colors: colors))
        XCTAssertEqual(theme.palette.accent, accent, "An explicit override wins over the system's color")
        XCTAssertEqual(theme.palette.fg, try resolved(.labelColor, dark: true))
    }

    func testSystemColorsObserveSystemColorChangesOnlyWhileFollowed() {
        let theme = AgentTheme(systemIsDark: true)
        theme.setStyle(AgentStyle(colors: .system))
        XCTAssertNotNil(theme.systemColorsObserver, "An accent change recolors the theme")
        theme.setStyle(AgentStyle())
        XCTAssertNil(theme.systemColorsObserver)

        let changed = expectation(description: "system colors changed")
        let observer = SystemColorsObserver { changed.fulfill() }
        NotificationCenter.default.post(name: NSColor.systemColorsDidChangeNotification, object: nil)
        wait(for: [changed], timeout: 1)
        withExtendedLifetime(observer) {}
    }

    /// A theme changed from inside a main-queue job reaches views while that job runs the
    /// run loop, as XCTest does running a test after an async one, or a modal session does:
    /// the main queue isn't drained again inside its own job, so delivering through it
    /// failed `testStyleChangeNotifiesThemedViews` in full batches.
    func testThemeChangesReachViewsFromInsideAMainQueueJob() {
        _ = NSApplication.shared
        let finished = expectation(description: "finished")
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let theme = AgentTheme(systemIsDark: true)
                let view = ThemedView()
                view.theme = theme
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless],
                                      backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.contentView = view
                var changes = 0
                view.onColorsChange = { changes += 1 }
                theme.setStyle(AgentStyle(colors: .init(ChromePaletteOverrides(accent: ChromeColor(hex: 0x00_FF_00)))))
                let deadline = Date().addingTimeInterval(2)
                while changes == 0, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
                XCTAssertEqual(changes, 1, "The accent override reached the view")
                window.close()
                finished.fulfill()
            }
        }
        wait(for: [finished], timeout: 5)
    }

    func testStyleChangeNotifiesThemedViews() {
        _ = NSApplication.shared
        let theme = AgentTheme(systemIsDark: true)
        let view = ThemedView()
        view.theme = theme
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }
        var changes = 0
        let recolored = expectation(description: "recolored")
        view.onColorsChange = {
            changes += 1
            if changes == 1 { recolored.fulfill() }
        }
        let notified = expectation(forNotification: .agentTextScaleDidChange, object: nil)
        let revision = AgentTextScale.revision
        theme.setStyle(AgentStyle(colors: .init(ChromePaletteOverrides(accent: ChromeColor(hex: 0x00_FF_00)))))
        var style = theme.style
        style.spacing.message = 40
        theme.setStyle(style)
        // Views hear of a change on the main run loop, after the theme stored it: wait for
        // the delivery, then for everything queued with it, so a second, wrong delivery
        // would be counted too.
        wait(for: [notified, recolored], timeout: 5)
        let drained = expectation(description: "run loop drained")
        RunLoop.main.perform { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        XCTAssertGreaterThan(AgentTextScale.revision, revision)
        XCTAssertEqual(changes, 1, "The accent override reached the view once")
        XCTAssertEqual(AgentTranscriptLayout().spacing, 40)
    }
}
