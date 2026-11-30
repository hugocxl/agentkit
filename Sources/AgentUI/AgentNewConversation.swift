import AgentCore
import AppKit

/// What a new conversation starts with, without its views: the providers it can run, each
/// one's models and their reasoning efforts, and the chosen provider, model and effort. A
/// host draws its own new-conversation chooser from one, or attaches `makeMenu()` to a
/// button of its own, then starts the conversation with `preferences`:
///
/// ```swift
/// let chooser = AgentNewConversation(management: workspace.providerManagement)
/// await chooser.load()
/// // … the person chooses …
/// if let start = chooser.preferences {
///     let conversation = AgentConversationViewController(connection: workspace.connect(provider: start.provider, providerID: start.providerID))
///     conversation.restorePreferences(defaults: nil, draft: start) { _ in }
/// }
/// ```
///
/// It offers only the model and effort: providers are added and arranged in agent settings.
@MainActor
public final class AgentNewConversation: ObservableObject {
    /// A provider a conversation can start with.
    public struct Provider: Identifiable, Hashable, Sendable {
        public var config: AgentProviderConfig
        /// Its models in the menu's order; nil while they load.
        public var models: [AgentModelDescriptor]?
        /// Whether its models couldn't be listed.
        public var modelsUnavailable: Bool
        /// Why it can't start a conversation now, as its last check found, such as
        /// "Codex: Unavailable. Not signed in."; nil when it can.
        public var unavailable: String?
        /// A word or two for `unavailable`, such as "Signed out".
        public var badge: String?
        /// A short line for `unavailable`, such as "Not signed in".
        public var reason: String?

        public var id: String { config.id }
    }

    /// The enabled providers, in the settings' order.
    @Published public private(set) var providers: [Provider] = []
    /// Whether the providers have been read once.
    @Published public private(set) var isLoaded = false
    /// The provider, model and effort chosen, with the provider's default model when none
    /// is; nil while no provider can be chosen.
    @Published public private(set) var preferences: AgentComposerPreferences?

    private let loadProviders: () async throws -> AgentProvidersState
    private let loadModels: (AgentProviderConfig, Bool) async throws -> [AgentModelDescriptor]
    private var chosen: AgentComposerPreferences?

    /// Reads a backend's providers and models through its management, as agent settings do.
    public convenience init(management: AgentProviderManagement, preferences: AgentComposerPreferences? = nil) {
        let models = management.models
        self.init(providers: management.state, models: { config, refresh in
            guard let models else { return [] }
            return config.models.visible(try await models(config, refresh))
        }, preferences: preferences)
    }

    /// Reads the providers and models `connection`'s backend offers its conversations.
    public convenience init(connection: AgentConnection, preferences: AgentComposerPreferences? = nil) {
        let project = connection.project
        let catalog = connection.modelCatalog, perProvider = connection.modelsForProvider, perKind = connection.models
        let providers = connection.providers
        self.init(providers: {
            guard let providers else {
                return AgentProvidersState(settings: AgentProviderSettings(providers: AgentChatProvider.builtIn.map(AgentProviderConfig.builtIn)))
            }
            return try await providers()
        }, models: { config, refresh in
            if let catalog {
                return try await catalog(AgentModelCatalogRequest(project: project, provider: config.kind, forceRefresh: refresh, providerID: config.id)).models
            }
            if let perProvider { return try await perProvider(config.kind, config.id, refresh) }
            return try await perKind?(config.kind, refresh) ?? []
        }, preferences: preferences)
    }

    /// Reads providers and models from closures of the host's own.
    public init(providers: @escaping () async throws -> AgentProvidersState,
                models: @escaping (AgentProviderConfig, Bool) async throws -> [AgentModelDescriptor],
                preferences: AgentComposerPreferences? = nil) {
        loadProviders = providers
        loadModels = models
        chosen = preferences
    }

