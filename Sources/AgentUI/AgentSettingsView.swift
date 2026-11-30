import AgentCore
import AppKit
import SwiftUI

/// Which page agent settings show: the providers, or one provider's page on top. Share
/// one with `AgentSettingsView` to open a provider's page or the Add Provider form from
/// outside it.
@MainActor
public final class AgentSettingsNavigation: ObservableObject {
    /// The provider IDs whose pages are open, the last one showing.
    @Published public var path: [String] = []
    /// Raised to show the Add Provider form; the settings lower it.
    @Published public var addingProvider = false

    public init(provider: String? = nil) {
        path = provider.map { [$0] } ?? []
    }

    public func show(_ provider: String?) { path = provider.map { [$0] } ?? [] }
}

/// AgentKit's agent settings: the providers a backend runs, with each one's status, and a
/// page per provider for its version, sign-in, name, accent color, command, folders,
/// launch arguments, variables and models, and the Add Provider form. Draws an
/// `AgentProvidersModel`; a host with settings of its own draws the same model its own way.
public struct AgentSettingsView: View {
    @ObservedObject private var model: AgentProvidersModel
    @ObservedObject private var navigation: AgentSettingsNavigation
    private let theme: AgentTheme
    @State private var window = AgentSettingsWindowReference()

    @MainActor
    public init(model: AgentProvidersModel, navigation: AgentSettingsNavigation? = nil, theme: AgentTheme? = nil) {
        self.model = model
        self.navigation = navigation ?? AgentSettingsNavigation()
        self.theme = theme ?? .shared
    }

    public var body: some View {
        NavigationStack(path: $navigation.path) {
            AgentProvidersPage(model: model, theme: theme, open: open, add: { navigation.addingProvider = true })
                .navigationTitle("Agents")
                .navigationDestination(for: String.self) { id in
                    AgentProviderPage(model: model, id: id, theme: theme) {
                        if navigation.path.last == id { navigation.path.removeLast() }
                    }
                    .navigationTitle(model.provider(id)?.title ?? "Provider")
                }
        }
        .background(AgentSettingsWindowReader(reference: window))
        .onAppear { model.startMonitoring() }
        .onDisappear { model.stopMonitoring() }
        .onChange(of: navigation.path) { _, _ in model.clearErrors() }
        .onChange(of: navigation.addingProvider) { _, adding in
            if adding { presentAddProvider() }
        }
        .onChange(of: model.state != nil) { _, loaded in
            if loaded, navigation.addingProvider { presentAddProvider() }
        }
    }

    private func open(_ id: String) { navigation.path = [id] }

    /// The Add Provider form on the settings window, which opens the new provider's page.
    private func presentAddProvider() {
        guard model.state != nil else { return }
        navigation.addingProvider = false
        model.presentAddProvider(on: window.window, theme: theme) { [navigation] config in navigation.path = [config.id] }
    }
}

/// The window a SwiftUI view is in, for the AppKit sheets it shows.
@MainActor
final class AgentSettingsWindowReference {
    weak var window: NSWindow?
}

private struct AgentSettingsWindowReader: NSViewRepresentable {
    let reference: AgentSettingsWindowReference

    func makeNSView(context: Context) -> NSView {
        let view = ReaderView()
        view.reference = reference
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        reference.window = view.window ?? reference.window
    }

    private final class ReaderView: NSView {
        var reference: AgentSettingsWindowReference?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { reference?.window = window }
        }
    }
}

// MARK: The providers

private struct AgentProvidersPage: View {
    @ObservedObject var model: AgentProvidersModel
    let theme: AgentTheme
    let open: (String) -> Void
    let add: () -> Void
    @State private var removing: AgentProviderConfig?

