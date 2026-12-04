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

/// AgentKit's agent settings: the providers a backend runs, each with whether it can be
/// used and the one action that fixes it, and a page per provider for its status, models,
/// variables, name and color, and the advanced command and folders. Draws an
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
            if model.state == nil {
                Section {
                    if let error = model.errors[.providers] {
                        AgentSettingsRow(label: "Providers unavailable", description: error) {
                            Button("Try Again") { Task { await model.reload() } }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Loading providers…").foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            } else if model.providers.isEmpty {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: "sparkles.rectangle.stack").font(.system(size: 30)).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text("No providers yet").font(.headline)
                        Text(model.management.computer == nil
                             ? "Add Claude Code, Codex or another coding agent to start a conversation. AgentKit finds the ones installed on this Mac."
                             : "Add the coding agents to run on \(model.place). Conversations there offer only these.")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Add Provider…", action: add).buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                }
            } else {
                Section {
                    ForEach(model.providers, id: \.id) { provider in
                        AgentProviderListRow(model: model, provider: provider, theme: theme, open: open, remove: { removing = provider })
                    }
                } header: {
                    Text("Providers")
                } footer: {
                    AgentProvidersFooter(model: model, add: add)
                }
            }
        }
        .formStyle(.grouped)
        .agentRemoveConfirmation($removing, model: model)
    }
}

/// When the providers were checked, with Check Now or a way to stop a check, and Add Provider.
private struct AgentProvidersFooter: View {
    @ObservedObject var model: AgentProvidersModel
    let add: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if model.isChecking {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Checking providers…").font(.subheadline).foregroundStyle(.secondary)
                    Button("Stop") { model.cancelCheck() }
                        .help("Stop waiting for the check; the last results stay")
                        .accessibilityLabel("Stop checking providers")
                } else {
                    Text(AgentProviderSummary.lastChecked(model.state)).font(.subheadline).foregroundStyle(.secondary)
                    Button("Check Now") { model.check() }
                        .help("Check every provider's app, version and sign-in now")
                        .accessibilityLabel("Check providers now")
                }
                Spacer(minLength: 8)
                Button("Add Provider…", action: add)
            }
            if let error = model.errors[.providers] { AgentSettingsNote(error, error: true) }
            AgentSettingsNote("The model menu lists providers in this order; Control-click one to move it.")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A provider in the list: its logo and name, whether it can be used and why, the action
/// that fixes it, and its page behind the chevron or a click on the row.
private struct AgentProviderListRow: View {
    @ObservedObject var model: AgentProvidersModel
    let provider: AgentProviderConfig
    let theme: AgentTheme
    let open: (String) -> Void
    let remove: () -> Void

