import AgentCore
import AppKit
import SwiftUI

/// A native conversation and composer in SwiftUI.
///
/// Give it a connection and it owns the conversation's controller: it builds one when the
/// view appears, replaces it when the connection's session changes, and releases it, saving
/// the draft, when the view goes away. The agent keeps working while the view is hidden.
///
/// ```swift
/// .inspector(isPresented: $showsAgent) {
///     AgentConversationView(connection: connection)
/// }
/// ```
///
/// With no `.agentTheme(_:)`, it draws as the native app around it does: the system's text,
/// and accent colors over the host's own background, light or dark as its window and `.preferredColorScheme`
/// are, and Increase Contrast, all followed live. It fills the room its container proposes,
/// and in a sheet, popover or stack that proposes none it takes 380 × 560 pt.
///
/// Inside it, Escape stops the agent, ⌘F finds in the conversation, and ⌘G and ⇧⌘G step
/// through the matches. Add `AgentConversationCommands` to the app's `.commands` for menu
/// items. Configure it with `.agentTheme(_:)`, `.agentStyle(_:)`, `.agentHostServices(_:)`,
/// `.onAgentConversationChange(_:)` and `.onAgentNewConversation(_:)`.
///
/// To get the folder-backed conversation with a local CLI in one line, import `AgentKit`
/// and use `AgentChatView(folder:)`.
@MainActor
public struct AgentConversationView: View {
    private let source: AgentConversationSource
    @State private var owned: AgentConversationViewController?

    /// A conversation over `connection`, whose controller the view owns. A connection to
    /// another session replaces the conversation shown; no `.id(_:)` is needed.
    public init(connection: AgentConnection) {
        source = .connection(connection)
    }

    /// Shows a controller the host owns and keeps, such as one held by a model object that
    /// also starts new conversations. Passing another controller replaces the one shown.
    /// The view never disposes a controller it was given.
    public init(controller: AgentConversationViewController) {
        source = .controller(controller)
    }

    /// The conversation, hosted from AppKit, with the focused value menu commands act on.
    public var body: some View {
        AgentConversationRepresentable(source: source) { controller in owned = controller }
            .focusedSceneValue(\.agentConversation, source.controller ?? owned)
    }
}

/// Where the shown controller comes from.
enum AgentConversationSource {
    case connection(AgentConnection)
    case controller(AgentConversationViewController)

    @MainActor var controller: AgentConversationViewController? {
        if case .controller(let controller) = self { return controller }
        return nil
    }
}

// MARK: - Configuration

extension View {
    /// The theme of the `AgentConversationView`s inside, in place of the default, which
    /// draws as the native app around it does. The view never changes the theme: one whose
    /// color scheme is `.auto` stays light or dark as the system is, so it can be shared with
    /// AppKit conversations and other windows. Without `.agentTheme(_:)`, the view takes its
    /// window's appearance and `.preferredColorScheme` instead.
    ///
    /// ```swift
    /// let theme = AgentTheme()        // AgentKit's own palette instead of the system's
    /// AgentConversationView(connection: connection)
    ///     .agentTheme(theme)
    /// ```
    public func agentTheme(_ theme: AgentTheme) -> some View {
        environment(\.agentTheme, theme)
    }

    /// Typography, spacing, radii and color overrides for the conversations inside, such as
    /// `.compact` for a narrow inspector. Typography, spacing and radii are app-wide: the last
    /// style set wins, so give every conversation the same one. With the default system look,
    /// a style without color overrides keeps the system's colors.
    ///
    /// ```swift
    /// var style = AgentStyle.compact
    /// style.typography.fontFamily = "Inter"
    /// AgentChatView(folder: folder).agentStyle(style)
    /// ```
    public func agentStyle(_ style: AgentStyle) -> some View {
        environment(\.agentStyle, style)
    }

    /// Connects the conversations inside to the app: opening files and links, running
    /// commands, showing notices. Read when a conversation is created.
    ///
    /// ```swift
    /// var host = AgentHostServices()
    /// host.openFile = { path, line, column in editor.open(path, line: line) }
    /// AgentConversationView(connection: connection).agentHostServices(host)
    /// ```
    public func agentHostServices(_ services: AgentHostServices) -> some View {
        environment(\.agentHostServices, services)
    }