    var body: some View {
        Form {
            Section {
                if model.state == nil {
                    AgentSettingsRow(label: "Providers",
                                     description: "The coding agents and accounts you added. Conversations, the model menu and usage offer only these.") {
                        Text(model.errors[.providers] == nil ? "Loading providers…" : "Providers unavailable").foregroundStyle(.secondary)
                    }
                } else if model.providers.isEmpty {
                    AgentSettingsRow(label: "Providers", description: model.management.computer == nil
                        ? "Add the coding agents you use. Conversations, the model menu and usage offer only the ones added here."
                        : "Add the coding agents to run on \(model.place). Conversations there offer only these.") {
                        Text("No providers yet").foregroundStyle(.secondary)
                    }
                }
                ForEach(model.state == nil ? [] : model.providers, id: \.id) { provider in
                    providerRow(provider)
                }
            } header: {
                Text("Providers")
            } footer: {
                if model.isChecking && !model.providers.isEmpty || model.errors[.providers] != nil {
                    VStack(alignment: .leading, spacing: 4) {
                        if model.isChecking && !model.providers.isEmpty { AgentSettingsNote("Checking provider status…") }
                        if let error = model.errors[.providers] { AgentSettingsNote(error, error: true) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Section {
                AgentSettingsRow(label: "Add provider",
                                 description: "Claude Code, Codex, Antigravity CLI, Gemini CLI, OpenCode, Grok, Kiro or any agent that speaks the Agent Client Protocol. Add one again for another account, such as work and personal.") {
                    Button("Add Provider…", action: add).disabled(model.state == nil)
                }
            }
        }
        .formStyle(.grouped)
        .agentRemoveConfirmation($removing, model: model)
    }

    private func providerRow(_ provider: AgentProviderConfig) -> some View {
        let health = model.health(provider.id)
        let run = model.maintenance(provider.id)
        return Button { open(provider.id) } label: {
            LabeledContent {
                HStack(spacing: 8) {
                    if let badge = AgentProviderSummary.badge(provider, health: health, run: run) {
                        Text(badge).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Menu {
                        Button("Edit") { open(provider.id) }
                        Button("Remove…", role: .destructive) { removing = provider }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .tint(.secondary)
                    .fixedSize()
                    .help("\(provider.title) Actions")
                    .accessibilityLabel("\(provider.title) Actions")
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
                }
            } label: {
                AgentSettingsLabel(label: AgentProviderSummary.listTitle(provider, health: health),
                                   description: AgentProviderSummary.status(provider, health: health, run: run),
                                   icon: AgentLogo.image(for: provider, theme: theme), iconSide: 20)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("agent-provider-\(provider.id)")
    }
}

// MARK: A provider's page

private struct AgentProviderPage: View {
    @ObservedObject var model: AgentProvidersModel
    let id: String
    let theme: AgentTheme
    let close: () -> Void
    @State private var removing: AgentProviderConfig?
    @State private var variableName = ""
    @State private var variableValue = ""
    @State private var customModel = ""

    var body: some View {
        Form {
            if let provider = model.provider(id) {
                content(provider)
            } else {
                Section { Text(model.state == nil ? "Loading providers…" : "This provider was removed.").foregroundStyle(.secondary) }
            }
        }
        .formStyle(.grouped)
        .agentRemoveConfirmation($removing, model: model, removed: close)
        .onAppear { if model.models[id] == nil, !model.modelsUnavailable.contains(id) { model.loadModels(id) } }
    }

    @ViewBuilder
    private func content(_ provider: AgentProviderConfig) -> some View {
        let health = model.health(id)
        Section {
            AgentSettingsRow(label: provider.title, description: AgentProviderSummary.detail(provider, health: health),
                             icon: AgentLogo.image(for: provider, theme: theme), iconSide: 28) {
                Toggle("Enabled", isOn: Binding(get: { provider.enabled }, set: { on in model.update(id) { $0.enabled = on } }))
                    .toggleStyle(.switch).labelsHidden()
            }
            AgentProviderStatusRows(model: model, provider: provider, health: health)
        } header: {
            Text("Provider")
        } footer: {
            notes([model.maintenance(id).map { (AgentProviderSummary.maintenance($0), $0.status == .failed) },
                   model.errors[.version].map { ($0, true) },
                   model.state.flatMap { AgentProviderSummary.sharedAccountWarning(provider, state: $0) }.map { ($0, true) }])
        }
        if let output = model.maintenance(id)?.output, model.maintenance(id)?.isRunning == false, !output.isEmpty {
            Section { Text(output).font(.body.monospaced()).textSelection(.enabled) }
        }
        general(provider)
        runtime(provider)
        variables(provider)
        models(provider)
        Section {
            AgentSettingsRow(label: "Remove provider", description: "Its conversations stay but can't continue.") {
                Button("Remove…", role: .destructive) { removing = provider }
            }
        } header: {
            Text("Removal")
        }
    }

    private func general(_ provider: AgentProviderConfig) -> some View {
        Section {
            AgentSettingsRow(label: "Name", description: "Shown in the model menu, usage and on conversations.", error: model.errors[.name]) {
                AgentSettingsTextField(provider.name ?? "", placeholder: provider.kind.name, label: "Name") { text in
                    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.update(id, .name) { $0.name = name.isEmpty ? nil : name }
                }
            }
            AgentSettingsRow(label: "ID", description: "Conversations name their provider by it.") {
                Text(id).font(.body.monospaced()).textSelection(.enabled)
            }
            AgentSettingsRow(label: "Accent color", description: "A dot beside the provider's logo in the model menu and usage, to tell accounts apart.") {
                HStack(spacing: 8) {
                    ColorPicker("Accent color", selection: Binding(
                        get: { provider.accentColor.flatMap(RGBColor.init(hex:)).map { Color(nsColor: $0.nsColor) } ?? .clear },
                        set: { color in model.update(id, .accentColor) { $0.accentColor = RGBColor(NSColor(color)).hex.uppercased() } }
                    ), supportsOpacity: false)
                    .labelsHidden()
                    if provider.accentColor != nil {
                        AgentSettingsIconButton("trash", label: "Remove") { model.update(id, .accentColor) { $0.accentColor = nil } }
                    }
                }
            }
        } header: {
            Text("General")
        }
    }

    private func runtime(_ provider: AgentProviderConfig) -> some View {
        let spec = provider.kind.spec
        return Section {
            AgentSettingsRow(label: "Executable", description: spec.executable == nil
                ? "The agent to run: a command on PATH, or a full path. Required." : "The CLI to run: a command on PATH, or a full path.",
                error: model.errors[.executable]) {
                AgentSettingsTextField(provider.executable ?? "", placeholder: spec.executable ?? "e.g. qwen", label: "Executable", monospaced: true) { text in
                    let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.update(id, .executable) { $0.executable = path.isEmpty ? nil : path }
                }
            }
            if let variable = provider.homeVariable {
                AgentSettingsRow(label: "\(variable) folder", description: provider.supportsShadowHome
                    ? "The shared Codex folder, with its settings and conversations."
                    : "Where the CLI keeps its sign-in, settings and conversations. Another folder can sign in to another account.",
                    error: model.errors[.home]) {
                    AgentSettingsTextField(provider.home ?? "", placeholder: spec.defaultHome ?? "", label: "\(variable) folder", monospaced: true) { text in
                        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        model.update(id, .home) { $0.home = path.isEmpty ? nil : path }
                    }
                }
            }
            if provider.supportsShadowHome {
                AgentSettingsRow(label: "Account folder", description: "Keeps this account's sign-in apart while sharing conversations, skills and settings with the Codex folder. Empty signs in to the Codex folder itself.",
                                 error: model.errors[.shadowHome]) {
                    AgentSettingsTextField(provider.shadowHome ?? "", placeholder: "e.g. ~/.codex-agentkit/personal", label: "Account folder", monospaced: true) { text in
                        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        model.update(id, .shadowHome) { $0.shadowHome = path.isEmpty ? nil : path }
                    }
                }
            }
            AgentSettingsRow(label: "Launch arguments", description: AgentProviderSummary.arguments(provider.kind), error: model.errors[.arguments]) {
                AgentSettingsTextField(AgentCommandLine.line(provider.arguments), placeholder: spec.argumentsExample ?? "",
                                       label: "Launch arguments", monospaced: true) { model.setArguments($0, for: id) }
            }
            if provider.kind == .claude {
                AgentSettingsRow(label: "Auto-compact after", description: "Compact the conversation at this many tokens, from 100,000 to 1,000,000. Leave it empty for Claude's default.",
                                 error: model.errors[.autoCompact]) {
                    AgentSettingsTextField(provider.autoCompactTokens.map(String.init) ?? "", placeholder: "e.g. 300000",
                                           label: "Auto-compact after") { model.setAutoCompact($0, for: id) }
                }
            }
        } header: {
            Text("Runtime")
        }
    }

    private func variables(_ provider: AgentProviderConfig) -> some View {
        Section {
            ForEach(Array(provider.environment.enumerated()), id: \.offset) { index, variable in
                LabeledContent {
                    HStack(spacing: 8) {
                        AgentSettingsTextField(variable.value, placeholder: "Value", label: "\(variable.name) value", monospaced: true) {
                            model.setVariableValue($0, at: index, for: id)
                        }
                        AgentSettingsIconButton("trash", label: "Remove \(variable.name)") { model.removeVariable(at: index, for: id) }
                    }
                } label: {
                    Text(variable.name).font(.body.monospaced())
                }
            }
            AgentSettingsRow(label: provider.environment.isEmpty ? "Variables" : "Add variable",
                             description: provider.environment.isEmpty ? "API keys, base URLs and other settings for the CLI, saved in plain text on \(model.place)." : nil,
                             error: model.errors[.variables]) {
                HStack(spacing: 8) {
                    TextField("Variable name", text: $variableName, prompt: Text("NAME"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced()).frame(width: 140)
                    TextField("Variable value", text: $variableValue, prompt: Text("Value"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced()).frame(width: 160)
                    Button("Add") {
                        if model.setVariable(variableName, value: variableValue, for: id) {
                            variableName = ""
                            variableValue = ""
                        }
                    }
                    .disabled(variableName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        } header: {
            Text("Environment")
        }
    }

    private func models(_ provider: AgentProviderConfig) -> some View {
        let list = model.models[id] ?? []
        let hidden = Set(provider.models.hidden)
        let summary: String
        if !model.canListModels {
            summary = "This backend can't list models here."
        } else if let found = model.models[id] {
            summary = found.isEmpty ? "The CLI reported no models." : "\(found.filter { !hidden.contains($0.id) }.count) of \(found.count) shown in the model menu."
        } else {
            summary = model.modelsUnavailable.contains(id) ? "Couldn't list the models. Check that the CLI is installed and signed in." : "Loading models…"
        }
        return Section {
            AgentSettingsRow(label: "Models", description: summary, error: model.errors[.models]) {
                Button { model.loadModels(id, refresh: true) } label: {
                    Label("Refresh models", systemImage: "arrow.clockwise")
                }
                .disabled(!model.canListModels)
            }
            ForEach(list, id: \.id) { descriptor in
                AgentModelRow(model: model, provider: id, descriptor: descriptor)
            }
            AgentSettingsRow(label: "Add model", description: "A model the CLI accepts but doesn't list, by its ID.", error: model.errors[.customModel]) {
                HStack(spacing: 8) {
                    TextField("Model ID", text: $customModel, prompt: Text("Model ID"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced())
                    Button("Add") {
                        if model.addCustomModel(customModel, for: id) { customModel = "" }
                    }
                    .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        } header: {
            Text("Models")
        } footer: {
            AgentSettingsNote("Favorites come first in the model menu, and hidden models stay out of it.")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func notes(_ notes: [(String, Bool)?]) -> some View {
        let shown = notes.compactMap { $0 }
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(shown.indices, id: \.self) { AgentSettingsNote(shown[$0].0, error: shown[$0].1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The version with install or update, and the sign-in, of a provider's page.
private struct AgentProviderStatusRows: View {
    @ObservedObject var model: AgentProvidersModel
    let provider: AgentProviderConfig
    let health: AgentProviderHealth?

    var body: some View {
        if provider.enabled, let health {
            let running = model.maintenance(provider.id)?.isRunning == true
            AgentSettingsRow(label: "Version", description: AgentProviderSummary.version(health)) {
                versionControl(health, running: running)
            }
            if let message = health.message, !message.isEmpty {
                AgentSettingsNote(message, error: health.status == .error)
            }
            signIn(health)
        } else {
            AgentSettingsRow(label: "Version", description: provider.enabled ? "Not checked yet" : "Off") { EmptyView() }
            AgentSettingsRow(label: "Sign-in", description: provider.enabled ? "Not checked yet" : "Off") { EmptyView() }
        }
    }

    @ViewBuilder
    private func versionControl(_ health: AgentProviderHealth, running: Bool) -> some View {
        let advisory = health.versionAdvisory
        if !health.installed {
            Button(running ? "Installing…" : "Install") { model.install(provider.id) }
                .disabled(!health.canInstall || running)
        } else if let advisory, advisory.status == .behindLatest || advisory.status == .unsupported {
            Button(running ? "Updating…" : advisory.latestVersion.map { "Update to \($0)" } ?? "Update") { model.updateCLI(provider.id) }
                .disabled(!advisory.canUpdate || running)
        } else if advisory?.canUpdate == true {
            Button(running ? "Updating…" : "Update") { model.updateCLI(provider.id) }
                .disabled(running)
        }
    }

    @ViewBuilder
    private func signIn(_ health: AgentProviderHealth) -> some View {
        let button = health.signInCommand.map { command in
            Button("Sign In…") { model.signIn(provider.id) }.help("Runs \(command) in a terminal")
        }
        switch health.auth {
        case _ where !health.installed:
            AgentSettingsRow(label: "Sign-in", description: "Install \(provider.kind.name) first.") { EmptyView() }
        case .signedIn:
            AgentSettingsRow(label: "Sign-in", description: [health.email, health.account].compactMap { $0 }.joined(separator: " · ")) {
                Text("Signed in").foregroundStyle(.secondary)
            }
        case .signedOut:
            AgentSettingsRow(label: "Sign-in", description: health.message ?? health.signInCommand.map { "Sign in with `\($0)`." }) {
                if let button { button } else { Text("Signed out").font(.subheadline).foregroundStyle(.secondary) }
            }
        case .unknown:
            AgentSettingsRow(label: "Sign-in", description: AgentProviderSummary.signIn(provider, health: health)) {
                HStack(spacing: 8) {
                    Text("Unknown").font(.subheadline).foregroundStyle(.secondary)
                    if let button { button }
                }
            }
        }
    }
}

/// A model in a provider's page: favorite, move up and down, shown in the menu, and
/// Remove for one added by ID.
private struct AgentModelRow: View {
    @ObservedObject var model: AgentProvidersModel
    let provider: String
    let descriptor: AgentModelDescriptor

    var body: some View {
        let id = descriptor.id
        let favorite = model.isFavorite(id, for: provider)
        let custom = model.isCustom(id, for: provider)
        LabeledContent {
            HStack(spacing: 8) {
                AgentSettingsIconButton(favorite ? "star.fill" : "star",
                                        label: favorite ? "Remove \(descriptor.title) from favorites" : "Add \(descriptor.title) to favorites",
                                        on: favorite) {
                    model.setFavorite(!favorite, model: id, for: provider)
                }
                AgentSettingsIconButton("arrow.up", label: "Move \(descriptor.title) up") { model.move(id, by: -1, for: provider) }
                    .disabled(!model.canMove(id, by: -1, for: provider))
                AgentSettingsIconButton("arrow.down", label: "Move \(descriptor.title) down") { model.move(id, by: 1, for: provider) }
                    .disabled(!model.canMove(id, by: 1, for: provider))
                Toggle("Show \(descriptor.title) in the model menu", isOn: Binding(
                    get: { model.isShown(id, for: provider) },
                    set: { model.setShown($0, model: id, for: provider) }))
                    .toggleStyle(.switch).labelsHidden()
                if custom {
                    Menu {
                        Button("Remove", role: .destructive) { model.removeCustomModel(id, for: provider) }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary).fixedSize()
                    .help("\(descriptor.title) Actions").accessibilityLabel("\(descriptor.title) Actions")
                }
            }
        } label: {
            AgentSettingsLabel(label: descriptor.title + (descriptor.isDefault ? " (default)" : ""),
                               description: custom ? "\(id) · Added by you" : AgentProviderSummary.modelDetail(descriptor))
        }
    }
}

// MARK: Building blocks

/// A setting: its label with a description and error under it, beside its control.
struct AgentSettingsRow<Control: View>: View {
    let label: String
    var description: String?
    var error: String?
    var icon: NSImage?
    var iconSide: CGFloat = 20
    @ViewBuilder let control: () -> Control

    init(label: String, description: String? = nil, error: String? = nil, icon: NSImage? = nil, iconSide: CGFloat = 20,
         @ViewBuilder control: @escaping () -> Control) {
        self.label = label
        self.description = description
        self.error = error
        self.icon = icon
        self.iconSide = iconSide
        self.control = control
    }

    var body: some View {
        LabeledContent {
            control()
        } label: {
            AgentSettingsLabel(label: label, description: description, error: error, icon: icon, iconSide: iconSide)
        }
    }
}

struct AgentSettingsLabel: View {
    let label: String
    var description: String?
    var error: String?
    var icon: NSImage?
    var iconSide: CGFloat = 20

    var body: some View {
        if let icon {
            HStack(spacing: 10) {
                Image(nsImage: icon).resizable().frame(width: iconSide, height: iconSide).accessibilityHidden(true)
                text
            }
        } else {
            text
        }
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
            if let description, !description.isEmpty {
                Text(description).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(error).font(.subheadline).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct AgentSettingsNote: View {
    let text: String
    var error = false

    init(_ text: String, error: Bool = false) {
        self.text = text
        self.error = error
    }

    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }
}

/// A borderless SF Symbol button, tinted with the accent while on.
struct AgentSettingsIconButton: View {
    let symbol: String
    let label: String
    var on = false
    let action: () -> Void

    init(_ symbol: String, label: String, on: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol
        self.label = label
        self.on = on
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).foregroundStyle(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderless)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A text field saved on Return or on leaving it, which follows its saved value while
/// it isn't being edited.
struct AgentSettingsTextField: View {
    let value: String
    let placeholder: String
    let label: String
    var monospaced = false
    let commit: (String) -> Void
    @State private var text: String
    @FocusState private var focused: Bool

    init(_ value: String, placeholder: String, label: String, monospaced: Bool = false, commit: @escaping (String) -> Void) {
        self.value = value
        self.placeholder = placeholder
        self.label = label
        self.monospaced = monospaced
        self.commit = commit
        _text = State(initialValue: value)
    }

    var body: some View {
        TextField(label, text: $text, prompt: Text(placeholder))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .font(monospaced ? .body.monospaced() : .body)
            .frame(maxWidth: .infinity)
            .focused($focused)
            .onSubmit(save)
            .onChange(of: focused) { _, isFocused in if !isFocused { save() } }
            .onChange(of: value) { _, new in if !focused { text = new } }
    }

    private func save() {
        guard text != value else { return }
        commit(text)
    }
}

private extension View {
    /// Asks before removing a provider.
    func agentRemoveConfirmation(_ provider: Binding<AgentProviderConfig?>, model: AgentProvidersModel,
                                 removed: @escaping () -> Void = {}) -> some View {
        confirmationDialog("Remove “\(provider.wrappedValue?.title ?? "")”?", isPresented: Binding(
            get: { provider.wrappedValue != nil }, set: { if !$0 { provider.wrappedValue = nil } }
        ), presenting: provider.wrappedValue) { config in
            Button("Remove", role: .destructive) {
                model.remove(config.id)
                removed()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Its settings are deleted. Conversations that use it stay but can't continue.")
        }
    }
}
