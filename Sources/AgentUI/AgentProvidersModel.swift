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
    /// The sign-ins AgentKit started and waits to see finish, by provider ID.
    @Published public private(set) var signIns: [String: AgentSignInProgress] = [:]

    private var saving: Task<Void, Never>?
    private var pendingSaves = 0
    private var monitor: Task<Void, Never>?
    private var monitors = 0
    private var activation: NSObjectProtocol?
    private var lastRecheck = Date.distantPast
    private var modelLoads: [String: Task<Void, Never>] = [:]
    private var checking: Task<Void, Never>?
    private var signInWatchers: [String: AgentPathWatcher] = [:]
    /// Opens a sign-in in Terminal and returns the file its exit status is written to; tests replace it.
    var openTerminal: @MainActor (String) -> URL? = { AgentTerminalLauncher.open($0) }

    public init(_ management: AgentProviderManagement, runCommand: ((String) -> Void)? = nil) {
        self.management = management
        self.runCommand = runCommand
    }

    deinit {
        monitor?.cancel()
        checking?.cancel()
        saving?.cancel()
        modelLoads.values.forEach { $0.cancel() }
        signInWatchers.values.forEach { $0.cancel() }
        if let activation { NotificationCenter.default.removeObserver(activation) }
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

    /// Reads the providers now, then each time the backend says they changed, and checks the
    /// ones that need attention again whenever the app becomes active, as signing in and
    /// installing happen in Terminal or a browser. Nothing reads on a timer. Balance each
    /// call with `stopMonitoring()`.
    public func startMonitoring() {
        monitors += 1
        guard monitor == nil else { return }
        let changes = management.changes?()
        monitor = Task { [weak self] in
            await self?.reload()
            guard let changes else { return }
            for await _ in changes {
                guard let self, !Task.isCancelled else { return }
                await self.reload()
            }
        }
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil,
                                                            queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheck() }
        }
    }

    public func stopMonitoring() {
        monitors = max(0, monitors - 1)
        guard monitors == 0 else { return }
        monitor?.cancel()
        monitor = nil
        if let activation { NotificationCenter.default.removeObserver(activation) }
        activation = nil
    }

    /// The moment a sign-in or install made elsewhere may have finished, such as the app or
    /// the settings window becoming active again: reads the providers, and checks again the
    /// ones waiting for a sign-in or that can't start. At most once every few seconds, so
    /// switching windows back and forth doesn't run the CLIs each time.
    public func recheck() {
        guard state != nil, Date().timeIntervalSince(lastRecheck) > Self.recheckSpacing else { return }
        lastRecheck = Date()
        let ids = Set(signIns.keys).union(providers.filter { provider in
            provider.enabled && presentation(provider.id).map { $0.level == .blocked } == true
        }.map(\.id))
        Task { [weak self] in
            await self?.reload()
            guard !ids.isEmpty else { return }
            await self?.checkOnly(ids)
        }
    }

    static let recheckSpacing: TimeInterval = 5

    /// Checks the providers with these IDs, or every one when the backend can't check a few.
    private func checkOnly(_ ids: Set<String>) async {
        let next: AgentProvidersState?
        if let checkProviders = management.checkProviders {
            next = try? await checkProviders(ids)
        } else {
            next = try? await management.check()
        }
        guard let next else { return }
        if pendingSaves == 0 { apply(next) }
    }

    /// Checks every enabled provider's CLI, version and sign-in now.
    public func check() {
        guard !isChecking else { return }
        isChecking = true
        errors[.providers] = nil
        checking = Task { [weak self, management] in
            do {
                let next = try await management.check()
                guard !Task.isCancelled else { return }
                self?.isChecking = false
                self?.checking = nil
                if self?.pendingSaves == 0 { self?.apply(next) }
            } catch {
                guard !Task.isCancelled else { return }
                self?.isChecking = false
                self?.checking = nil
                self?.errors[.providers] = error.localizedDescription
            }
        }
    }

    /// Stops waiting for a check that takes too long; the last results stay.
    public func cancelCheck() {
        checking?.cancel()
        checking = nil
        isChecking = false
    }

    /// The provider's state with the one action that moves it on, as every row and page shows it.
    public func presentation(_ id: String) -> AgentProviderStatusPresentation? {
        guard let provider = provider(id) else { return nil }
        let status = AgentProviderSummary.presentation(provider, health: health(id), run: maintenance(id), checking: isChecking)
        guard let signIn = signIns[id], provider.enabled, health(id)?.installed != false else { return status }
        return signIn.presentation(provider)
    }

    /// Takes a status's action: signs in, installs, updates, checks again or turns the provider on.
    public func perform(_ action: AgentProviderStatusPresentation.Action, for id: String) {
        switch action {
        case .signIn: signIn(id)
        case .install: install(id)
        case .update: updateCLI(id)
        case .checkAgain: check()
        case .turnOn: update(id) { $0.enabled = true }
        }
    }

    /// Whether the provider can move by `offset` places in the list.
    public func canMoveProvider(_ id: String, by offset: Int) -> Bool {
        guard let index = providers.firstIndex(where: { $0.id == id }) else { return false }
        return providers.indices.contains(index + offset)
    }

    /// Moves a provider up or down the list: the order the model menu offers them, and the
    /// order a new conversation falls back through when the last one chosen can't run.
    public func moveProvider(_ id: String, by offset: Int) {
        guard canMoveProvider(id, by: offset) else { return }
        save { settings in
            guard let index = settings.providers.firstIndex(where: { $0.id == id }) else { return }
            settings.providers.swapAt(index, index + offset)
        }
    }

    /// Whether a variable holds a credential, which settings mask until revealed.
    public nonisolated static func isSecret(_ name: String) -> Bool {
        let upper = name.uppercased()
        return ["KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", "AUTH"].contains { upper.contains($0) }
    }

    /// Checks `config` as it would run, saved or not, changing nothing; nil when the
    /// backend can't, as the Add Provider form uses.
    public func probe(_ config: AgentProviderConfig) async -> AgentProviderHealth? {
        await management.probe?(config)
    }

    private func apply(_ next: AgentProvidersState) {
        let changed = state?.settings != next.settings
        // A backend that tells its changes tells open conversations too; one that doesn't
        // leaves settings to say a check found something new.
        let checked = management.changes == nil && state?.health != next.health
        if state != next { state = next }
        if changed || checked { NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil) }
        followSignIns()
    }

    // MARK: Saving

    /// Changes the providers, showing the change at once and saving it after any before it.
    /// Returns false, with the reason in `errors[field]`, when the result isn't valid.
    @discardableResult
    public func save(_ field: Field = .providers, _ change: (inout AgentProviderSettings) -> Void) -> Bool {
        guard var next = state else { return false }
        change(&next.settings)
        guard next.settings != state?.settings else { return true }
        do { try next.settings.validate(replacing: state?.settings ?? next.settings) } catch {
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
                if self.pendingSaves == 0 {
                    self.apply(saved)
                    // The change was announced as it showed, before the backend had it, so a
                    // conversation reading the providers then may have read the old ones.
                    NotificationCenter.default.post(name: .agentProviderSettingsDidChange, object: nil)
                }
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

    /// How old a provider's last check may be before reading the providers checks it again,
    /// in seconds; 0 checks only when asked. AgentKit's settings don't offer it, as sign-ins
    /// and installs are noticed as they happen; a host may.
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
            errors[.variables] = name.isEmpty ? "Enter the variable's name, such as HTTPS_PROXY."
                : "“\(name)” can't be a variable name. Use letters, digits and underscores, not starting with a digit."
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

    /// Runs the provider's sign-in where the person can type, then waits for it: the status
    /// says so until the provider's check finds it signed in, which a change in its sign-in
    /// folder, Terminal closing the sign-in, or the app becoming active again starts. False
    /// when it has no sign-in command.
    @discardableResult
    public func signIn(_ id: String) -> Bool {
        guard let command = signInCommand(id) else { return false }
        return signIn(id, command: command)
    }

    /// Runs `command` to sign `id` in and waits for it, as `signIn(_:)` does, for a provider
    /// not checked yet, such as one just added whose form's check found the command.
    @discardableResult
    func signIn(_ id: String, command: String) -> Bool {
        guard provider(id) != nil else { return false }
        signInWatchers.removeValue(forKey: id)?.cancel()
        let current = health(id).flatMap { $0.auth == .signedIn ? $0.email ?? $0.account ?? "" : nil }
        if let runCommand {
            runCommand(command)
            signIns[id] = AgentSignInProgress(place: "the terminal", replacing: current)
        } else {
            signIns[id] = AgentSignInProgress(place: "Terminal", replacing: current)
            if let exit = openTerminal(command) { watchExit(exit, of: id) }
        }
        return true
    }

    /// Stops waiting for a sign-in; whatever runs in the terminal goes on.
    public func cancelSignIn(_ id: String) {
        signInWatchers.removeValue(forKey: id)?.cancel()
        signIns[id] = nil
    }

    /// Follows the file Terminal writes the sign-in's exit status to once it ends.
    private func watchExit(_ url: URL, of id: String) {
        signInWatchers[id] = AgentPathWatcher(paths: [url.path], delay: .milliseconds(50)) { [weak self] _ in
            let status = (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            Task { @MainActor [weak self] in await self?.signInEnded(id, status: status) }
        }
    }

    /// The sign-in in Terminal ended: its provider is checked now, and if it still isn't
    /// signed in, the status says so instead of waiting on.
    func signInEnded(_ id: String, status: Int32?) async {
        signInWatchers.removeValue(forKey: id)?.cancel()
        guard signIns[id] != nil else { return }
        signIns[id]?.phase = .checking
        await checkOnly([id])
        guard signIns[id] != nil else { return }
        // Signed in again to the same account, as switching back does: that is done too.
        if health(id)?.auth == .signedIn { return cancelSignIn(id) }
        let name = provider(id)?.agentName ?? "The agent"
        signIns[id]?.phase = .unfinished(status == 0 || status == nil
            ? "The sign-in in Terminal ended, but \(name) still isn't signed in. Sign in again to retry."
            : "The sign-in in Terminal ended with an error. Its window says why; sign in again to retry.")
    }

    /// Ends the waits whose provider is now signed in, and says so.
    private func followSignIns() {
        for (id, signIn) in signIns {
            guard let health = health(id), health.installed, health.auth != .signedOut,
                  signIn.replacing == nil || (health.email ?? health.account ?? "") != signIn.replacing else { continue }
            cancelSignIn(id)
            guard let provider = provider(id) else { continue }
            let who = health.email.map { " as \($0)" } ?? ""
            NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                 userInfo: [.announcement: "\(provider.title) is signed in\(who).",
                                            .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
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

/// A sign-in AgentKit started and waits to see finish.
public struct AgentSignInProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Running where the person types, such as in Terminal or a browser it opened.
        case waiting
        /// The sign-in ended, and the provider is being checked.
        case checking
        /// The sign-in ended without the provider being signed in, with why.
        case unfinished(String)
    }

    public var phase = Phase.waiting
    /// Where it runs, as the status says it: "Terminal", or "the terminal" of the host.
    public var place: String
    /// Who was signed in when it started, as when switching accounts; nil when no one was.
    public var replacing: String?

    public init(phase: Phase = .waiting, place: String, replacing: String? = nil) {
        self.phase = phase
        self.place = place
        self.replacing = replacing
    }

    /// What the provider's status says while it lasts.
    public func presentation(_ provider: AgentProviderConfig) -> AgentProviderStatusPresentation {
        switch phase {
        case .waiting:
            return .init(level: .pending, title: "Waiting for sign-in…", detail: guidance(provider), isBusy: true)
        case .checking:
            return .init(level: .pending, title: "Checking sign-in…", detail: "", isBusy: true)
        case .unfinished(let reason):
            return .init(level: .blocked, title: "Needs sign-in", detail: reason, action: .signIn)
        }
    }

    /// What to do where the sign-in runs, as each CLI asks it.
    func guidance(_ provider: AgentProviderConfig) -> String {
        switch provider.kind {
        case .gemini, .antigravity:
            return "In \(place), choose to sign in with Google, then finish in your browser. This updates by itself."
        case .openCode:
            return "In \(place), choose a model provider and enter its key. This updates by itself."
        default:
            return "Finish in \(place) or the browser page it opens. This updates by itself."
        }
    }
}

/// Runs a command in Terminal, for hosts without a terminal of their own.
enum AgentTerminalLauncher {
    /// Opens `command` in Terminal; returns the file its exit status is written to once it
    /// ends, so settings notice a sign-in closed without finishing.
    @MainActor
    @discardableResult
    static func open(_ command: String) -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentKit-\(UUID().uuidString)", isDirectory: true)
        let script = folder.appendingPathComponent("Sign In.command")
        let exit = folder.appendingPathComponent("exit-status")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let quoted = "'" + exit.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            try "#!/bin/zsh -l\n\(command)\nprint -r -- $? > \(quoted)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
            return exit
        } catch {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(command, forType: .string)
            let alert = NSAlert()
            alert.messageText = "Run this in Terminal to sign in"
            alert.informativeText = "\(command)\n\nThe command was copied."
            alert.runModal()
            return nil
        }
    }
}