    /// Calls `action` when a conversation inside changes its title, provider or activity:
    /// once per change, never once per streamed word.
    ///
    /// ```swift
    /// AgentConversationView(connection: connection)
    ///     .onAgentConversationChange { title = $0.title }
    /// ```
    public func onAgentConversationChange(_ action: @escaping @MainActor (AgentConversationState) -> Void) -> some View {
        environment(\.agentConversationChange, action)
    }

    /// Calls `action` when the person asks a conversation inside for a new one, with `/new`
    /// or its New Conversation button, with the provider, model and effort it should start with.
    /// Show a connection to a new session to replace the conversation.
    ///
    /// ```swift
    /// AgentConversationView(connection: connection)
    ///     .onAgentNewConversation { start in
    ///         connection = backend.connect(provider: start.provider, providerID: start.providerID)
    ///     }
    /// ```
    public func onAgentNewConversation(_ action: @escaping @MainActor (AgentComposerPreferences) -> Void) -> some View {
        environment(\.agentNewConversation, action)
    }
}

private struct AgentThemeKey: EnvironmentKey { static let defaultValue: AgentTheme? = nil }
private struct AgentStyleKey: EnvironmentKey { static let defaultValue: AgentStyle? = nil }
private struct AgentHostServicesKey: EnvironmentKey { static let defaultValue: AgentHostServices? = nil }
private struct AgentConversationChangeKey: EnvironmentKey { static let defaultValue: (@MainActor (AgentConversationState) -> Void)? = nil }
private struct AgentNewConversationKey: EnvironmentKey { static let defaultValue: (@MainActor (AgentComposerPreferences) -> Void)? = nil }

extension EnvironmentValues {
    /// The theme set with `.agentTheme(_:)`; nil draws with the system's look.
    public var agentTheme: AgentTheme? {
        get { self[AgentThemeKey.self] }
        set { self[AgentThemeKey.self] = newValue }
    }
    /// The style set with `.agentStyle(_:)`.
    public var agentStyle: AgentStyle? {
        get { self[AgentStyleKey.self] }
        set { self[AgentStyleKey.self] = newValue }
    }
    /// The services set with `.agentHostServices(_:)`.
    public var agentHostServices: AgentHostServices? {
        get { self[AgentHostServicesKey.self] }
        set { self[AgentHostServicesKey.self] = newValue }
    }
    var agentConversationChange: (@MainActor (AgentConversationState) -> Void)? {
        get { self[AgentConversationChangeKey.self] }
        set { self[AgentConversationChangeKey.self] = newValue }
    }
    var agentNewConversation: (@MainActor (AgentComposerPreferences) -> Void)? {
        get { self[AgentNewConversationKey.self] }
        set { self[AgentNewConversationKey.self] = newValue }
    }
}

// MARK: - Commands

private struct AgentConversationFocusKey: FocusedValueKey { typealias Value = AgentConversationViewController }

extension FocusedValues {
    /// The conversation in the key window, for menu commands of the host's own.
    ///
    /// ```swift
    /// @FocusedValue(\.agentConversation) private var conversation
    /// Button("Stop Agent") { conversation?.stop() }
    /// ```
    public var agentConversation: AgentConversationViewController? {
        get { self[AgentConversationFocusKey.self] }
        set { self[AgentConversationFocusKey.self] = newValue }
    }
}

/// An Agent menu acting on the conversation in the key window: Stop (⌘.), Allow and Deny
/// an approval (⇧⌘↩ and ⇧⌘⌫), plan mode and history. Each item is enabled only when it
/// applies, so its shortcut is free for the rest of the app otherwise.
///
/// ```swift
/// WindowGroup { ContentView() }
///     .commands { AgentConversationCommands() }
/// ```
///
/// Escape, ⌘F, ⌘G and ⇧⌘G work inside a conversation without it.
public struct AgentConversationCommands: Commands {
    @FocusedValue(\.agentConversation) private var conversation

