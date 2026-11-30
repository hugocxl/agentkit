import AgentCore
import AppKit

/// The Add Provider dialog in three steps: the kind of agent, the provider's label, ID and
/// accent color, then how it runs and signs in. What the backend finds, such as the
/// installed CLI and who it is signed in as, fills in and checks the form as it goes.
/// Another provider of a kind gets a folder of its own, so it can sign in to another account.
@MainActor
final class AgentAddProviderSheet: AgentSheetWindow {
    enum Step: Int, CaseIterable, Sendable {
        case provider, identity, config

        var title: String {
            switch self {
            case .provider: "Provider"
            case .identity: "Identity"
            case .config: "Config"
            }
        }
    }

    typealias Probe = (AgentProviderConfig) async -> AgentProviderHealth?

    private let state: AgentProvidersState
    private var settings: AgentProviderSettings { state.settings }
    private let kinds: [AgentChatProvider]
    private let theme: AgentTheme
    private let add: (AgentProviderConfig) -> Void
    /// The computer the provider is for, by name; nil for this Mac.
    private let computer: String?
    /// Where the CLI runs, as the dialog words it, such as "this Mac".
    private var place: String { computer ?? "this Mac" }
    /// Checks a provider on the backend; nil when it can't.
    private var probe: Probe?
    private(set) var draft: AgentProviderDraft
    private(set) var step = Step.provider
    /// CLIs found in this app's PATH and the usual install folders, by kind: what the
    /// dialog shows until, or when, the backend can't say.
    private(set) var detected: [AgentChatProvider: String]
    /// What the backend found for each kind's CLI in its default setup.
    private(set) var found: [AgentChatProvider: AgentProviderHealth] = [:]
    /// What the backend found for the form as it stands.
    private(set) var draftHealth: AgentProviderHealth?
    /// Each form checked so far, so going back to one doesn't wait for the backend again.
    private var checked: [AgentProviderConfig: AgentProviderHealth] = [:]
    private var draftProbe: Task<Void, Never>?

    private let steps = NSStackView()
    private let body = NSStackView()
    private let errorLabel: NSTextField
    let backButton = PillButton("Cancel")
    let nextButton = PillButton("Next", style: .primary)
    private(set) var tiles: [AgentChatProvider: AgentProviderTile] = [:]
    private var swatches: [String: NSButton] = [:]
    /// The config step's lines that follow what the backend finds, updated in place so typing isn't interrupted.
    private let statusLabel: NSTextField
    private let warningLabel: NSTextField
    private let executableNote: NSTextField
    private(set) weak var labelField: AgentInsetTextField?
    private(set) weak var idField: AgentInsetTextField?
    private(set) weak var executableField: AgentInsetTextField?

    /// `detected` overrides the CLIs this Mac's folders hold, as tests do; nil looks for
    /// them unless `computer` names another one, whose backend alone can tell.
    init(state: AgentProvidersState, theme: AgentTheme, probe: Probe?, computer: String? = nil,
                detected: [AgentChatProvider: String]? = nil, add: @escaping (AgentProviderConfig) -> Void) {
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
        errorLabel = AgentDialogParts.note("", color: theme.danger)
        statusLabel = AgentDialogParts.note("", color: theme.fgMuted)
        warningLabel = AgentDialogParts.note("", color: theme.warning)
        executableNote = AgentDialogParts.note("", color: theme.fgMuted)
        let content = NSStackView()
        super.init(content: content, width: 540, theme: theme)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 14
        steps.orientation = .horizontal
        steps.spacing = 18
        body.orientation = .vertical
        body.alignment = .leading
        body.spacing = 12
        errorLabel.isHidden = true
        let intro = state.settings.providers.isEmpty
            ? "Choose the coding agent to use in conversations. AgentKit fills in what it finds on \(place); you can change any of it now or later."
            : "Add another coding agent, or another account of one you already use, such as a work and a personal subscription."
        nextButton.keyEquivalent = "\r"
        let rows: [NSView] = [
            AgentDialogParts.title("Add Provider"),
            AgentDialogParts.note(intro, color: theme.fgMuted),
            steps, body, errorLabel,
            AgentDialogParts.buttons(trailing: [backButton, nextButton]),
        ]
        for row in rows {
            content.addArrangedSubview(row)
            row.translatesAutoresizingMaskIntoConstraints = false
            row.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
        }
        backButton.onPress = { [weak self] in self?.back() }
        nextButton.onPress = { [weak self] in self?.next() }
        onCancel = { [weak self] in self?.dismiss() }
        show(.provider)
        probeKinds()
    }

