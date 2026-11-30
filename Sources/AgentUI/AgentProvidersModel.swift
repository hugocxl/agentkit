import AgentCore
import AppKit
import Combine

/// Agent settings without their views: a backend's providers, their checks, installs and
/// models, and every change the settings make to them. AgentKit's own settings
/// (`AgentSettingsView` and `AgentSettingsWindowController`) are drawn from one, and a host
/// draws its own the same way: observe it, show `state`, and call its methods.
///
/// Changes show at once and are saved to the backend in order; a failed save shows the
/// backend's providers again with the reason in `errors`.
@MainActor
public final class AgentProvidersModel: ObservableObject {
    /// Where an error belongs on a provider's page, or `.providers` for the list.
    public enum Field: String, Hashable, Sendable, CaseIterable {
        case providers, name, accentColor, executable, home, shadowHome, arguments, autoCompact, variables, models, customModel, version
    }

    public let management: AgentProviderManagement
    /// Runs a provider's sign-in command where the person can type, such as the host's
    /// terminal. Without it, AgentKit opens Terminal.
    public var runCommand: ((String) -> Void)?
    /// The providers and their checks; nil until the backend first answers.
    @Published public private(set) var state: AgentProvidersState?
    /// Each provider's models, by provider ID, arranged as the model menu offers them,
    /// hidden ones included.
    @Published public private(set) var models: [String: [AgentModelDescriptor]] = [:]
    /// Providers whose models couldn't be listed.
    @Published public private(set) var modelsUnavailable: Set<String> = []
    /// Whether a check of every provider runs now.
    @Published public private(set) var isChecking = false
    /// Why the last change to a field failed, until it is changed again.
    @Published public private(set) var errors: [Field: String] = [:]

    private var saving: Task<Void, Never>?
    private var pendingSaves = 0
    private var monitor: Task<Void, Never>?
    private var monitors = 0
    private var modelLoads: [String: Task<Void, Never>] = [:]

    public init(_ management: AgentProviderManagement, runCommand: ((String) -> Void)? = nil) {
        self.management = management
        self.runCommand = runCommand
    }

    deinit {
        monitor?.cancel()
        saving?.cancel()
        modelLoads.values.forEach { $0.cancel() }
    }

    // MARK: Reading

    public var providers: [AgentProviderConfig] { state?.settings.providers ?? [] }
    public func provider(_ id: String) -> AgentProviderConfig? { state?.settings.provider(id) }
    public func health(_ id: String) -> AgentProviderHealth? { state?.health(id) }
    public func maintenance(_ id: String) -> AgentProviderMaintenance? { state?.maintenance(id) }
    /// Where the providers run, as settings word it: the backend's computer, or "this Mac".
    public var place: String { management.computer ?? "this Mac" }
    /// Whether the backend lists models for the settings to arrange.
    public var canListModels: Bool { management.models != nil }

    /// Reads the backend's providers again.
    public func reload() async {
        do {
            let next = try await management.state()
            if pendingSaves == 0 { apply(next) }
            errors[.providers] = nil
        } catch {
            if state == nil { errors[.providers] = error.localizedDescription }
        }
    }