    /// The Agent menu; add it once, to the app's scene.
    public init() {}

    /// The Agent menu and its items.
    public var body: some Commands {
        CommandMenu("Agent") { AgentConversationMenuItems(conversation: conversation) }
    }
}

/// The Agent menu's items: a view of their own, which redraws when the conversation's
/// `state` changes, as a turn starting enables Stop. A `Commands` body tracks the focused
/// value but isn't documented to track what is read from it.
struct AgentConversationMenuItems: View {
    let conversation: AgentConversationViewController?

    /// The menu's items, named for tests.
    enum Item: Hashable { case stop, allow, deny, ask, plan, history }

    var body: some View {
        let enabled = Self.enabledItems(conversation)
        // Captured as the menu draws, so the item answers the request it was enabled for
        // and never another that replaced it before the click.
        let approval = conversation?.state.pendingApprovalID
        Group {
            Button("Stop") { conversation?.stop() }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!enabled.contains(.stop))
            Button("Allow Request") { if let approval { conversation?.answerApproval(approval, allow: true) } }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!enabled.contains(.allow))
            Button("Deny Request") { if let approval { conversation?.answerApproval(approval, allow: false) } }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(!enabled.contains(.deny))
            Divider()
            Button("Ask Agent") { conversation?.focusComposer() }
                .disabled(!enabled.contains(.ask))
            Button("Toggle Plan Mode") { conversation?.perform(.toggleAgentPlan) }
                .disabled(!enabled.contains(.plan))
            Button("Conversation History…") { conversation?.showHistory() }
                .disabled(!enabled.contains(.history))
        }
    }

    /// The items that would do something now. Allow and Deny follow a waiting approval
    /// only, not `needsAttention`, which a finished or failed turn and a question also raise.
    static func enabledItems(_ conversation: AgentConversationViewController?) -> Set<Item> {
        guard let conversation else { return [] }
        let state = conversation.state
        var items: Set<Item> = []
        if state.isWorking { items.insert(.stop) }
        if state.pendingApprovalID != nil {
            if state.pendingApprovalAllows { items.insert(.allow) }
            if state.pendingApprovalDenies { items.insert(.deny) }
        }
        if state.status != .closed { items.insert(.ask) }
        if state.canTogglePlan { items.insert(.plan) }
        if conversation.connection.history != nil || conversation.connection.library != nil { items.insert(.history) }
        return items
    }
}

// MARK: - Hosting

/// Hosts the conversation's controller in a container that can swap it, size it, theme it
/// from the SwiftUI environment and give it default keys.
struct AgentConversationRepresentable: NSViewControllerRepresentable {
    let source: AgentConversationSource
    /// Tells the view which controller it built, for the focused value.
    let didCreate: @MainActor (AgentConversationViewController?) -> Void

    /// The size taken where the container proposes none, as in a sheet, popover or stack.
    static let idealSize = CGSize(width: 380, height: 560)
    /// The size reported when asked for the smallest it can be.
    static let minimumSize = CGSize(width: 260, height: 240)

    final class Coordinator {
        /// A theme drawn as the native app is, made the first time the view needs one.
        var systemTheme: AgentTheme?
        /// The look `systemTheme` was made for; another look makes another theme.
        var systemLook = AgentSystemTheme.system
        var announced: AgentConversationViewController?
        /// The app's theme this view asked to follow the system's appearance, once.
        weak var followingSystem: AgentTheme?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSViewController(context: Context) -> AgentConversationHostController {
        let host = AgentConversationHostController()
        update(host, context: context)
        return host
    }

    func updateNSViewController(_ host: AgentConversationHostController, context: Context) {
        update(host, context: context)
    }

    static func dismantleNSViewController(_ host: AgentConversationHostController, coordinator: Coordinator) {
        host.show(nil, owned: false)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: AgentConversationHostController, context: Context) -> CGSize? {
        Self.size(for: proposal)
    }

