import AgentCore
import AppKit

/// The waits a conversation shows above its composer while they last: providers being set
/// up after the agent settings changed, the conversation's first read, and the agent's
/// process starting. A wait shows only once it has lasted `revealDelay`, so a fast one never
/// flickers; once shown it stays at least `minimumShown`, so it never flashes; past
/// `slowAfter` it says so honestly. Each moment is one scheduled wake-up, never a poll.
@MainActor
final class AgentPaneProgress {
    /// What setting up providers waits for.
    enum ProviderSetup: Equatable {
        /// Reading the providers again.
        case providers
        /// Listing the models of the providers with these IDs, the first named by `title`.
        case models(ids: Set<String>, title: String)
    }

    /// How long a wait lasts before it shows.
    var revealDelay: TimeInterval = 0.3
    /// How long a wait stays once it shows.
    var minimumShown: TimeInterval = 0.5
    /// How long a wait lasts before it says it is taking longer than usual.
    var slowAfter: TimeInterval = 10
    /// The time waits are measured with; tests move it instead of waiting.
    var clock: () -> Date = Date.init

    private(set) var providerSetup: ProviderSetup?
    private var setupStartedAt: Date?
    private(set) var setupShownAt: Date?
    /// The setup ended while shown too briefly; it clears at this time.
    private var setupEnding = false
    /// When the last setup that ended before it showed began. The settings announce a change
    /// as it shows and again once saved; a setup ended by the first, stale read and begun
    /// again by the second counts from the first, so its wait shows in time.
    private var unshownStart: Date?
    /// When the pane was made, for its first read.
    let openedAt: Date
    private var wakeUps: [Task<Void, Never>] = []

    init(now: Date = Date()) { openedAt = now }

    /// Wakes `body` after `delay`, unless the pane closed.
    func schedule(after delay: TimeInterval, _ body: @escaping @MainActor () -> Void) {
        wakeUps.removeAll { $0.isCancelled }
        wakeUps.append(Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(max(0, delay) * 1000)))
            guard !Task.isCancelled else { return }
            body()
        })
    }

    func cancel() {
        for task in wakeUps { task.cancel() }
        wakeUps = []
    }

    // MARK: Provider setup

    /// Whether providers are being set up, shown or not yet.
    var settingUpProviders: Bool { providerSetup != nil && !setupEnding }

    /// Starts, or restarts, setting up providers.
    func beginProviderSetup() -> Bool {
        let fresh = providerSetup == nil || setupEnding
        providerSetup = .providers
        setupEnding = false
        if fresh {
            let now = clock()
            setupStartedAt = unshownStart.flatMap { now.timeIntervalSince($0) < revealDelay ? $0 : nil } ?? now
            setupShownAt = nil
        }
        return fresh
    }

    /// How long until the setup under way has lasted `revealDelay`.
    var setupRevealsIn: TimeInterval {
        guard let started = setupStartedAt else { return revealDelay }
        return max(0, revealDelay - clock().timeIntervalSince(started))
    }

    func advanceProviderSetup(_ phase: ProviderSetup) {
        guard providerSetup != nil, !setupEnding else { return }
        providerSetup = phase
    }

    /// Ends setting up; returns how long it must keep showing first, or nil when it ended now.
    func endProviderSetup() -> TimeInterval? {
        guard providerSetup != nil, !setupEnding else { return nil }
        if let shown = setupShownAt {
            let left = minimumShown - clock().timeIntervalSince(shown)
            if left > 0 { setupEnding = true; return left }
        } else {
            unshownStart = setupStartedAt
        }
        clearProviderSetup()
        return nil
    }

    func clearProviderSetup() {
        providerSetup = nil
        setupStartedAt = nil
        setupShownAt = nil
        setupEnding = false
    }

    /// Shows the setup if it is still under way after `revealDelay`; true when it began showing.
    func revealProviderSetup() -> Bool {
        guard providerSetup != nil, setupShownAt == nil, let started = setupStartedAt,
              clock().timeIntervalSince(started) >= revealDelay - 0.001 else { return false }
        setupShownAt = clock()
        return true
    }

    var providerSetupShown: Bool { setupShownAt != nil }

    /// Whether the setup has lasted longer than usual.
    var providerSetupIsSlow: Bool {
        guard let started = setupStartedAt else { return false }
        return clock().timeIntervalSince(started) >= slowAfter - 0.001
    }

    /// What the conversation says while setting up shows; nil while it doesn't.
    var providerSetupStatus: String? {
        guard setupShownAt != nil, let setup = providerSetup else { return nil }
        switch setup {
        case .providers:
            return providerSetupIsSlow ? "Still reading your providers…" : "Setting up providers…"
        case .models(_, let title):
            return providerSetupIsSlow
                ? "Still setting up \(title). It is slow to list its models; you can send now and it uses its default model."
                : "Setting up \(title)…"
        }
    }

    // MARK: Opening and starting

    /// Whether the conversation's first read has taken long enough to say so.
    var openingIsShown: Bool { clock().timeIntervalSince(openedAt) >= revealDelay - 0.001 }

    /// What the conversation says while the agent's process starts, by how long it has
    /// taken since `since`; nil while too short to show.
    func startingStatus(provider: String, since: Date?) -> String? {
        let elapsed = since.map { clock().timeIntervalSince($0) } ?? revealDelay
        guard elapsed >= revealDelay - 0.001 else { return nil }
        return elapsed >= slowAfter - 0.001
            ? "Still starting \(provider). Its MCP servers can take a while to connect; Stop cancels."
            : "Starting \(provider)…"
    }
}