    /// Reads the providers and their models; `refresh` asks each CLI again.
    public func load(refresh: Bool = false) async {
        guard let state = try? await loadProviders() else {
            isLoaded = true
            resolve()
            return
        }
        let previous = Dictionary(providers.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        providers = state.settings.providers.filter(\.enabled).map { config in
            let reason = AgentProviderUnavailability(config, health: state.health(config.id))
            return Provider(config: config, models: previous[config.id]?.models, modelsUnavailable: false,
                            unavailable: reason?.detail, badge: reason?.badge, reason: reason?.reason)
        }
        isLoaded = true
        resolve()
        await withTaskGroup(of: (String, [AgentModelDescriptor]?).self) { group in
            for provider in providers {
                let config = provider.config
                let load = loadModels
                group.addTask { @MainActor in (config.id, try? await load(config, refresh)) }
            }
            for await (id, models) in group {
                guard let index = providers.firstIndex(where: { $0.id == id }) else { continue }
                providers[index].models = models ?? providers[index].models
                providers[index].modelsUnavailable = models == nil && providers[index].models == nil
                resolve()
            }
        }
    }

    // MARK: Choosing

    public var selectedProvider: Provider? { preferences.flatMap { chosen in providers.first { $0.id == Self.key(chosen) } } }

    /// The chosen model, or the provider's default when none is chosen.
    public var selectedModel: AgentModelDescriptor? {
        guard let provider = selectedProvider, let models = provider.models else { return nil }
        if let model = preferences?.model { return models.first { $0.id == model } }
        return models.first(where: \.isDefault) ?? models.first
    }

    /// The efforts the chosen model offers; empty when it has no choice of effort.
    public var efforts: [AgentReasoningEffort] { selectedModel?.reasoningEfforts ?? [] }

    /// What the chooser shows, such as "Opus 5.5 · Medium".
    public var title: String {
        guard let provider = selectedProvider else { return isLoaded ? "No Provider" : "Loading…" }
        let model = selectedModel?.title ?? preferences?.model ?? provider.config.title
        guard let effort = preferences?.effort else { return model }
        return "\(model) · \(effort.title)"
    }

    /// Chooses a provider by ID and one of its models; nil is its default model.
    public func select(provider id: String, model: String? = nil) {
        guard let provider = providers.first(where: { $0.id == id }) else { return }
        var next = AgentComposerPreferences(provider: provider.config.kind, providerID: id == provider.config.kind.rawValue ? nil : id,
                                            model: model, effort: chosen?.effort, access: chosen?.access)
        let descriptor = model.flatMap { model in provider.models?.first { $0.id == model } }
            ?? provider.models?.first(where: \.isDefault)
        if let effort = next.effort, let descriptor, !descriptor.reasoningEfforts.contains(effort) { next.effort = nil }
        chosen = next
        resolve()
    }

    /// Chooses the reasoning effort; nil is the provider's configured one.
    public func select(effort: AgentReasoningEffort?) {
        guard var next = preferences else { return }
        if let effort, !efforts.contains(effort) { return }
        next.effort = effort
        chosen = next
        resolve()
    }

    /// Keeps the choice when its provider can still start one, else the first that can.
    private func resolve() {
        let next: AgentComposerPreferences?
        if let chosen, providers.contains(where: { $0.id == Self.key(chosen) }) {
            next = chosen
        } else if let first = providers.first(where: { $0.unavailable == nil }) ?? providers.first {
            next = AgentComposerPreferences(provider: first.config.kind, providerID: first.id == first.config.kind.rawValue ? nil : first.id,
                                            model: nil, effort: nil, access: chosen?.access)
        } else {
            next = nil
        }
        if preferences != next { preferences = next }
    }

    private static func key(_ preferences: AgentComposerPreferences) -> String { preferences.providerID ?? preferences.provider.rawValue }

    // MARK: Menu

    /// The model menu as the composer shows it: each provider's logo with its models in a
    /// submenu, then the efforts in an Effort submenu. Choosing an item updates the chooser.
    public func makeMenu(theme: AgentTheme? = nil) -> NSMenu {
        let theme = theme ?? .shared
        let menu = NSMenu()
        menu.autoenablesItems = false
        let selectedKey = preferences.map(Self.key)
        for provider in providers {
            let heading = NSMenuItem(title: provider.config.title, action: nil, keyEquivalent: "")
            heading.image = AgentLogo.menuImage(for: provider.config, theme: theme)
            if #available(macOS 27.0, *) { heading.preferredImageVisibility = .visible }
            heading.state = provider.id == selectedKey ? .on : .off
            if let badge = provider.badge { heading.badge = NSMenuItemBadge(string: badge) }
            heading.toolTip = provider.unavailable
            let models = NSMenu(title: provider.config.title)
            models.autoenablesItems = false
            if let detail = provider.unavailable {
                let note = NSMenuItem(title: provider.reason ?? detail, action: nil, keyEquivalent: "")
                note.isEnabled = false
                note.toolTip = detail
                models.addItem(note)
                models.addItem(.separator())
            }
            let list = provider.models ?? []
            if list.isEmpty {
                let status = NSMenuItem(title: provider.modelsUnavailable ? "Models unavailable"
                                        : provider.models == nil ? "Loading models…" : "No models reported", action: nil, keyEquivalent: "")
                status.isEnabled = false
                models.addItem(status)
            }
            for model in list {
                let item = AgentMenuAction(title: model.title) { [weak self] in self?.select(provider: provider.id, model: model.id) }
                item.state = provider.id == selectedKey && selectedModel?.id == model.id ? .on : .off
                item.isEnabled = provider.unavailable == nil
                item.toolTip = provider.unavailable ?? model.id
                models.addItem(item)
            }
            heading.submenu = models
            menu.addItem(heading)
        }
        if providers.isEmpty {
            let empty = NSMenuItem(title: isLoaded ? "No providers added" : "Loading providers…", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        }
        let efforts = efforts
        if !efforts.isEmpty {
            menu.addItem(.separator())
            let heading = NSMenuItem(title: "Effort", action: nil, keyEquivalent: "")
            heading.image = AppIcon.brain.image(size: 16, color: theme.fgMuted)
            if #available(macOS 27.0, *) { heading.preferredImageVisibility = .visible }
            heading.badge = NSMenuItemBadge(string: preferences?.effort?.title ?? "Auto")
            let submenu = NSMenu(title: "Effort")
            submenu.autoenablesItems = false
            let auto = AgentMenuAction(title: "Auto") { [weak self] in self?.select(effort: nil) }
            auto.state = preferences?.effort == nil ? .on : .off
            auto.toolTip = "Use the provider's configured reasoning level"
            submenu.addItem(auto)
            for effort in efforts {
                let item = AgentMenuAction(title: effort.title) { [weak self] in self?.select(effort: effort) }
                item.state = preferences?.effort == effort ? .on : .off
                if effort == selectedModel?.defaultReasoningEffort { item.badge = NSMenuItemBadge(string: "Default") }
                submenu.addItem(item)
            }
            heading.submenu = submenu
            menu.addItem(heading)
        }
        return menu
    }
}

/// A menu item that runs a closure.
@MainActor
final class AgentMenuAction: NSMenuItem {
    private let run: () -> Void

    init(title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func runAction() { run() }
}