    /// The proposal, so the conversation reflows to its column; the ideal size where none is
    /// proposed and the minimum where the container asks for the smallest.
    static func size(for proposal: ProposedViewSize) -> CGSize {
        func dimension(_ proposed: CGFloat?, ideal: CGFloat, minimum: CGFloat) -> CGFloat {
            guard let proposed else { return ideal }
            return proposed <= 0 ? minimum : proposed
        }
        return CGSize(width: dimension(proposal.width, ideal: idealSize.width, minimum: minimumSize.width),
                      height: dimension(proposal.height, ideal: idealSize.height, minimum: minimumSize.height))
    }

    private func update(_ host: AgentConversationHostController, context: Context) {
        let environment = context.environment
        let dark = environment.colorScheme == .dark
        let previousSystemTheme = context.coordinator.systemTheme
        let controller: AgentConversationViewController
        switch source {
        case .controller(let given):
            controller = given
            host.show(given, owned: false)
        case .connection(let connection):
            if let current = host.ownedController, current.connection.session == connection.session,
               current.connection.project == connection.project {
                controller = current
            } else {
                let theme = environment.agentTheme ?? systemTheme(context, dark: dark)
                controller = AgentConversationViewController(connection: connection, theme: theme, host: environment.agentHostServices)
                if theme === context.coordinator.systemTheme { controller.drawsBackground = false }
                host.show(controller, owned: true)
            }
        }
        // A given controller on the app-wide default theme takes the system look as well, and
        // one on the system look takes another look the view is given.
        let onSystemLook = controller.theme === AgentTheme.shared || controller.theme === previousSystemTheme
        let theme = environment.agentTheme ?? (onSystemLook ? systemTheme(context, dark: dark) : controller.theme)
        // Only the view's own theme takes its window's appearance. A theme the app gave may be
        // shared with its AppKit panes and other windows, so it keeps following the system's.
        let ownsTheme = theme === context.coordinator.systemTheme
        // A pinned look keeps its own appearance rather than the window's.
        let followsHost = ownsTheme && environment.agentSystemTheme.colorScheme == nil
        if followsHost {
            theme.followHostAppearance(dark: dark)
        } else if !ownsTheme, theme.interface.colorScheme == .auto, context.coordinator.followingSystem !== theme {
            context.coordinator.followingSystem = theme
            theme.followSystem()
        }
        if let style = environment.agentStyle { Self.apply(style, to: theme) }
        if controller.theme !== theme {
            // The system look sits on the host's own background, as an inspector's content does.
            if theme === context.coordinator.systemTheme { controller.drawsBackground = false }
            controller.theme = theme
        }
        host.followsAppearance = followsHost ? theme : nil
        controller.stateDidChange = environment.agentConversationChange
        if let newConversation = environment.agentNewConversation {
            controller.onNewConversation = { [weak controller] in
                guard let controller else { return }
                newConversation(controller.newConversationPreferences)
            }
        }
        if controller.shortcutDisplay == nil {
            controller.shortcutDisplay = AgentConversationHostView.defaultShortcutDisplay
            controller.shortcutsChanged()
        }
        if context.coordinator.announced !== controller {
            context.coordinator.announced = controller
            let didCreate = didCreate
            // Not during the update: the focused value is view state.
            DispatchQueue.main.async { didCreate(controller) }
        }
    }

    private func systemTheme(_ context: Context, dark: Bool) -> AgentTheme {
        let look = context.environment.agentSystemTheme
        if let theme = context.coordinator.systemTheme, context.coordinator.systemLook == look { return theme }
        let theme = AgentTheme.hostSystem(look, dark: dark)
        context.coordinator.systemTheme = theme
        context.coordinator.systemLook = look
        return theme
    }