    /// Reads the providers now and again while something observes them: often while a
    /// check, install or update runs or a provider waits for its first check, else every
    /// 10 seconds. Balance each call with `stopMonitoring()`.
    public func startMonitoring() {
        monitors += 1
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            await self?.reload()
            while !Task.isCancelled {
                guard let busy = self?.isBusy else { return }
                try? await Task.sleep(for: .seconds(busy ? 1.5 : 10))
                guard !Task.isCancelled else { return }
                await self?.reload()
            }
        }
    }

    public func stopMonitoring() {
        monitors = max(0, monitors - 1)
        guard monitors == 0 else { return }
        monitor?.cancel()
        monitor = nil
    }

    private var isBusy: Bool {
        guard let state else { return true }
        return isChecking || state.maintenance.contains(where: \.isRunning)
            || state.settings.providers.contains { $0.enabled && state.health($0.id) == nil }
    }

    /// Checks every enabled provider's CLI, version and sign-in now.
    public func check() {
        guard !isChecking else { return }
        isChecking = true
        Task { [weak self, management] in
            do {
                let next = try await management.check()
                self?.isChecking = false
                if self?.pendingSaves == 0 { self?.apply(next) }
            } catch {
                self?.isChecking = false
                self?.errors[.providers] = error.localizedDescription
            }
        }
    }

    /// Checks `config` as it would run, saved or not, changing nothing; nil when the
    /// backend can't, as the Add Provider form uses.
    public func probe(_ config: AgentProviderConfig) async -> AgentProviderHealth? {
        await management.probe?(config)
    }

    private func apply(_ next: AgentProvidersState) {
        let changed = state?.settings != next.settings
        if state != next { state = next }
        if changed { NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil) }
    }

    // MARK: Saving

    /// Changes the providers, showing the change at once and saving it after any before it.
    /// Returns false, with the reason in `errors[field]`, when the result isn't valid.
    @discardableResult
    public func save(_ field: Field = .providers, _ change: (inout AgentProviderSettings) -> Void) -> Bool {
        guard var next = state else { return false }
        change(&next.settings)
        guard next.settings != state?.settings else { return true }
        do { try next.settings.validate() } catch {
            errors[field] = "That setting isn't valid. Check names, folders and numbers."
            return false
        }
        errors[field] = nil
        state = next
        NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil)
        let settings = next.settings
        let previous = saving
        pendingSaves += 1
        saving = Task { [weak self, management] in
            await previous?.value
            let result: Result<AgentProvidersState, Error>
            do { result = .success(try await management.write(settings)) } catch { result = .failure(error) }
            guard let self else { return }
            self.pendingSaves -= 1
            switch result {
            case .success(let saved):
                if self.pendingSaves == 0 { self.apply(saved) }
            case .failure(let error):
                self.errors[field] = error.localizedDescription
                if self.pendingSaves == 0 { await self.reload() }
            }
        }
        return true
    }

    /// Changes one provider.
    @discardableResult
    public func update(_ id: String, _ field: Field = .providers, _ change: (inout AgentProviderConfig) -> Void) -> Bool {
        save(field) { settings in
            guard let index = settings.providers.firstIndex(where: { $0.id == id }) else { return }
            change(&settings.providers[index])
        }
    }

    /// Adds a provider, as the Add Provider form makes one, and lists its models.
    @discardableResult
    public func add(_ config: AgentProviderConfig) -> Bool {
        guard provider(config.id) == nil else {
            errors[.providers] = "Another provider has the ID “\(config.id)”."
            return false
        }
        guard save(.providers, { $0.providers.append(config) }) else { return false }
        loadModels(config.id)
        return true
    }

    public func remove(_ id: String) {
        save { $0.providers.removeAll { $0.id == id } }
        models[id] = nil
        modelsUnavailable.remove(id)
    }

    /// How often each provider's version and sign-in are checked, in seconds; 0 checks only when asked.
    public func setHealthCheckInterval(_ seconds: Int) {
        save { $0.healthCheckInterval = seconds }
    }

    /// Saves typed launch arguments, or says why they can't be read.
    public func setArguments(_ text: String, for id: String) {
        do {
            let arguments = try AgentCommandLine.arguments(text)
            update(id, .arguments) { $0.arguments = arguments }
        } catch {
            errors[.arguments] = error.localizedDescription
        }
    }

    /// Saves Claude's auto-compact size from typed digits; empty uses Claude's own.
    public func setAutoCompact(_ text: String, for id: String) {
        let digits = text.filter { !$0.isWhitespace && $0 != "," && $0 != "_" && $0 != "." }
        guard !digits.isEmpty else {
            update(id, .autoCompact) { $0.autoCompactTokens = nil }
            return
        }
        guard let tokens = Int(digits), AgentProviderConfig.autoCompactRange.contains(tokens) else {
            errors[.autoCompact] = "Enter a number from 100,000 to 1,000,000."
            return
        }
        update(id, .autoCompact) { $0.autoCompactTokens = tokens }
    }

    /// Sets a variable for the CLI, replacing one of the same name. False, with the
    /// reason in `errors[.variables]`, when the name can't be a variable's.
    @discardableResult
    public func setVariable(_ name: String, value: String, for id: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard name.range(of: #"^[A-Za-z_][A-Za-z0-9_]*$"#, options: .regularExpression) != nil else {
            errors[.variables] = "A name has letters, digits and underscores, and doesn't start with a digit."
            return false
        }
        let entry = AgentProviderVariable(name: name, value: value)
        return update(id, .variables) { config in
            if let existing = config.environment.firstIndex(where: { $0.name == name }) {
                config.environment[existing] = entry
            } else {
                config.environment.append(entry)
            }
        }
    }

    public func setVariableValue(_ value: String, at index: Int, for id: String) {
        update(id, .variables) { config in
            guard config.environment.indices.contains(index) else { return }
            config.environment[index].value = value
        }
    }

    public func removeVariable(at index: Int, for id: String) {
        update(id, .variables) { config in
            guard config.environment.indices.contains(index) else { return }
            config.environment.remove(at: index)
        }
    }

    public func clearError(_ field: Field) { errors[field] = nil }
    /// Forgets the errors of a page that closed.
    public func clearErrors() { errors = errors.filter { $0.key == .providers } }

    // MARK: Install, update and sign in

    public func install(_ id: String) { maintain(id, .install) }
    public func updateCLI(_ id: String) { maintain(id, .update) }

    private func maintain(_ id: String, _ action: AgentProviderMaintenance.Action) {
        errors[.version] = nil
        Task { [weak self, management] in
            do {
                let next = try await management.maintain(id, action)
                if self?.pendingSaves == 0 { self?.apply(next) }
            } catch {
                self?.errors[.version] = error.localizedDescription
            }
        }
    }

    /// The command that signs `id` in, when its last check found one.
    public func signInCommand(_ id: String) -> String? { health(id)?.signInCommand }

    /// Runs the provider's sign-in where the person can type. False when it has none.
    @discardableResult
    public func signIn(_ id: String) -> Bool {
        guard let command = signInCommand(id) else { return false }
        if let runCommand { runCommand(command) } else { AgentTerminalLauncher.open(command) }
        return true
    }

    // MARK: Models

    /// Lists a provider's models; `refresh` asks the CLI again instead of using what it last said.
    public func loadModels(_ id: String, refresh: Bool = false) {
        guard let load = management.models, let config = provider(id) else { return }
        modelLoads[id]?.cancel()
        modelsUnavailable.remove(id)
        if refresh { models[id] = nil }
        modelLoads[id] = Task { [weak self] in
            do {
                let found = try await load(config, refresh)
                guard !Task.isCancelled else { return }
                self?.models[id] = found
                // Conversations read their model menus again once the CLI was asked anew.
                if refresh { NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil) }
            } catch {
                guard !Task.isCancelled else { return }
                if self?.models[id] == nil { self?.modelsUnavailable.insert(id) }
            }
            self?.modelLoads[id] = nil
        }
    }

    public func isFavorite(_ model: String, for id: String) -> Bool { provider(id)?.models.favorites.contains(model) == true }
    public func isShown(_ model: String, for id: String) -> Bool { provider(id)?.models.hidden.contains(model) != true }
    public func isCustom(_ model: String, for id: String) -> Bool { provider(id)?.models.custom.contains { $0.id == model } == true }

    public func setFavorite(_ favorite: Bool, model: String, for id: String) {
        arrange(id) { models in
            models.favorites.removeAll { $0 == model }
            if favorite { models.favorites.append(model) }
        }
    }

    /// Shows or hides a model in the model menu.
    public func setShown(_ shown: Bool, model: String, for id: String) {
        arrange(id) { models in
            models.hidden.removeAll { $0 == model }
            if !shown { models.hidden.append(model) }
        }
    }

    /// Whether a model can move by `offset` places: favorites stay above the rest, so a
    /// model moves only among its own group.
    public func canMove(_ model: String, by offset: Int, for id: String) -> Bool {
        let list = models[id] ?? []
        guard let index = list.firstIndex(where: { $0.id == model }), list.indices.contains(index + offset) else { return false }
        return isFavorite(list[index + offset].id, for: id) == isFavorite(model, for: id)
    }

    public func move(_ model: String, by offset: Int, for id: String) {
        guard canMove(model, by: offset, for: id), let list = models[id],
              let index = list.firstIndex(where: { $0.id == model }) else { return }
        var ids = list.map(\.id)
        ids.swapAt(index, index + offset)
        arrange(id) { $0.order = ids }
    }

    /// Adds a model the CLI accepts but doesn't list, by its ID. False, with the reason in
    /// `errors[.customModel]`, when it is empty or listed already.
    @discardableResult
    public func addCustomModel(_ modelID: String, for id: String) -> Bool {
        let modelID = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else { return false }
        guard models[id]?.contains(where: { $0.id == modelID }) != true else {
            errors[.customModel] = "\(modelID) is already listed."
            return false
        }
        errors[.customModel] = nil
        arrange(id) { $0.custom.append(AgentCustomModel(id: modelID)) }
        return true
    }

    public func removeCustomModel(_ modelID: String, for id: String) {
        arrange(id) { models in
            models.custom.removeAll { $0.id == modelID }
            models.favorites.removeAll { $0 == modelID }
            models.hidden.removeAll { $0 == modelID }
            models.order.removeAll { $0 == modelID }
        }
    }

    /// Saves model preferences and shows the list in its new order at once.
    private func arrange(_ id: String, _ change: (inout AgentProviderModels) -> Void) {
        guard let before = provider(id)?.models else { return }
        var after = before
        change(&after)
        guard update(id, .models, { $0.models = after }) else { return }
        guard let list = models[id] else { return }
        let dropped = Set(before.custom.map(\.id)).subtracting(after.custom.map(\.id))
        models[id] = after.arrange(list.filter { !dropped.contains($0.id) })
    }
}

/// Runs a command in Terminal, for hosts without a terminal of their own.
enum AgentTerminalLauncher {
    @MainActor
    static func open(_ command: String) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentKit-\(UUID().uuidString)", isDirectory: true)
        let script = folder.appendingPathComponent("Sign In.command")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "#!/bin/zsh -l\n\(command)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            let alert = NSAlert()
            alert.messageText = "Run this in Terminal to sign in"
            alert.informativeText = "\(command)\n\nThe command was copied."
            alert.runModal()
        }
    }
}
