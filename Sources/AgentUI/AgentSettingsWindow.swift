import AgentCore
import AppKit
import SwiftUI

/// Agent settings in a window of their own: `AgentSettingsView` over an
/// `AgentProvidersModel`. It works through an `AgentProviderManagement`, so it serves a
/// local `AgentWorkspace` and a remote backend alike.
@MainActor
public final class AgentSettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: AgentSettingsWindowController?

    /// Shows the settings window for `management`'s providers, reusing the open window,
    /// on `provider`'s page when one is named, or with the Add Provider form. `runCommand`
    /// runs a provider's sign-in where the person can type, such as the host's terminal;
    /// without it Terminal opens.
    @discardableResult
    public static func show(_ management: AgentProviderManagement, provider: String? = nil, addProvider: Bool = false,
                            theme: AgentTheme? = nil, runCommand: ((String) -> Void)? = nil) -> AgentSettingsWindowController {
        show(AgentProvidersModel(management, runCommand: runCommand), provider: provider, addProvider: addProvider, theme: theme)
    }

    /// Shows the settings window for a model the host keeps, such as one its own views also draw.
    @discardableResult
    public static func show(_ model: AgentProvidersModel, provider: String? = nil, addProvider: Bool = false,
                            theme: AgentTheme? = nil) -> AgentSettingsWindowController {
        let controller = shared ?? AgentSettingsWindowController()
        shared = controller
        controller.present(model, theme: theme ?? .shared)
        controller.navigation.show(provider)
        controller.navigation.addingProvider = addProvider
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return controller
    }

    /// The providers the window shows.
    public private(set) var model: AgentProvidersModel?
    /// Which page it shows.
    public let navigation = AgentSettingsNavigation()

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Agents"
        window.minSize = NSSize(width: 560, height: 420)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.setFrameAutosaveName("AgentKit.AgentSettings")
        super.init(window: window)
        window.delegate = self
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    /// Shows `model`, replacing what another backend's providers showed.
    private func present(_ model: AgentProvidersModel, theme: AgentTheme) {
        window?.appearance = theme.nsAppearance
        guard model !== self.model else { return }
        self.model = model
        let host = NSHostingController(rootView: AgentSettingsView(model: model, navigation: navigation, theme: theme))
        host.sceneBridgingOptions = [.title, .toolbars]
        let frame = window?.frame
        contentViewController = host
        if let frame { window?.setFrame(frame, display: false) }
    }

    /// Opens `provider`'s page, or the providers when nil.
    public func showProvider(_ provider: String?) { navigation.show(provider) }

    /// Shows the Add Provider form.
    public func addProvider() { navigation.addingProvider = true }

    /// Coming back to settings is when a sign-in or install finished in Terminal or a
    /// browser is most likely, so the providers that need it are checked again.
    public func windowDidBecomeKey(_ notification: Notification) {
        model?.recheck()
    }

    public func windowWillClose(_ notification: Notification) {
        // The view stops reading the backend once it leaves the window.
        contentViewController = nil
        model = nil
    }
}