extension AgentPaneController {
    /// The configured provider the next message goes to, by name, such as “Claude Code”.
    var selectedProviderTitle: String { providerTitle(selection.providerKey, kind: selection.provider) }

    /// Speaks a change of state once, as transitions are, without moving the focus.
    func announceProgress(_ text: String, key: String) {
        guard surface.window != nil, !surface.isHiddenOrHasHiddenAncestor else { return }
        let announcement = AgentTransitionAnnouncements.Announcement(key: key, text: text, urgent: false)
        if let announceTransition { announceTransition(announcement) }
        else { AgentTransitionAnnouncements.post(announcement, from: surface) }
    }

    // MARK: Provider setup

    /// The agent settings changed: the conversation says it is setting providers up until
    /// it has read them again and listed the new ones' models, then shows them ready.
    func beginProviderSetup() {
        guard progress.beginProviderSetup() else { return }
        progress.schedule(after: progress.setupRevealsIn) { [weak self] in
            guard let self, !self.disposed, self.progress.revealProviderSetup() else { return }
            self.updateControls()
            if let status = self.progress.providerSetupStatus {
                self.announceProgress(status.trimmingCharacters(in: CharacterSet(charactersIn: "…")), key: "setup")
            }
        }
        progress.schedule(after: progress.slowAfter) { [weak self] in
            guard let self, !self.disposed, self.progress.providerSetupShown else { return }
            self.updateControls()
        }
    }

    /// The providers were read: setting up goes on while a provider the menu offers has no
    /// models listed yet, and ends at once when none can run, as the empty conversation then
    /// says why.
    func providersReadDuringSetup(pending: [AgentProviderConfig], gap: Bool) {
        guard progress.settingUpProviders else { return }
        guard !gap, !pending.isEmpty else { return endProviderSetup() }
        let selected = pending.first { $0.id == selection.providerKey } ?? pending[0]
        progress.advanceProviderSetup(.models(ids: Set(pending.map(\.id)), title: selected.title))
        updateControls()
    }

    /// A provider's models were listed, or couldn't be: setting up ends once every new
    /// provider has answered. One that couldn't list models says so, as the person would
    /// otherwise only find out in the menu.
    func modelsArrivedDuringSetup(_ provider: AgentProviderConfig, failed: Bool) {
        guard case .models(var ids, let title)? = progress.providerSetup, progress.settingUpProviders,
              ids.remove(provider.id) != nil else { return }
        if failed, provider.id == selection.providerKey {
            showNotice("Couldn't list \(provider.title)'s models. Messages use its default model; check it in Agent Settings.", kind: .warning)
        }
        if ids.isEmpty { endProviderSetup() }
        else { progress.advanceProviderSetup(.models(ids: ids, title: title)) }
    }

    /// Ends setting up, after it has shown long enough not to flash.
    func endProviderSetup() {
        let wasShown = progress.providerSetupShown
        if let left = progress.endProviderSetup() {
            progress.schedule(after: left) { [weak self] in
                guard let self, !self.disposed else { return }
                self.progress.clearProviderSetup()
                self.updateControls()
                self.announceProgress("\(self.selectedProviderTitle) is ready.", key: "setup")
            }
            return
        }
        updateControls()
        if wasShown { announceProgress("\(selectedProviderTitle) is ready.", key: "setup") }
    }

    // MARK: Status

    /// The wait the notice shows, if any: setting up providers, opening the conversation,
    /// or the agent's process starting.
    var progressStatus: String? {
        if let setup = progress.providerSetupStatus, !surface.providerGapShowsProgress { return setup }
        guard let snapshot else {
            return progress.openingIsShown ? "Opening the conversation…" : nil
        }
        if snapshot.activity?.kind == .starting, snapshot.status == .working {
            let config = providerTitle(Self.providerKey(snapshot), kind: snapshot.provider)
            return progress.startingStatus(provider: config, since: snapshot.turns?.last?.startedAt)
        }
        return nil
    }

    /// Wakes the notice when a wait it shows changes what it says: the reveal of the first
    /// read and of the agent starting, and the latter's escalation.
    func scheduleProgressWakeUps(for snapshot: AgentChatSnapshot?) {
        guard let snapshot, snapshot.activity?.kind == .starting, snapshot.status == .working,
              let started = snapshot.turns?.last?.startedAt else { return }
        let key = started.timeIntervalSinceReferenceDate
        guard scheduledStartingWakeUps != key else { return }
        scheduledStartingWakeUps = key
        let now = progress.clock()
        for moment in [progress.revealDelay, progress.slowAfter] {
            let delay = started.addingTimeInterval(moment).timeIntervalSince(now)
            guard delay > 0 else { continue }
            progress.schedule(after: delay) { [weak self] in
                guard let self, !self.disposed, self.snapshot?.activity?.kind == .starting else { return }
                self.updateControls()
            }
        }
    }
}