    var body: some View {
        let status = model.presentation(provider.id)
            ?? AgentProviderSummary.presentation(provider, health: nil)
        HStack(spacing: 10) {
            if let icon = AgentLogo.image(for: provider, theme: theme) {
                Image(nsImage: icon).resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                    .opacity(provider.enabled ? 1 : 0.5)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(provider.title).foregroundStyle(provider.enabled ? .primary : .secondary)
                AgentProviderStatusLine(status: status)
            }
            Spacer(minLength: 8)
            AgentProviderStatusActions(model: model, provider: provider, status: status)
            Button { open(provider.id) } label: {
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .buttonStyle(.borderless)
            .help("Show \(provider.title)'s settings")
            .accessibilityLabel("Show \(provider.title)'s settings")
        }
        .contentShape(Rectangle())
        .onTapGesture { open(provider.id) }
        .contextMenu {
            Button("Show Settings") { open(provider.id) }
            Button(provider.enabled ? "Turn Off" : "Turn On") { model.update(provider.id) { $0.enabled.toggle() } }
            Divider()
            Button("Move Up") { model.moveProvider(provider.id, by: -1) }.disabled(!model.canMoveProvider(provider.id, by: -1))
            Button("Move Down") { model.moveProvider(provider.id, by: 1) }.disabled(!model.canMoveProvider(provider.id, by: 1))
            Divider()
            Button("Remove…", role: .destructive, action: remove)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(provider.title), \(status.title)")
        .accessibilityIdentifier("agent-provider-\(provider.id)")
    }
}

/// The buttons beside a status: Cancel while a sign-in is awaited, else the one action
/// that moves the provider on.
struct AgentProviderStatusActions: View {
    @ObservedObject var model: AgentProvidersModel
    let provider: AgentProviderConfig
    let status: AgentProviderStatusPresentation

    var body: some View {
        if model.signIns[provider.id]?.phase == .waiting {
            Button("Cancel") { model.cancelSignIn(provider.id) }
                .help("Stop waiting for this sign-in. Anything still open in the terminal stays open.")
                .accessibilityLabel(AgentSettingsAccessibility.stopWaiting(provider.title))
        } else if let action = status.action {
            Button(action.title) { model.perform(action, for: provider.id) }
                .help(AgentProviderActionHelp.text(action, provider: provider, health: model.health(provider.id)))
                .accessibilityLabel(AgentSettingsAccessibility.action(action, provider.title))
        }
    }
}

/// A status's symbol, word and line, the same in the list and on a provider's page.
struct AgentProviderStatusLine: View {
    let status: AgentProviderStatusPresentation
    var showsDetail = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            AgentProviderStatusSymbol(status: status)
            Text(showsDetail && !status.detail.isEmpty ? "\(status.title) · " : status.title)
                .foregroundStyle(status.level == .blocked ? AnyShapeStyle(Color(nsColor: .systemRed)) : AnyShapeStyle(.secondary))
            + Text(showsDetail ? AgentMarkdownText.attributed(status.detail) : AttributedString()).foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

struct AgentProviderStatusSymbol: View {
    let status: AgentProviderStatusPresentation

    var body: some View {
        Group {
            if status.isBusy {
                ProgressView().controlSize(.mini)
            } else {
                switch status.level {
                case .ready: Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(nsColor: .systemGreen))
                case .attention: Image(systemName: "arrow.up.circle.fill").foregroundStyle(Color(nsColor: .systemOrange))
                case .blocked: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Color(nsColor: .systemRed))
                case .pending: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
                case .off: Image(systemName: "minus.circle").foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

extension AgentProviderConfig {
    /// What settings copy calls the agent: its kind, or a custom agent's own name.
    var agentName: String { kind == .acp ? title : kind.name }
}

/// What a status action does, for its help tag.
enum AgentProviderActionHelp {
    static func text(_ action: AgentProviderStatusPresentation.Action, provider: AgentProviderConfig, health: AgentProviderHealth?) -> String {
        switch action {
        case .signIn: health?.signInCommand.map { "Runs \($0) in a terminal; settings follow along" } ?? "Sign in in a terminal"
        case .install: health?.installCommand.map { "Runs \($0)" } ?? "Install \(provider.agentName)"
        case .update: health?.versionAdvisory?.updateCommand.map { "Runs \($0)" } ?? "Update \(provider.agentName)"
        case .checkAgain: "Look for \(provider.agentName) and its sign-in again"
        case .turnOn: "Offer \(provider.title) in the model menu again"
        }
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
    @State private var advanced = false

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
        status(provider)
        models(provider)
        variables(provider)
        general(provider)
        runtime(provider)
        Section {
            AgentSettingsRow(label: "Remove Provider",
                             description: "Its conversations stay in history but can't continue.") {
                Button("Remove…", role: .destructive) { removing = provider }
                    .accessibilityLabel(AgentSettingsAccessibility.remove(provider.title))
            }
        }
    }

    // MARK: Status

    private func status(_ provider: AgentProviderConfig) -> some View {
        let health = model.health(id)
        let status = model.presentation(id) ?? AgentProviderSummary.presentation(provider, health: health)
        let waiting = model.signIns[id] != nil
        return Section {
            HStack(spacing: 12) {
                if let icon = AgentLogo.image(for: provider, theme: theme) {
                    Image(nsImage: icon).resizable().frame(width: 32, height: 32).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(provider.title).font(.headline)
                    Text(provider.title == provider.kind.name ? provider.kind.spec.vendor ?? "" : [provider.kind.name, provider.kind.spec.vendor].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            LabeledContent {
                HStack(spacing: 8) {
                    if status.isBusy, model.isChecking, !waiting {
                        Button("Stop") { model.cancelCheck() }
                            .help("Stop waiting for the check; the last results stay")
                            .accessibilityLabel("Stop checking providers")
                    } else if status.action == nil, !status.isBusy, !waiting {
                        Button("Check Again") { model.check() }
                            .help(AgentProviderActionHelp.text(.checkAgain, provider: provider, health: health))
                    }
                    AgentProviderStatusActions(model: model, provider: provider, status: status)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Status")
                    AgentProviderStatusLine(status: status)
                }
            }
            if provider.enabled, let health, health.installed {
                AgentSettingsRow(label: "Version", description: AgentProviderSummary.versionDetail(health)) {
                    HStack(spacing: 8) {
                        Text(health.version ?? "Unknown").foregroundStyle(.secondary).textSelection(.enabled)
                        if status.action != .update, let advisory = health.versionAdvisory, advisory.canUpdate,
                           advisory.status == .behindLatest || advisory.status == .unsupported {
                            Button("Update") { model.updateCLI(id) }.disabled(model.maintenance(id)?.isRunning == true)
                                .help(AgentProviderActionHelp.text(.update, provider: provider, health: health))
                                .accessibilityLabel("Update \(provider.agentName)")
                        }
                    }
                }
                // The status says who is signed in; this row signs in to another account.
                if !waiting, status.action != .signIn, health.auth == .signedIn, health.signInCommand != nil {
                    AgentSettingsRow(label: "Account", description: "To use another account, sign in again; this one is replaced.") {
                        Button("Switch Account…") { model.signIn(id) }
                            .help(AgentProviderActionHelp.text(.signIn, provider: provider, health: health))
                            .accessibilityLabel("Switch \(provider.title)'s account")
                    }
                }
            }
            AgentSettingsRow(label: "Use in conversations",
                             description: provider.enabled ? "Offered in the model menu." : "Not offered in the model menu, and its conversations can't continue.") {
                Toggle(AgentSettingsAccessibility.useInConversations(provider.title), isOn: Binding(get: { provider.enabled }, set: { on in model.update(id) { $0.enabled = on } }))
                    .toggleStyle(.switch).labelsHidden()
            }
        } footer: {
            notes([model.maintenance(id).flatMap { $0.isRunning ? nil : (AgentProviderSummary.maintenance($0), $0.status == .failed) },
                   model.errors[.version].map { ($0, true) },
                   model.state.flatMap { AgentProviderSummary.sharedAccountWarning(provider, state: $0) }.map { ($0, true) }],
                  output: model.maintenance(id).flatMap { $0.isRunning ? nil : $0.output })
        }
    }

    // MARK: Models

    private func models(_ provider: AgentProviderConfig) -> some View {
        let list = model.models[id] ?? []
        let hidden = Set(provider.models.hidden)
        return Section {
            if !model.canListModels {
                Text("This backend can't list models here.").foregroundStyle(.secondary)
            } else if model.models[id] == nil {
                if model.modelsUnavailable.contains(id) {
                    AgentSettingsRow(label: "Couldn't list the models", description: "Fix the status above, then try again.") {
                        Button("Try Again") { model.loadModels(id, refresh: true) }
                            .accessibilityLabel("List \(provider.agentName)'s models again")
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text("Loading models…").foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            } else if list.isEmpty {
                Text("\(provider.agentName) reported no models.").foregroundStyle(.secondary)
            }
            ForEach(list, id: \.id) { descriptor in
                AgentModelRow(model: model, provider: id, descriptor: descriptor)
            }
            AgentSettingsRow(label: "Add by ID", description: "For a model \(provider.agentName) accepts but doesn't list.", error: model.errors[.customModel]) {
                HStack(spacing: 8) {
                    TextField("Model ID", text: $customModel, prompt: Text("Model ID"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced())
                        .multilineTextAlignment(.leading)
                        .accessibilityLabel("Model ID to add")
                        .onSubmit { if model.addCustomModel(customModel, for: id) { customModel = "" } }
                    Button("Add") {
                        if model.addCustomModel(customModel, for: id) { customModel = "" }
                    }
                    .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Type a model ID first")
                    .accessibilityLabel("Add model")
                }
            }
        } header: {
            Text("Models")
        } footer: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                AgentSettingsNote(list.isEmpty
                    ? "Checked models appear in the model menu; pinned ones come first."
                    : "\(list.filter { !hidden.contains($0.id) }.count) of \(list.count) in the model menu; pinned ones come first.")
                Spacer(minLength: 8)
                if model.canListModels, model.models[id] != nil {
                    Button("Refresh List") { model.loadModels(id, refresh: true) }
                        .help("Ask \(provider.agentName) for its models again")
                        .accessibilityLabel("Refresh \(provider.agentName)'s model list")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Variables

    private func variables(_ provider: AgentProviderConfig) -> some View {
        Section {
            ForEach(Array(provider.environment.enumerated()), id: \.offset) { index, variable in
                LabeledContent {
                    HStack(spacing: 8) {
                        AgentSettingsTextField(variable.value, placeholder: "Value", label: "\(variable.name) value", monospaced: true,
                                               secret: AgentProvidersModel.isSecret(variable.name)) {
                            model.setVariableValue($0, at: index, for: id)
                        }
                        AgentSettingsIconButton("minus.circle", label: "Remove \(variable.name)") { model.removeVariable(at: index, for: id) }
                    }
                    .frame(minWidth: 220)
                } label: {
                    Text(variable.name).font(.body.monospaced()).textSelection(.enabled)
                }
            }
            LabeledContent {
                HStack(spacing: 8) {
                    TextField("Variable name", text: $variableName, prompt: Text("NAME"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced())
                        .multilineTextAlignment(.leading)
                        .frame(minWidth: 90, maxWidth: 160)
                    TextField("Variable value", text: $variableValue, prompt: Text("Value"))
                        .textFieldStyle(.roundedBorder).labelsHidden().font(.body.monospaced())
                        .multilineTextAlignment(.leading)
                        .onSubmit(addVariable)
                    Button("Add", action: addVariable)
                        .disabled(variableName.trimmingCharacters(in: .whitespaces).isEmpty)
                        .help(variableName.trimmingCharacters(in: .whitespaces).isEmpty
                              ? "Type the variable's name first" : "Add it; one with the same name is replaced")
                        .accessibilityLabel("Add variable")
                }
            } label: {
                AgentSettingsLabel(label: "Add variable", error: model.errors[.variables])
            }
        } header: {
            Text("Variables")
        } footer: {
            AgentSettingsNote("Set for \(provider.agentName) when it starts, such as HTTPS_PROXY or an API key, and saved in plain text on \(model.place).")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func addVariable() {
        if model.setVariable(variableName, value: variableValue, for: id) {
            variableName = ""
            variableValue = ""
        }
    }

    // MARK: Name and color

    private func general(_ provider: AgentProviderConfig) -> some View {
        Section {
            AgentSettingsRow(label: "Name", description: "Shown in the model menu and on conversations.", error: model.errors[.name]) {
                AgentSettingsTextField(provider.name ?? "", placeholder: provider.kind.name, label: "Name") { text in
                    let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    model.update(id, .name) { $0.name = name.isEmpty ? nil : name }
                }
            }
            AgentSettingsRow(label: "Accent color", description: "A dot on the logo, to tell accounts apart.") {
                HStack(spacing: 8) {
                    // An empty well draws black, which reads as a chosen color. With none set the
                    // picker stays, nearly invisible, under a swatch that is plainly empty.
                    ZStack {
                        ColorPicker("Accent color", selection: Binding(
                            get: { provider.accentColor.flatMap(RGBColor.init(hex:)).map { Color(nsColor: $0.nsColor) } ?? .clear },
                            set: { color in model.update(id, .accentColor) { $0.accentColor = RGBColor(NSColor(color)).hex.uppercased() } }
                        ), supportsOpacity: false)
                        .labelsHidden()
                        .opacity(provider.accentColor == nil ? 0.02 : 1)
                        if provider.accentColor == nil { AgentNoColorSwatch().allowsHitTesting(false) }
                    }
                    if provider.accentColor != nil {
                        AgentSettingsIconButton("minus.circle", label: "Remove the accent color") { model.update(id, .accentColor) { $0.accentColor = nil } }
                    }
                }
            }
        } header: {
            Text("Name and color")
        }
    }

    // MARK: Advanced

    private func runtime(_ provider: AgentProviderConfig) -> some View {
        let spec = provider.kind.spec
        let errors: [AgentProvidersModel.Field] = [.executable, .home, .shadowHome, .arguments, .autoCompact]
        // Open by itself only when something in it needs fixing: an error, or a custom agent without its command.
        let needed = errors.contains { model.errors[$0] != nil } || (spec.executable == nil && provider.executable == nil)
        let expanded = advanced || needed
        return Section {
            // A disclosure row, as a grouped form's own DisclosureGroup crowds its rows
            // together without the separators the other sections have.
            Button { advanced = !expanded } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Advanced")
                        Text(AgentMarkdownText.attributed(AgentProviderSummary.runsWith(provider)))
                            .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Advanced")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(AgentProviderSummary.runsWith(provider).replacingOccurrences(of: "`", with: ""))
            if expanded {
                AgentSettingsRow(label: "Command", description: spec.executable == nil
                    ? "The command that starts the agent: a name on PATH, or a full path. Required."
                    : "Empty runs `\(spec.executable ?? "")` from PATH. Or a full path, such as one version of several.",
                    error: model.errors[.executable]) {
                    AgentSettingsTextField(provider.executable ?? "", placeholder: spec.executable ?? "e.g. qwen", label: "Command", monospaced: true) { text in
                        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        model.update(id, .executable) { $0.executable = path.isEmpty ? nil : path }
                    }
                }
                if let variable = provider.homeVariable {
                    AgentSettingsRow(label: provider.supportsShadowHome ? "Codex folder" : "Config folder", description: provider.supportsShadowHome
                        ? "Sets \(variable). The shared Codex folder, with its settings and conversations."
                        : "Sets \(variable): where \(provider.agentName) keeps its sign-in, settings and conversations. A folder of its own signs in to another account.",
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
                    AgentSettingsRow(label: "Auto-compact after", description: "Tokens, from 100,000 to 1,000,000, at which Claude Code compacts the conversation. Empty uses its own.",
                                     error: model.errors[.autoCompact]) {
                        AgentSettingsTextField(provider.autoCompactTokens.map(String.init) ?? "", placeholder: "e.g. 300000",
                                               label: "Auto-compact after", alignment: .trailing) { model.setAutoCompact($0, for: id) }
                            .frame(maxWidth: 140)
                    }
                }
                LabeledContent {
                    Text(id).foregroundStyle(.secondary).textSelection(.enabled)
                } label: {
                    AgentSettingsLabel(label: "ID", description: "Conversations remember their provider by it, so it can't change.")
                }
            }
        } footer: {
            if expanded {
                AgentSettingsNote("Changes here apply from each conversation's next start.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private func notes(_ notes: [(String, Bool)?], output: String?) -> some View {
        let shown = notes.compactMap { $0 }
        if !shown.isEmpty || output?.isEmpty == false {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(shown.indices, id: \.self) { AgentSettingsNote(shown[$0].0, error: shown[$0].1) }
                if let output, !output.isEmpty {
                    DisclosureGroup("Output") {
                        Text(output).font(.caption.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.subheadline)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A model in a provider's page: a checkbox for whether the model menu offers it, and a
/// menu to pin it first, move it, or remove one added by ID.
private struct AgentModelRow: View {
    @ObservedObject var model: AgentProvidersModel
    let provider: String
    let descriptor: AgentModelDescriptor

    var body: some View {
        let id = descriptor.id
        let pinned = model.isFavorite(id, for: provider)
        let custom = model.isCustom(id, for: provider)
        let detail = custom ? "\(id) · Added by you" : AgentProviderSummary.modelDetail(descriptor)
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { model.isShown(id, for: provider) }, set: { model.setShown($0, model: id, for: provider) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(descriptor.title)
                    if let detail { Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                }
            }
            .toggleStyle(.checkbox)
            .help("Show \(descriptor.title) in the model menu")
            .accessibilityLabel(AgentSettingsAccessibility.showModel(descriptor.title))
            Spacer(minLength: 8)
            if descriptor.isDefault {
                Text("Default").font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().strokeBorder(.tertiary))
                    .help("\(descriptor.title) is what the agent uses unless another is chosen")
                    .accessibilityLabel("Agent's default")
            }
            if pinned {
                Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                    .help("Pinned: listed first in the model menu")
                    .accessibilityLabel("Pinned")
            }
            Menu {
                actions(id: id, pinned: pinned, custom: custom)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Pin, move or remove \(descriptor.title)")
            .accessibilityLabel(AgentSettingsAccessibility.modelOptions(descriptor.title))
        }
        .contextMenu { actions(id: id, pinned: pinned, custom: custom) }
    }

    @ViewBuilder
    private func actions(id: String, pinned: Bool, custom: Bool) -> some View {
        Button(pinned ? "Unpin" : "Pin to Top") { model.setFavorite(!pinned, model: id, for: provider) }
        Divider()
        Button("Move Up") { model.move(id, by: -1, for: provider) }.disabled(!model.canMove(id, by: -1, for: provider))
        Button("Move Down") { model.move(id, by: 1, for: provider) }.disabled(!model.canMove(id, by: 1, for: provider))
        if custom {
            Divider()
            Button("Remove", role: .destructive) { model.removeCustomModel(id, for: provider) }
        }
    }
}

// MARK: Building blocks

/// What VoiceOver calls the settings' controls that repeat on every row, each naming its
/// row, so "Remove" or "Options" is never read without saying of what.
enum AgentSettingsAccessibility {
    static func action(_ action: AgentProviderStatusPresentation.Action, _ provider: String) -> String {
        "\(action.title.replacingOccurrences(of: "…", with: "")) \(provider)"
    }
    static func stopWaiting(_ provider: String) -> String { "Stop waiting for \(provider) to sign in" }
    static func remove(_ name: String) -> String { "Remove \(name)" }
    static func showModel(_ model: String) -> String { "Show \(model) in the model menu" }
    static func modelOptions(_ model: String) -> String { "Options for \(model)" }
    static func useInConversations(_ provider: String) -> String { "Use \(provider) in conversations" }
}

/// Text with `code` spans drawn as code, as settings copy names commands that way.
enum AgentMarkdownText {
    static func attributed(_ text: String) -> AttributedString {
        guard var parsed = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(text)
        }
        // An address or URL in a status reads as text; a link there would look like an action.
        for run in parsed.runs where run.link != nil { parsed[run.range].link = nil }
        return parsed
    }
}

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
                Text(AgentMarkdownText.attributed(description)).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Label {
                    Text(error)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                }
                .font(.subheadline).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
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
        Text(AgentMarkdownText.attributed(text)).font(.subheadline).foregroundStyle(error ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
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
/// it isn't being edited. A secret one hides its value until its eye is clicked. Text
/// starts at the leading edge, as System Settings sets names, paths and URLs, so a long
/// value reads from its start; a number may sit trailing instead.
struct AgentSettingsTextField: View {
    let value: String
    let placeholder: String
    let label: String
    var monospaced = false
    var secret = false
    var alignment = TextAlignment.leading
    let commit: (String) -> Void
    @State private var text: String
    @State private var revealed = false
    @FocusState private var focused: Bool

    init(_ value: String, placeholder: String, label: String, monospaced: Bool = false, secret: Bool = false,
         alignment: TextAlignment = .leading, commit: @escaping (String) -> Void) {
        self.value = value
        self.placeholder = placeholder
        self.label = label
        self.monospaced = monospaced
        self.secret = secret
        self.alignment = alignment
        self.commit = commit
        _text = State(initialValue: value)
    }

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if secret && !revealed {
                    SecureField(label, text: $text, prompt: Text(placeholder))
                } else {
                    TextField(label, text: $text, prompt: Text(placeholder))
                }
            }
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .multilineTextAlignment(alignment)
            .accessibilityLabel(label)
            .font(monospaced ? .body.monospaced() : .body)
            .frame(maxWidth: .infinity)
            .focused($focused)
            .onSubmit(save)
            .onChange(of: focused) { _, isFocused in if !isFocused { save() } }
            .onChange(of: value) { _, new in if !focused { text = new } }
            if secret {
                AgentSettingsIconButton(revealed ? "eye.slash" : "eye", label: revealed ? "Hide \(label)" : "Show \(label)") {
                    save()
                    revealed.toggle()
                }
            }
        }
    }

    private func save() {
        guard text != value else { return }
        commit(text)
    }
}

private extension View {
    /// Asks before removing a provider, saying what goes with it.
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
        } message: { config in
            Text(AgentProviderSummary.removalConsequence(config))
        }
    }
}

/// An empty color well: an outline crossed by a slash, as macOS draws "no color".
struct AgentNoColorSwatch: View {
    var body: some View {
        Capsule()
            .strokeBorder(Color.secondary.opacity(0.7), lineWidth: 1)
            .overlay {
                GeometryReader { proxy in
                    Path { path in
                        path.move(to: CGPoint(x: proxy.size.width * 0.3, y: proxy.size.height))
                        path.addLine(to: CGPoint(x: proxy.size.width * 0.7, y: 0))
                    }
                    .stroke(Color.red.opacity(0.85), lineWidth: 1.5)
                }
                .clipShape(Capsule())
            }
            .frame(width: 44, height: 22)
            .accessibilityHidden(true)
    }
}