    /// Applies `style`, keeping a system theme's colors when the style overrides none.
    static func apply(_ style: AgentStyle, to theme: AgentTheme) {
        var style = style
        if theme.usesSystemAppearance, style.colors == AgentStyle.Colors() { style.colors = theme.style.colors }
        if theme.style != style || AgentStyle.current != style { theme.setStyle(style) }
    }
}

/// The SwiftUI-facing container: it swaps the conversation it shows, disposes one it owns
/// when it stops showing it, and focuses the composer once it is in a window.
@MainActor
final class AgentConversationHostController: NSViewController {
    private(set) var child: AgentConversationViewController?
    private var ownsChild = false
    var ownedController: AgentConversationViewController? { ownsChild ? child : nil }
    /// The theme whose light or dark appearance follows this view's.
    weak var followsAppearance: AgentTheme?

    override func loadView() {
        let view = AgentConversationHostView()
        view.host = self
        self.view = view
    }

    /// Shows `controller` in place of the current one, disposing the current one when the
    /// container owned it.
    ///
    /// A controller the host gave may be shown by another container at once, as during a
    /// transition or in a second window: this one takes it back when asked to show it again,
    /// and lets go of it without taking it out of the container that holds it now.
    func show(_ controller: AgentConversationViewController?, owned: Bool) {
        if let controller, child === controller {
            ownsChild = ownsChild || owned
            if controller.parent !== self || controller.view.superview !== view { attach(controller) }
            return
        }
        if let old = child {
            if old.view.superview === view { old.view.removeFromSuperview() }
            if old.parent === self { old.removeFromParent() }
            if ownsChild { old.dispose() }
        }
        child = controller
        ownsChild = owned
        guard let controller else { return }
        attach(controller)
        controller.applyPendingFocus()
    }

    /// Puts `controller`'s view in this container, taking it from any other.
    private func attach(_ controller: AgentConversationViewController) {
        if controller.parent !== self { addChild(controller) }
        controller.view.frame = view.bounds
        controller.view.autoresizingMask = [.width, .height]
        if controller.view.superview !== view { view.addSubview(controller.view) }
    }

    /// Called when the view enters a window or its appearance changes.
    func appearanceChanged() {
        guard let theme = followsAppearance, view.window != nil else { return }
        theme.followHostAppearance(dark: view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
    }
}

/// Routes the default keys to the conversation while the keyboard is in it.
@MainActor
final class AgentConversationHostView: NSView {
    weak var host: AgentConversationHostController?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        host?.appearanceChanged()
        host?.child?.applyPendingFocus()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        host?.appearanceChanged()
    }

    /// Escape and ⌘. stop the agent, unless something in the conversation closes first.
    override func cancelOperation(_ sender: Any?) {
        if let conversation = host?.child, conversation.perform(.stopAgent) { return }
        nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: sender)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let conversation = host?.child, let shortcut = Self.shortcut(for: event),
              let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self),
              conversation.perform(shortcut) else { return super.performKeyEquivalent(with: event) }
        return true
    }

    /// ⌘F, ⌘G and ⇧⌘G.
    static func shortcut(for event: NSEvent) -> AgentShortcut? {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.capsLock, .numericPad, .function])
        switch (event.charactersIgnoringModifiers?.lowercased(), modifiers) {
        case ("f", .command): return .find
        case ("g", .command): return .findNext
        case ("g", [.command, .shift]): return .findPrevious
        default: return nil
        }
    }

    /// The keys above, and the menu's, in tooltips.
    static let defaultShortcutDisplay: (AgentShortcut) -> String? = { shortcut in
        switch shortcut {
        case .stopAgent: return "⎋"
        case .find: return "⌘F"
        case .findNext: return "⌘G"
        case .findPrevious: return "⇧⌘G"
        case .allowAgentApproval: return "⇧⌘↩"
        case .denyAgentApproval: return "⇧⌘⌫"
        default: return nil
        }
    }
}

// MARK: - Previews

#Preview("Inspector column", traits: .fixedLayout(width: 340, height: 640)) {
    AgentConversationView(connection: .preview())
}

#Preview("Window", traits: .fixedLayout(width: 900, height: 700)) {
    AgentConversationView(connection: .preview())
}

#Preview("Dark, compact") {
    AgentConversationView(connection: .preview())
        .agentStyle(.compact)
        .frame(width: 320, height: 560)
        .preferredColorScheme(.dark)
}
