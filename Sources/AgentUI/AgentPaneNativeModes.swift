import AgentCore
import AppKit

/// The provider's own permission modes, such as Claude Code's Accept edits and Auto, chosen
/// in the composer's model menu beside the model and effort.
extension AgentPaneController {
    /// The modes the conversation's provider takes, when its backend offers them; none
    /// otherwise, and then the menu shows no Permissions entry.
    var nativePermissionModes: [AgentNativePermissionMode] {
        guard capabilities.contains(.nativePermissionModes), conversationRequest != nil, let snapshot,
              snapshot.status != .closed else { return [] }
        return AgentNativePermissionMode.available(for: snapshot.provider)
    }

    /// Whether a choice can be sent now: not while one is under way, nor while reconnecting.
    private var canChooseNativeMode: Bool {
        !disposed && created && !needsAuthoritativeSnapshot && nativeModeTask == nil && commandTask == nil
    }

    /// Sets the conversation's native permission mode; nil returns to the provider's default.
    /// It applies from the next message. The backend's refusal shows as a notice.
    func setNativePermissionMode(_ mode: AgentNativePermissionMode?) {
        guard canChooseNativeMode, mode != snapshot?.nativePermissionMode else { return }
        nativeModeTask = Task { @MainActor [weak self] in
            do {
                try await self?.requestNativePermissionMode(mode)
                self?.nativeModeTask = nil
            } catch {
                guard let self, !self.disposed else { return }
                self.nativeModeTask = nil
                // A refusal carries its reason; only a backend that predates the request
                // gets the generic advice.
                let message = (error as? ServiceError)?.message ?? (error as? ErrorReply)?.message ?? ""
                if agentErrorCode(error) == .unsupported, !message.isEmpty {
                    self.showNotice(message, kind: .warning)
                } else {
                    self.showError(error)
                }
            }
            self?.updateControls()
        }
    }

    /// Sends `mode` and shows the conversation as the backend then has it; throws its refusal.
    func requestNativePermissionMode(_ mode: AgentNativePermissionMode?) async throws {
        guard !nativePermissionModes.isEmpty || mode == nil, let conversationRequest else {
            throw ServiceError(.unsupported, "This conversation's agent has no permission modes of its own.")
        }
        let generation = connectionGeneration
        let reply = try await conversationRequest(.setNativePermissionMode(session: session, mode: mode))
        guard !disposed, generation == connectionGeneration else { return }
        if case .snapshot(let result) = reply { accept(result, generation: generation) }
    }

    /// A mode's second line in the menu, short enough to keep it narrow.
    static func summary(_ mode: AgentNativePermissionMode) -> String {
        switch mode {
        case .acceptEdits: "Edits files without asking"
        case .auto: "Claude's reviewer decides what to ask"
        default: "Unknown to this version"
        }
    }

    /// The model menu's Permissions entry: the provider's default and each native mode, with
    /// what each lets the provider do, and the reason beside any the backend would refuse.
    func nativePermissionMenuItem(theme: AgentTheme) -> NSMenuItem? {
        let modes = nativePermissionModes
        guard !modes.isEmpty else { return nil }
        let current = snapshot?.nativePermissionMode
        let heading = NSMenuItem(title: "Permissions", action: nil, keyEquivalent: "")
        heading.image = AppIcon.shield.image(size: 16, color: theme.fgMuted)
        if #available(macOS 27.0, *) { heading.preferredImageVisibility = .visible }
        heading.badge = NSMenuItemBadge(string: current?.title ?? "Ask")
        heading.setAccessibilityLabel("Permissions, \(current?.title ?? "Ask as usual")")
        let submenu = NSMenu(title: "Permissions")
        submenu.autoenablesItems = false
        let note = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        note.attributedTitle = NSAttributedString(
            string: "What \(snapshot?.provider.name ?? "the agent") may do without asking.\nApplies from your next message.",
            attributes: [.font: AppFont.small, .foregroundColor: NSColor.secondaryLabelColor])
        note.isEnabled = false
        submenu.addItem(note)
        let enabled = canChooseNativeMode
        let unavailable = nativePermissionModeUnavailable
        let ask = AgentNativeModeMenuItem(mode: nil, title: "Ask as usual", subtitle: "Asks before edits and commands",
                                          help: "The agent asks before edits and commands, as the access mode decides.") { [weak self] in
            self?.setNativePermissionMode(nil)
        }
        ask.state = current == nil ? .on : .off
        ask.isEnabled = enabled
        submenu.addItem(ask)
        for mode in modes {
            let reason = unavailable?(mode)
            let item = AgentNativeModeMenuItem(mode: mode, title: mode.title, subtitle: reason ?? Self.summary(mode),
                                               help: [mode.help, reason].compactMap { $0 }.joined(separator: " ")) { [weak self] in
                self?.setNativePermissionMode(mode)
            }
            item.state = current == mode ? .on : .off
            // A mode already on stays choosable away from, never into.
            item.isEnabled = enabled && reason == nil
            submenu.addItem(item)
        }
        heading.submenu = submenu
        return heading
    }
}

/// A menu item that runs a closure, with a short second line where macOS shows one and its
/// help as its tooltip, so a disabled choice still says why.
@MainActor
final class AgentNativeModeMenuItem: NSMenuItem {
    let mode: AgentNativePermissionMode?
    private let choose: () -> Void

    init(mode: AgentNativePermissionMode?, title: String, subtitle: String, help: String, choose: @escaping () -> Void) {
        self.mode = mode
        self.choose = choose
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
        toolTip = help
        // A short second line keeps the menu narrow; the help holds the whole of it.
        if #available(macOS 14.4, *) { self.subtitle = subtitle }
        setAccessibilityHelp(help)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func chosen() { choose() }
}