    override func dismiss() {
        draftProbe?.cancel()
        probe = nil
        super.dismiss()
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
                self.tiles[kind]?.detail = self.tileDetail(kind)
                if kind == self.draft.kind { self.suggestFound() }
            }
        }
    }

    /// Fills in the executable the backend found for the draft's kind.
    private func suggestFound() {
        guard found[draft.kind] != nil else { return }
        let before = draft.executable
        draft.suggest(executable: foundPath(draft.kind))
        if draft.executable != before { executableField?.stringValue = draft.executable }
        if step == .config { refreshFindings() }
    }

    /// Where the kind's CLI is: as the backend runs it, else as this app found it, as the
    /// backend's PATH may leave out a folder such as `~/.bun/bin`.
    private func foundPath(_ kind: AgentChatProvider) -> String? {
        if let health = found[kind], health.installed, let path = health.executablePath { return path }
        return detected[kind]
    }

    /// A backend that can't check providers it hasn't saved: the dialog keeps to what it detects itself.
    private func probeUnavailable() {
        probe = nil
        draftProbe?.cancel()
        for (kind, tile) in tiles { tile.detail = tileDetail(kind) }
        if step == .config { refreshFindings() }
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
        guard let probe, draftHealth == nil, draft.kind.spec.executable != nil, draft.configError() == nil,
              (try? config.validate()) != nil else { return refreshFindings() }
        draftProbe = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let health = await probe(config)
            guard !Task.isCancelled, let self, self.probe != nil else { return }
            self.draftProbe = nil
            guard let health else { return self.probeUnavailable() }
            self.checked[config] = health
            self.draftHealth = health
            self.refreshFindings()
        }
        refreshFindings()
    }

    // MARK: Steps

    private func show(_ next: Step) {
        step = next
        errorLabel.isHidden = true
        backButton.title = step == .provider ? "Cancel" : "Back"
        nextButton.title = step == .config ? "Add Provider" : "Next"
        steps.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in Step.allCases {
            let done = item.rawValue < step.rawValue
            let label = makeLabel("\(done ? "✓" : String(item.rawValue + 1))  \(item.title)",
                                  font: item == step ? AppFont.bodyMedium : AppFont.body,
                                  color: item == step ? theme.fg : theme.fgMuted)
            steps.addArrangedSubview(label)
        }
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let views: [NSView]
        switch step {
        case .provider: views = providerStep()
        case .identity: views = identityStep()
        case .config: views = configStep()
        }
        for view in views {
            body.addArrangedSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            view.widthAnchor.constraint(equalTo: body.widthAnchor).isActive = true
        }
        if step == .config { checkDraft(after: .zero) }
        fitContent()
    }

    func back() {
        guard let previous = Step(rawValue: step.rawValue - 1) else { return dismiss() }
        show(previous)
    }

    func next() {
        switch step {
        case .provider:
            show(.identity)
        case .identity:
            if let error = draft.identityError(settings) { return fail(error) }
            show(.config)
        case .config:
            if let error = draft.configError() ?? draft.identityError(settings) { return fail(error) }
            let config = draft.config
            dismiss()
            add(config)
        }
    }

    private func fail(_ message: String) {
        errorLabel.stringValue = message
        errorLabel.isHidden = false
        fitContent()
    }

    // MARK: Provider

    private func providerStep() -> [NSView] {
        tiles = [:]
        var rows: [NSView] = []
        for pair in stride(from: 0, to: kinds.count, by: 2).map({ Array(kinds[$0 ..< min($0 + 2, kinds.count)]) }) {
            let views: [NSView] = pair.map(tile)
            let row = NSStackView(views: views)
            row.distribution = .fillEqually
            row.spacing = 10
            if views.count == 1 { row.addArrangedSubview(NSView()) }
            rows.append(row)
        }
        let grid = AgentDialogParts.column(rows, spacing: 10)
        return [grid, AgentDialogParts.note("Pick one you already added to connect another account, such as a second Claude subscription.",
                                            color: theme.fgMuted)]
    }

    private func tile(_ kind: AgentChatProvider) -> AgentProviderTile {
        let title = kind.spec.vendor.map { "\(kind.name)  ·  \($0)" } ?? kind.name
        let tile = AgentProviderTile(kind: kind, title: title, image: AgentLogo.image(for: kind, theme: theme), theme: theme)
        tile.detail = tileDetail(kind)
        tile.isSelected = kind == draft.kind
        tile.onPick = { [weak self] kind in self?.choose(kind) }
        tiles[kind] = tile
        return tile
    }

    /// The line under a kind's name: whether it is added already and what was found of its CLI.
    func tileDetail(_ kind: AgentChatProvider) -> String {
        AgentProviderSummary.kind(kind, settings: settings, found: found[kind], detected: detected[kind] != nil, checking: probe != nil)
    }

    func choose(_ kind: AgentChatProvider) {
        if kind != draft.kind {
            draft.reset(kind, settings: settings)
            draftHealth = nil
            draft.suggest(executable: foundPath(kind))
        }
        for (other, tile) in tiles { tile.isSelected = other == kind }
    }

    // MARK: Identity

    private func identityStep() -> [NSView] {
        let others = draft.siblings(settings)
        let label = AgentInsetTextField(value: draft.label, placeholder: others.isEmpty ? draft.kind.name : "e.g. Work or Personal", label: "Label")
        let id = AgentInsetTextField(value: draft.id, placeholder: draft.kind.rawValue, label: "ID", monospaced: true)
        label.onChange = { [weak self, weak id] text in
            guard let self else { return }
            draft.setLabel(text, settings: settings)
            if !draft.idEdited { id?.stringValue = draft.id }
        }
        id.onChange = { [weak self] text in
            self?.draft.id = text
            self?.draft.idEdited = true
        }
        labelField = label
        idField = id
        initialFirstResponder = label.field
        let labelNote = others.isEmpty
            ? "Shown in the model menu and usage. Empty shows “\(draft.kind.name)”."
            : "You already have \(Self.list(others.map { "“\($0.title)”" })). A label, such as Work or Personal, tells the accounts apart in the model menu and usage."
        return [
            AgentDialogParts.field("Label", label, color: theme.fgMuted),
            AgentDialogParts.note(labelNote, color: theme.fgMuted),
            AgentDialogParts.field("ID", id, color: theme.fgMuted),
            AgentDialogParts.note("Letters, digits, “-” or “_”. Conversations keep it, so it can't change later.", color: theme.fgMuted),
            AgentDialogParts.field("Accent color", accentPicker(), color: theme.fgMuted),
            AgentDialogParts.note(others.isEmpty ? "Optional dot beside the provider's logo, to tell accounts apart."
                                                 : "A dot beside the logo, so you can tell this account from the others at a glance.",
                                  color: theme.fgMuted),
        ]
    }

    private func accentPicker() -> NSView {
        swatches = [:]
        let none = swatch(nil)
        let row = AgentDialogParts.row([none] + AgentProviderConfig.accentColors.map { swatch($0) }, spacing: 8)
        return AgentDialogParts.row([row, AgentDialogParts.spacer()])
    }

    private func swatch(_ hex: String?) -> NSButton {
        let button = NSButton(title: "", target: self, action: #selector(accentPicked(_:)))
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 11
        button.identifier = NSUserInterfaceItemIdentifier(hex ?? "")
        button.setAccessibilityLabel(hex.map { "Accent \($0)" } ?? "No accent color")
        button.toolTip = hex == nil ? "None" : nil
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([button.widthAnchor.constraint(equalToConstant: 22), button.heightAnchor.constraint(equalToConstant: 22)])
        swatches[hex ?? ""] = button
        styleSwatch(button, hex: hex)
        return button
    }

    private func styleSwatch(_ button: NSButton, hex: String?) {
        let selected = hex == draft.accentColor
        button.layer?.backgroundColor = hex.flatMap(RGBColor.init(hex:))?.nsColor.cgColor ?? theme.rowFill.cgColor
        button.layer?.borderWidth = selected ? 2 : 1
        button.layer?.borderColor = (selected ? theme.fg : theme.rowBorder).cgColor
        button.setAccessibilityValue(selected ? "selected" : nil)
    }

    @objc private func accentPicked(_ sender: NSButton) {
        let raw = sender.identifier?.rawValue ?? ""
        chooseAccent(raw.isEmpty ? nil : raw)
    }

    func chooseAccent(_ hex: String?) {
        draft.accentColor = hex
        for (key, button) in swatches { styleSwatch(button, hex: key.isEmpty ? nil : key) }
    }

    // MARK: Config

    private func configStep() -> [NSView] {
        let spec = draft.kind.spec
        var views: [NSView] = []
        if spec.executable != nil { views.append(statusLabel) }
        if !spec.apiKeyVariables.isEmpty { views += signIn(spec) }
        if let variable = spec.homeVariable {
            let home = AgentInsetTextField(value: draft.home, placeholder: spec.defaultHome ?? "", label: "\(variable) folder", monospaced: true)
            home.onChange = edit { $0.home = $1 }
            views += [AgentDialogParts.field("\(variable) folder", home, color: theme.fgMuted),
                      AgentDialogParts.note(draft.kind == .codex
                        ? "The shared Codex folder, with its settings and conversations. Empty uses \(spec.defaultHome ?? "Codex's own")."
                        : "Where it keeps its sign-in, settings and conversations. Empty uses \(spec.defaultHome ?? "its default"); "
                          + "a folder of its own signs in to another account.", color: theme.fgMuted)]
        }
        if draft.kind == .codex {
            let shadow = AgentInsetTextField(value: draft.shadowHome, placeholder: "e.g. ~/.codex-agentkit/personal", label: "Account folder", monospaced: true)
            shadow.onChange = edit { $0.shadowHome = $1 }
            views += [AgentDialogParts.field("Account folder", shadow, color: theme.fgMuted),
                      AgentDialogParts.note("Keeps this account's sign-in apart while sharing conversations, skills and settings "
                                            + "with the Codex folder. Empty signs in to the Codex folder itself.", color: theme.fgMuted)]
        }
        views.append(warningLabel)
        let executable = AgentInsetTextField(value: draft.executable, placeholder: spec.executable ?? "e.g. qwen", label: "Executable", monospaced: true)
        executable.onChange = edit { $0.executable = $1 }
        executableField = executable
        views += [AgentDialogParts.field("Executable", executable, color: theme.fgMuted), executableNote]
        let arguments = AgentInsetTextField(value: draft.arguments, placeholder: spec.argumentsExample ?? "", label: "Launch arguments", monospaced: true)
        arguments.onChange = { [weak self] in self?.draft.arguments = $0 }
        views += [AgentDialogParts.field("Launch arguments", arguments, color: theme.fgMuted),
                  AgentDialogParts.note(AgentProviderSummary.arguments(draft.kind), color: theme.fgMuted)]
        return views
    }

    /// Applies a field's edit, then checks the form again.
    private func edit(_ change: @escaping (inout AgentProviderDraft, String) -> Void) -> (String) -> Void {
        { [weak self] text in
            guard let self else { return }
            change(&draft, text)
            checkDraft()
        }
    }

    private func signIn(_ spec: AgentProviderSpec) -> [NSView] {
        let account = spec.signInCommand.map { "Account (\($0))" } ?? "Account"
        let method = PopUp(items: [PopUp.Item(id: "account", title: account), PopUp.Item(id: "key", title: "API key")],
                           selected: draft.useAPIKey ? "key" : "account", label: "Sign-in method")
        method.onChange = { [weak self] id in self?.useAPIKey(id == "key") }
        let perMac = spec.homeVariable == nil
            ? " \(draft.kind.name) keeps one account sign-in per Mac, so another account needs an API key." : ""
        var views: [NSView] = [AgentDialogParts.field("Sign-in method", AgentDialogParts.row([method, AgentDialogParts.spacer()]), color: theme.fgMuted),
                               AgentDialogParts.note("An account uses its subscription; an API key bills usage to the key.\(perMac)", color: theme.fgMuted)]
        guard draft.useAPIKey else { return views }
        if spec.apiKeyVariables.count > 1 {
            let variable = PopUp(items: spec.apiKeyVariables.map { PopUp.Item(id: $0, title: $0) }, selected: draft.apiKeyVariable, label: "Key variable")
            variable.onChange = { [weak self] in self?.draft.apiKeyVariable = $0 }
            views.append(AgentDialogParts.field("Variable", AgentDialogParts.row([variable, AgentDialogParts.spacer()]), color: theme.fgMuted))
        }
        let key = AgentInsetSecureField(placeholder: draft.apiKeyVariable, label: "API key")
        key.stringValue = draft.apiKey
        let changeKey = edit { $0.apiKey = $1 }
        key.onChange = { [weak key] in changeKey(key?.stringValue ?? "") }
        views += [AgentDialogParts.field("API key", key, color: theme.fgMuted),
                  AgentDialogParts.note("Saved as \(draft.apiKeyVariable) under the provider's variables, in plain text on \(place).", color: theme.fgMuted)]
        return views
    }

    func useAPIKey(_ on: Bool) {
        draft.useAPIKey = on
        show(.config)
    }

    // MARK: Findings

    /// Updates the lines that follow what the backend found for the form.
    private func refreshFindings() {
        let status = draft.status(health: draftHealth, checking: draftProbe != nil)
        statusLabel.stringValue = status.text
        statusLabel.textColor = status.problem ? theme.warning : theme.fgMuted
        statusLabel.isHidden = status.text.isEmpty
        let warning = draft.warning(health: draftHealth, state: state)
        warningLabel.stringValue = warning ?? ""
        warningLabel.isHidden = warning == nil
        executableNote.stringValue = executableDescription()
        fitContent()
    }

    private func executableDescription() -> String {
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

/// One kind of agent in the dialog's first step: its logo, name and what was found of it.
@MainActor
final class AgentProviderTile: NSControl {
    let kind: AgentChatProvider
    var onPick: ((AgentChatProvider) -> Void)?
    var isSelected = false { didSet { restyle() } }
    var detail: String {
        get { detailLabel.stringValue }
        set {
            detailLabel.stringValue = newValue
            detailLabel.toolTip = newValue
            setAccessibilityValue(isSelected ? "selected" : newValue)
        }
    }

    private let theme: AgentTheme
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField

    init(kind: AgentChatProvider, title: String, image: NSImage?, theme: AgentTheme) {
        self.kind = kind
        self.theme = theme
        titleLabel = makeLabel(title, font: AppFont.body)
        detailLabel = makeLabel("", font: AppFont.footnote, color: theme.fgMuted)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        let logo = NSImageView()
        logo.image = image
        logo.imageScaling = .scaleProportionallyUpOrDown
        for label in [titleLabel, detailLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let text = NSStackView(views: [titleLabel, detailLabel])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [logo, text])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        row.pinEdges(to: self)
        logo.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            logo.widthAnchor.constraint(equalToConstant: 20), logo.heightAnchor.constraint(equalToConstant: 20),
            heightAnchor.constraint(equalToConstant: 48),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(kind.name)
        restyle()
    }

    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) { onPick?(kind) }
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " " { onPick?(kind) } else { super.keyDown(with: event) }
    }
    override func accessibilityPerformPress() -> Bool {
        onPick?(kind)
        return true
    }

    private func restyle() {
        layer?.backgroundColor = (isSelected ? theme.accentSoft : theme.rowFill).cgColor
        layer?.borderColor = (isSelected ? theme.accent : theme.rowBorder).cgColor
        titleLabel.textColor = theme.fg
        setAccessibilityValue(isSelected ? "selected" : detailLabel.stringValue)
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
            guard let self, self.add(config) else { return }
            added?(config)
        }
        sheet.present(on: window)
    }
}
