import AgentCore
import AppKit
import Combine
import SwiftUI

/// The Add Provider sheet: the kind of agent, then its name, ID and accent color when it
/// needs them to stand apart, then how it runs and signs in, then the result: ready, or
/// what is wrong and the action that fixes it. What the backend finds, such as the
/// installed CLI and who it is signed in as, fills in and checks the form as it goes.
/// Another provider of a kind gets a folder of its own, so it can sign in to another account.
///
/// It draws as the settings pages do, a grouped form of stock controls, so it reads as
/// part of the same window.
@MainActor
final class AgentAddProviderSheet: ObservableObject {
    enum Step: Int, CaseIterable, Sendable {
        case provider, identity, config, done

        var title: String {
            switch self {
            case .provider: "Agent"
            case .identity: "Name"
            case .config: "Setup"
            case .done: "Done"
            }
        }
    }

    typealias Probe = (AgentProviderConfig) async -> AgentProviderHealth?

    private let state: AgentProvidersState
    private var settings: AgentProviderSettings { state.settings }
    let kinds: [AgentChatProvider]
    let theme: AgentTheme
    /// Saves the provider; false when it can't be, with the reason from `addError`.
    private let add: (AgentProviderConfig) -> Bool
    /// Why the last add failed.
    var addError: () -> String? = { nil }
    /// Runs a sign-in command where the person can type, when no model follows the sign-in.
    var runCommand: ((String) -> Void)?
    /// Follows with the added provider once the result is dismissed, such as to open its page.
    var finished: ((AgentProviderConfig) -> Void)?
    /// The settings the provider is added to, which follow its checks and sign-in once added.
    weak var model: AgentProvidersModel? {
        didSet {
            following = model?.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }
    private var following: AnyCancellable?
    /// The provider added, which the result step describes.
    @Published private(set) var added: AgentProviderConfig?
    /// The computer the provider is for, by name; nil for this Mac.
    private let computer: String?
    /// Where the CLI runs, as the sheet words it, such as "this Mac".
    var place: String { computer ?? "this Mac" }
    /// Checks a provider on the backend; nil when it can't.
    private var probe: Probe?
    @Published private(set) var draft: AgentProviderDraft
    @Published private(set) var step = Step.provider
    /// Why the step can't go on, shown until the form changes.
    @Published private(set) var error: String?
    /// CLIs found in this app's PATH and the usual install folders, by kind: what the
    /// sheet shows until, or when, the backend can't say.
    private(set) var detected: [AgentChatProvider: String]
    /// What the backend found for each kind's CLI in its default setup.
    @Published private(set) var found: [AgentChatProvider: AgentProviderHealth] = [:]
    /// What the backend found for the form as it stands.
    @Published private(set) var draftHealth: AgentProviderHealth?
    /// Whether the form is being checked now.
    @Published private(set) var checkingDraft = false
    /// Each form checked so far, so going back to one doesn't wait for the backend again.
    private var checked: [AgentProviderConfig: AgentProviderHealth] = [:]
    private var draftProbe: Task<Void, Never>?
    private(set) var window: NSWindow?
    private weak var hostWindow: NSWindow?

    /// `detected` overrides the CLIs this Mac's folders hold, as tests do; nil looks for
    /// them unless `computer` names another one, whose backend alone can tell.
    init(state: AgentProvidersState, theme: AgentTheme, probe: Probe?, computer: String? = nil,
         detected: [AgentChatProvider: String]? = nil, add: @escaping (AgentProviderConfig) -> Bool) {
        self.state = state
        self.theme = theme
        kinds = state.kinds
        self.probe = probe
        self.add = add
        self.computer = computer
        let detected = detected ?? (computer == nil ? AgentProviderDraft.detectInstallations(kinds: state.kinds) : [:])
        self.detected = detected
        let added = Set(state.settings.providers.map(\.kind))
        let initial = state.kinds.first { detected[$0] != nil && !added.contains($0) }
            ?? state.kinds.first { !added.contains($0) && $0 != .acp } ?? state.kinds.first ?? .claude
        draft = AgentProviderDraft(kind: initial, settings: state.settings)
        draft.suggest(executable: detected[initial])
        probeKinds()
    }

    // MARK: Showing

    /// Shows the sheet on `window`, or alone when there is none.
    func present(on window: NSWindow?) {
        let host = NSHostingController(rootView: AgentAddProviderView(sheet: self))
        host.sizingOptions = [.preferredContentSize]
        let panel = AgentAddProviderPanel(contentViewController: host)
        panel.styleMask = [.titled, .docModalWindow]
        panel.title = "Add Provider"
        panel.isReleasedWhenClosed = false
        panel.appearance = window?.appearance ?? theme.nsAppearance
        panel.onCancel = { [weak self] in self?.dismiss() }
        self.window = panel
        hostWindow = window
        if let window {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func dismiss() {
        draftProbe?.cancel()
        probe = nil
        guard let window else { return }
        self.window = nil
        if let hostWindow { hostWindow.endSheet(window) } else { window.orderOut(nil) }
    }

    // MARK: Checking on the backend

    /// Asks the backend about each kind's CLI as it runs with nothing set.
    private func probeKinds() {
        guard let probe else { return }
        for kind in kinds where kind.spec.executable != nil {
            Task { [weak self] in
                let health = await probe(AgentProviderConfig(id: kind.rawValue, kind: kind))
                guard let self, self.probe != nil else { return }
                guard let health else { return self.probeUnavailable() }
                self.found[kind] = health
                if kind == self.draft.kind { self.suggestFound() }
            }
        }
    }

    /// Fills in the executable the backend found for the draft's kind.
    private func suggestFound() {
        guard found[draft.kind] != nil else { return }
        draft.suggest(executable: foundPath(draft.kind))
    }

    /// Where the kind's CLI is: as the backend runs it, else as this app found it, as the
    /// backend's PATH may leave out a folder such as `~/.bun/bin`.
    private func foundPath(_ kind: AgentChatProvider) -> String? {
        if let health = found[kind], health.installed, let path = health.executablePath { return path }
        return detected[kind]
    }

    /// A backend that can't check providers it hasn't saved: the sheet keeps to what it detects itself.
    private func probeUnavailable() {
        probe = nil
        draftProbe?.cancel()
        checkingDraft = false
        objectWillChange.send()
    }

    /// Checks the form as it stands after a pause in typing.
    private func checkDraft(after delay: Duration = .milliseconds(450)) {
        draftProbe?.cancel()
        draftProbe = nil
        var config = draft.config
        config.id = draft.kind.rawValue
        config.name = nil
        config.accentColor = nil
        draftHealth = checked[config]
        checkingDraft = false
        guard let probe, draftHealth == nil, draft.configError() == nil, (try? config.validate()) != nil else { return }
        checkingDraft = true
        draftProbe = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let health = await probe(config)
            guard !Task.isCancelled, let self, self.probe != nil else { return }
            self.draftProbe = nil
            self.checkingDraft = false
            guard let health else { return self.probeUnavailable() }
            self.checked[config] = health
            self.draftHealth = health
            if self.step == .done { self.announceResult() }
        }
    }

    // MARK: Steps

    /// Whether the form asks for a name: for another account of a kind already added, which
    /// needs one to tell them apart, and for a custom agent, which has no name of its own.
    var needsIdentity: Bool { draft.kind == .acp || !draft.siblings(settings).isEmpty }

    /// The steps before the result.
    var shownSteps: [Step] { [.provider] + (needsIdentity ? [.identity] : []) + [.config] }

    private func show(_ next: Step) {
        step = next
        error = nil
        if step == .config { checkDraft(after: .zero) }
        if step == .done { announceResult() }
    }

    func back() {
        let list = shownSteps
        guard let index = list.firstIndex(of: step), index > 0 else { return dismiss() }
        show(list[index - 1])
    }

    func next() {
        switch step {
        case .provider:
            show(needsIdentity ? .identity : .config)
        case .identity:
            if let error = draft.identityError(settings) { return fail(error) }
            show(.config)
        case .config:
            if let error = draft.configError() ?? draft.identityError(settings) { return fail(error) }
            let config = draft.config
            guard add(config) else { return fail(addError() ?? "The provider couldn't be added.") }
            added = config
            show(.done)
        case .done:
            // A sign-in under way goes on; the provider's page shows it to the end.
            dismiss()
            if let added { finished?(added) }
        }
    }

    /// The default button's title.
    var nextTitle: String {
        switch step {
        case .provider, .identity: "Next"
        case .config: "Add Provider"
        case .done: "Done"
        }
    }

    private func fail(_ message: String) {
        error = message
    }

    // MARK: Result

    /// What the added provider can do now, as its page shows it, with the action that fixes
    /// it: the settings' own view once they have checked it, else the form's last check.
    var result: AgentProviderStatusPresentation? {
        guard let added else { return nil }
        if let model, model.health(added.id) != nil || model.signIns[added.id] != nil, let status = model.presentation(added.id) {
            return status
        }
        if draftProbe != nil { return AgentProviderSummary.presentation(added, health: nil) }
        guard var health = draftHealth else {
            return .init(level: .pending, title: "Added", detail: "AgentKit checks it in a moment; its page shows what it finds.")
        }
        health.provider = added.id
        return AgentProviderSummary.presentation(added, health: health)
    }

    /// The result's headline, such as "Claude Code is ready".
    var resultTitle: String {
        guard let added, let result else { return "" }
        switch result.level {
        case .ready: return "\(added.title) is ready"
        case .attention: return "\(added.title) is ready, and an update is available"
        case .pending:
            if model?.signIns[added.id] != nil { return "\(added.title) was added. \(result.title)" }
            return result.isBusy ? "\(added.title) was added. Checking it…" : "\(added.title) was added"
        case .blocked, .off: return "\(added.title) was added, but it can't start yet"
        }
    }

    /// The line under the headline: why, and what to do, without repeating the headline.
    var resultDetail: String {
        guard let result else { return "" }
        if result.level == .ready || result.level == .pending || result.detail.isEmpty { return result.detail }
        return "\(result.title). \(result.detail)"
    }

    /// What happens after Done, given the result's action.
    var resultNext: String {
        if let added, model?.signIns[added.id]?.phase == .waiting {
            return "Done closes this; its settings, which open next, keep following the sign-in."
        }
        return switch result?.action {
        case .signIn: "Sign in now, or later from its settings, which open next."
        case .install: "Its settings open next. Choose Install there."
        case .update: "Its settings open next. Choose Update there."
        case .checkAgain: "Its settings open next. Fix the command or variables there; it is checked again as you change them."
        case .turnOn, nil: "Its settings open next. You can change anything there later."
        }
    }

    /// The sign-in the result offers: its command as the form's check found it.
    var resultSignInCommand: String? {
        guard let added else { return nil }
        return model?.signInCommand(added.id) ?? draftHealth?.signInCommand
    }

    /// Runs the added provider's sign-in; the settings follow it to the end when they have it.
    func signIn() {
        guard let added, let command = resultSignInCommand else { return }
        if let model, model.signIn(added.id, command: command) { return }
        runCommand?(command)
    }

    private func announceResult() {
        guard let result, let window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: "\(resultTitle). \(result.detail)", .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    // MARK: Agent

    /// The line beside a kind: whether it is added already and what was found of its CLI.
    func kindDetail(_ kind: AgentChatProvider) -> String {
        AgentProviderSummary.kind(kind, settings: settings, found: found[kind], detected: detected[kind] != nil, checking: probe != nil)
    }

    func choose(_ kind: AgentChatProvider) {
        guard kind != draft.kind else { return }
        draft.reset(kind, settings: settings)
        draftHealth = nil
        error = nil
        draft.suggest(executable: foundPath(kind))
    }

    // MARK: Name

    func setLabel(_ text: String) {
        draft.setLabel(text, settings: settings)
        error = nil
    }

    func setID(_ text: String) {
        draft.id = text
        draft.idEdited = true
        error = nil
    }

    func chooseAccent(_ hex: String?) { draft.accentColor = hex }

    /// The providers of this kind already added, as the name step lists them.
    var siblings: [AgentProviderConfig] { draft.siblings(settings) }

    // MARK: Setup

    func setHome(_ text: String) { edit { $0.home = text } }
    func setShadowHome(_ text: String) { edit { $0.shadowHome = text } }
    func setExecutable(_ text: String) { edit { $0.executable = text } }
    func setArguments(_ text: String) {
        draft.arguments = text
        error = nil
    }
    func setAPIKeyVariable(_ name: String) { edit { $0.apiKeyVariable = name } }
    func setAPIKey(_ text: String) { edit { $0.apiKey = text } }

    func useAPIKey(_ on: Bool) { edit { $0.useAPIKey = on } }

    /// Applies a field's edit, then checks the form again.
    private func edit(_ change: (inout AgentProviderDraft) -> Void) {
        change(&draft)
        error = nil
        checkDraft()
    }

    /// What a check of the form found, and whether that is a problem.
    var findings: (text: String, problem: Bool) { draft.status(health: draftHealth, checking: checkingDraft) }

    /// Why the form may not be the separate account it is meant to be, or nil.
    var warning: String? { draft.warning(health: draftHealth, state: state) }

    var executableDescription: String {
        let spec = draft.kind.spec
        guard let name = spec.executable else { return "The agent to run: a command on PATH, or a full path." }
        let typed = draft.executable.trimmingCharacters(in: .whitespaces)
        if let path = draftHealth?.executablePath, draftHealth?.installed == true {
            return typed.isEmpty || typed == path ? "Runs \(path)." : "Runs \(path). Empty runs \(name) from PATH."
        }
        if !typed.isEmpty, typed == draft.suggestedExecutable { return "Found on \(place). Empty runs \(name) from PATH." }
        return "Empty runs \(name) from PATH."
    }

    static func list(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + items[items.count - 1]
    }
}

/// The sheet's window, which Escape closes as Cancel does.
private final class AgentAddProviderPanel: NSPanel {
    var onCancel: (() -> Void)?
    override func cancelOperation(_ sender: Any?) { onCancel?() }
    override var canBecomeKey: Bool { true }
}

// MARK: The sheet's views

struct AgentAddProviderView: View {
    @ObservedObject var sheet: AgentAddProviderSheet

    var body: some View {
        VStack(spacing: 0) {
            header
            Form { content }
                .formStyle(.grouped)
                .scrollContentBackground(.hidden)
            Divider()
            buttons
        }
        .frame(width: 560, height: height)
        // The sheet's own color under the form, as its window draws it, so a snapshot of
        // the content alone, as tests take, reads the same.
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Each step's height: the agents' list and the setup fields need room, the result less.
    private var height: CGFloat {
        switch sheet.step {
        case .provider: 600
        case .identity: 440
        case .config: 600
        case .done: 300
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(heading).font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(AgentMarkdownText.attributed(intro)).font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            if let index = sheet.shownSteps.firstIndex(of: sheet.step), sheet.shownSteps.count > 1 {
                Text("Step \(index + 1) of \(sheet.shownSteps.count)").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityLabel("Step \(index + 1) of \(sheet.shownSteps.count), \(sheet.step.title)")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 20)
    }

    private var heading: String {
        switch sheet.step {
        case .provider: "Add Provider"
        case .identity: sheet.draft.kind == .acp ? "Name the Agent" : "Name This Account"
        case .config: "Set Up \(sheet.draft.kind == .acp ? (sheet.draft.label.isEmpty ? "the Agent" : sheet.draft.label) : sheet.draft.kind.name)"
        case .done: "Provider Added"
        }
    }

    private var intro: String {
        switch sheet.step {
        case .provider:
            "Choose a coding agent. Choose one you already added to connect another account, such as a work subscription."
        case .identity:
            sheet.siblings.isEmpty
                ? "Shown in the model menu and on conversations."
                : "You already have \(AgentAddProviderSheet.list(sheet.siblings.map { "“\($0.title)”" })). A name, such as Work or Personal, tells the accounts apart."
        case .config:
            "AgentKit filled in what it found on \(sheet.place). You can change any of it later in its settings."
        case .done:
            ""
        }
    }

    @ViewBuilder
    private var content: some View {
        switch sheet.step {
        case .provider: AgentAddProviderKinds(sheet: sheet)
        case .identity: AgentAddProviderIdentity(sheet: sheet)
        case .config: AgentAddProviderSetup(sheet: sheet)
        case .done: AgentAddProviderResult(sheet: sheet)
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if sheet.step != .done {
                Button("Cancel") { sheet.dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            Spacer()
            if sheet.step != .done, sheet.step != .provider {
                Button("Back") { sheet.back() }
            }
            Button(sheet.nextTitle) { sheet.next() }
                .keyboardShortcut(.defaultAction)
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }
}

/// The first step: every kind of agent, with whether its CLI is here and whether one is added.
private struct AgentAddProviderKinds: View {
    @ObservedObject var sheet: AgentAddProviderSheet

    var body: some View {
        Section {
            ForEach(sheet.kinds, id: \.self) { kind in
                let selected = kind == sheet.draft.kind
                Button { sheet.choose(kind) } label: {
                    HStack(spacing: 10) {
                        if let image = AgentLogo.image(for: kind, theme: sheet.theme) {
                            Image(nsImage: image).resizable().frame(width: 24, height: 24).accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.name)
                            Text(kind == .acp ? "Any Agent Client Protocol agent" : kind.spec.vendor ?? "")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        if kind != .acp {
                            Text(sheet.kindDetail(kind)).font(.subheadline).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Image(systemName: "checkmark").font(.body.weight(.semibold)).foregroundStyle(Color.accentColor)
                            .opacity(selected ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(kind.name)
                .accessibilityValue(kind == .acp ? "Any Agent Client Protocol agent" : sheet.kindDetail(kind))
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
    }
}

/// The name step: the name, the ID it derives, and an accent color.
private struct AgentAddProviderIdentity: View {
    @ObservedObject var sheet: AgentAddProviderSheet

    var body: some View {
        Section {
            LabeledContent("Name") {
                TextField("Name", text: Binding(get: { sheet.draft.label }, set: { sheet.setLabel($0) }),
                          prompt: Text(sheet.siblings.isEmpty ? sheet.draft.kind.name : "e.g. Work or Personal"))
                    .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading)
            }
            LabeledContent("ID") {
                TextField("ID", text: Binding(get: { sheet.draft.id }, set: { sheet.setID($0) }), prompt: Text(sheet.draft.kind.rawValue))
                    .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading).font(.body.monospaced())
            }
            LabeledContent("Accent color") {
                AgentAccentChoices(selected: sheet.draft.accentColor) { sheet.chooseAccent($0) }
            }
        } footer: {
            AgentAddProviderFooter(error: sheet.error,
                                   note: "The ID has letters, digits, “-” or “_”, and can't change later. The color marks the logo in the model menu.")
        }
    }
}

/// Preset accent colors as round swatches, with None first.
struct AgentAccentChoices: View {
    let selected: String?
    let choose: (String?) -> Void

    var body: some View {
        HStack(spacing: 6) {
            swatch(nil)
            ForEach(AgentProviderConfig.accentColors, id: \.self) { swatch($0) }
        }
    }

    private func swatch(_ hex: String?) -> some View {
        let on = selected?.uppercased() == hex?.uppercased()
        return Button { choose(hex) } label: {
            ZStack {
                if let color = hex.flatMap(RGBColor.init(hex:)) {
                    Circle().fill(Color(nsColor: color.nsColor))
                } else {
                    Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1)
                    Image(systemName: "line.diagonal").font(.system(size: 10, weight: .semibold)).foregroundStyle(Color(nsColor: .systemRed))
                }
            }
            .frame(width: 18, height: 18)
            .padding(2)
            .overlay(Circle().strokeBorder(on ? Color.primary.opacity(0.7) : .clear, lineWidth: 1.5))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(hex == nil ? "No color" : hex ?? "")
        .accessibilityLabel(hex.map { AgentAccentChoices.name($0) } ?? "No color")
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// The preset colors by name, for VoiceOver.
    static func name(_ hex: String) -> String {
        let names = ["#F2701B": "Orange", "#E5484D": "Red", "#D6409F": "Pink", "#8E4BF2": "Purple",
                     "#1F6FEB": "Blue", "#1E9AA0": "Teal", "#2FA84A": "Green", "#F29D1B": "Yellow"]
        return names[hex.uppercased()] ?? hex
    }
}

/// The setup step: what was found, how it signs in, its folders and its command.
private struct AgentAddProviderSetup: View {
    @ObservedObject var sheet: AgentAddProviderSheet

    var body: some View {
        let spec = sheet.draft.kind.spec
        let findings = sheet.findings
        if !findings.text.isEmpty || sheet.warning != nil {
            Section {
                if !findings.text.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if sheet.checkingDraft {
                            ProgressView().controlSize(.mini).accessibilityHidden(true)
                        } else {
                            Image(systemName: findings.problem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(findings.problem ? Color(nsColor: .systemOrange) : Color(nsColor: .systemGreen))
                                .accessibilityHidden(true)
                        }
                        Text(AgentMarkdownText.attributed(findings.text)).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                if let warning = sheet.warning {
                    Label { Text(warning).fixedSize(horizontal: false, vertical: true) } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color(nsColor: .systemOrange))
                    }
                }
            }
        }
        if !spec.apiKeyVariables.isEmpty {
            Section {
                Picker("Sign in with", selection: Binding(get: { sheet.draft.useAPIKey }, set: { sheet.useAPIKey($0) })) {
                    Text(spec.signInCommand.map { "Account (\($0))" } ?? "Account").tag(false)
                    Text("API key").tag(true)
                }
                if sheet.draft.useAPIKey {
                    if spec.apiKeyVariables.count > 1 {
                        Picker("Variable", selection: Binding(get: { sheet.draft.apiKeyVariable }, set: { sheet.setAPIKeyVariable($0) })) {
                            ForEach(spec.apiKeyVariables, id: \.self) { Text($0).tag($0) }
                        }
                    }
                    LabeledContent("API key") {
                        SecureField("API key", text: Binding(get: { sheet.draft.apiKey }, set: { sheet.setAPIKey($0) }),
                                    prompt: Text(sheet.draft.apiKeyVariable))
                            .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading)
                    }
                }
            } footer: {
                AgentSettingsNote(sheet.draft.useAPIKey
                    ? "Usage is billed to the key, saved as \(sheet.draft.apiKeyVariable) in plain text on \(sheet.place)."
                    : spec.homeVariable == nil
                        ? "An account uses its subscription. \(sheet.draft.kind.name) keeps one per Mac, so another account needs an API key."
                        : "An account uses its subscription; an API key bills usage to the key.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        if let variable = spec.homeVariable {
            Section {
                LabeledContent(sheet.draft.kind == .codex ? "Codex folder" : "Config folder") {
                    TextField("\(variable) folder", text: Binding(get: { sheet.draft.home }, set: { sheet.setHome($0) }),
                              prompt: Text(spec.defaultHome ?? ""))
                        .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading).font(.body.monospaced())
                }
                if sheet.draft.kind == .codex {
                    LabeledContent("Account folder") {
                        TextField("Account folder", text: Binding(get: { sheet.draft.shadowHome }, set: { sheet.setShadowHome($0) }),
                                  prompt: Text("e.g. ~/.codex-agentkit/personal"))
                            .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading).font(.body.monospaced())
                    }
                }
            } footer: {
                AgentSettingsNote(sheet.draft.kind == .codex
                    ? "The account folder keeps this sign-in apart while sharing conversations and settings with the Codex folder."
                    : "Sets \(variable): where it keeps its sign-in and conversations. A folder of its own signs in to another account.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        Section {
            LabeledContent("Command") {
                TextField("Command", text: Binding(get: { sheet.draft.executable }, set: { sheet.setExecutable($0) }),
                          prompt: Text(spec.executable ?? "e.g. qwen"))
                    .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading).font(.body.monospaced())
            }
            LabeledContent("Launch arguments") {
                TextField("Launch arguments", text: Binding(get: { sheet.draft.arguments }, set: { sheet.setArguments($0) }),
                          prompt: Text(spec.argumentsExample ?? ""))
                    .textFieldStyle(.roundedBorder).labelsHidden().multilineTextAlignment(.leading).font(.body.monospaced())
            }
        } footer: {
            AgentAddProviderFooter(error: sheet.error, note: "\(sheet.executableDescription) \(AgentProviderSummary.arguments(sheet.draft.kind))")
        }
    }
}

/// A section's footer: the step's error in red, else its note.
private struct AgentAddProviderFooter: View {
    let error: String?
    let note: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let error {
                Label { Text(error) } icon: { Image(systemName: "exclamationmark.circle.fill") }
                    .font(.subheadline).foregroundStyle(Color(nsColor: .systemRed)).fixedSize(horizontal: false, vertical: true)
            }
            AgentSettingsNote(note)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The result: whether the provider can start, and the action that fixes it.
private struct AgentAddProviderResult: View {
    @ObservedObject var sheet: AgentAddProviderSheet

    var body: some View {
        if let result = sheet.result, let added = sheet.added {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    Group {
                        if result.isBusy {
                            ProgressView().controlSize(.regular)
                        } else {
                            Image(systemName: symbol(result.level)).font(.system(size: 28)).foregroundStyle(color(result.level))
                        }
                    }
                    .frame(width: 32)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(sheet.resultTitle).font(.headline).fixedSize(horizontal: false, vertical: true)
                        Text(AgentMarkdownText.attributed(sheet.resultDetail))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    Spacer(minLength: 0)
                    if sheet.model?.signIns[added.id]?.phase == .waiting {
                        Button("Cancel") { sheet.model?.cancelSignIn(added.id) }
                            .help("Stop waiting for this sign-in. Anything still open in the terminal stays open.")
                            .accessibilityLabel(AgentSettingsAccessibility.stopWaiting(added.title))
                    }
                }
                if sheet.model?.signIns[added.id]?.phase != .waiting, result.action == .signIn, sheet.resultSignInCommand != nil {
                    LabeledContent("Sign in to \(added.title)") {
                        Button("Sign In…") { sheet.signIn() }
                            .help(sheet.resultSignInCommand.map { "Runs \($0) in a terminal" } ?? "")
                    }
                }
            } footer: {
                AgentSettingsNote(sheet.resultNext).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func symbol(_ level: AgentProviderStatusPresentation.Level) -> String {
        switch level {
        case .ready: "checkmark.circle.fill"
        case .attention: "arrow.up.circle.fill"
        case .blocked: "exclamationmark.circle.fill"
        case .pending, .off: "clock"
        }
    }

    private func color(_ level: AgentProviderStatusPresentation.Level) -> Color {
        switch level {
        case .ready: Color(nsColor: .systemGreen)
        case .attention: Color(nsColor: .systemOrange)
        case .blocked: Color(nsColor: .systemRed)
        case .pending, .off: .secondary
        }
    }
}

extension AgentProvidersModel {
    /// Shows the Add Provider form on `window`, or alone without one, and adds the provider
    /// it makes; `added` follows with it, such as to open its page.
    public func presentAddProvider(on window: NSWindow?, theme: AgentTheme? = nil, added: ((AgentProviderConfig) -> Void)? = nil) {
        guard let state, window?.attachedSheet == nil else { return }
        let probe = management.probe
        let sheet = AgentAddProviderSheet(state: state, theme: theme ?? .shared, probe: probe.map { probe in { await probe($0) } },
                                          computer: management.computer) { [weak self] config in
            self?.add(config) ?? false
        }
        sheet.model = self
        sheet.addError = { [weak self] in self?.errors[.providers] }
        sheet.runCommand = { [weak self] command in
            if let run = self?.runCommand { run(command) } else { AgentTerminalLauncher.open(command) }
        }
        sheet.finished = { config in added?(config) }
        sheet.present(on: window)
    }
}
