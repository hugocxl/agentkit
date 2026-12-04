import AgentCore
import AppKit

/// Recovering from a typed failure, stopping one background task, and telling the backend
/// when the person has seen the conversation.
extension AgentPaneController {
    // MARK: Failures

    /// The typed failure of the conversation's last turn, while nothing has run since:
    /// the turn's own, else, for a runtime that failed before a turn began, its notice's.
    /// Nil for transcripts that predate typed failures, which show as they always did.
    var latestFailure: AgentTurnFailure? {
        guard let snapshot, snapshot.status == .idle || snapshot.status == .failed, !hasActiveQueue else { return nil }
        if let turn = snapshot.turns?.last {
            guard turn.completedAt != nil, turn.outcome == .failed else { return nil }
            return turn.failure
        }
        guard snapshot.status == .failed else { return nil }
        return snapshot.items.last { $0.kind == .notice }?.failure
    }

    /// Which failure `dismissedFailure` names: its turn, else, before any turn, its notice.
    private var failureKey: String? {
        snapshot?.turns?.last?.userItemID ?? snapshot?.items.last { $0.kind == .notice }?.id
    }

    /// Whether the person closed the banner for the current failure.
    var failureBannerClosed: Bool {
        usageLimit == nil && latestFailure != nil && failureKey != nil && failureKey == dismissedFailure
    }

    /// The banner above the composer for a typed failure. The transcript's card keeps the
    /// permanent record, with the sentence and details; the banner exists only to offer
    /// the action the person can take, under the card's own headline, and is gone once
    /// that is taken, closed, or a later turn succeeds. Nil when there is nothing to offer.
    var failureBanner: String? {
        guard usageLimit == nil, let failure = latestFailure, !failureBannerClosed, failureAction != nil || retryableTurnItem != nil else { return nil }
        return AgentFailurePresentation.title(failure.kind)
    }

    /// Closes the banner for the current failure; the transcript still shows it.
    func dismissFailureBanner() {
        dismissedFailure = failureKey
        updateControls()
    }

    /// The recovery the notice offers for `latestFailure`, when the pane can perform it.
    /// Retry is the notice's own button and isn't repeated here.
    var failureAction: AgentFailurePresentation.Action? {
        guard errorMessage == nil, notice == nil, !failureBannerClosed, let failure = latestFailure,
              let action = AgentFailurePresentation.action(failure.recovery) else { return nil }
        switch action {
        case .retry:
            return nil
        case .signIn:
            return openAgentSettings != nil || (openTerminal != nil && signInCommand != nil) ? action : nil
        case .compactAndRetry:
            return retryableTurnItem != nil && composerCoordinator.providerCommands.contains("compact") ? action : nil
        case .chooseModel:
            return capabilities.contains(.modelSelection) ? action : nil
        case .installCLI:
            return openAgentSettings != nil || (openBrowser != nil && documentationURL != nil) ? action : nil
        }
    }

    /// The conversation's configured provider, such as `claude-work`.
    private var failedProviderKey: String { snapshot.map(Self.providerKey) ?? selection.providerKey }

    /// The command line that signs the conversation's provider in.
    private var signInCommand: String? {
        providerHealth[failedProviderKey]?.signInCommand ?? (snapshot?.provider ?? selection.provider).spec.signInCommand
    }

    /// Where the conversation's provider documents installing it.
    private var documentationURL: URL? {
        (snapshot?.provider ?? selection.provider).spec.documentationURL.flatMap(URL.init(string:))
    }

    /// Performs the notice's recovery for the latest failure.
    func performRecovery() {
        guard !disposed, let action = failureAction else { return }
        switch action {
        case .signIn:
            if let openAgentSettings { openAgentSettings(failedProviderKey) }
            else if let signInCommand { openTerminal?(signInCommand) }
        case .retry:
            retryLastTurn()
        case .compactAndRetry:
            compactAndRetry()
        case .chooseModel:
            performComposerAction("model")
        case .installCLI:
            if let openAgentSettings { openAgentSettings(failedProviderKey) }
            else if let documentationURL {
                do { try openBrowser?(documentationURL) } catch { showError(error) }
            }
        }
    }

    /// Compacts the conversation with the provider's `/compact`, then, once that turn ends
    /// well, sends the failed prompt again as Retry would.
    func compactAndRetry() {
        guard let item = retryableTurnItem else { return }
        retryAfterCompact = item.id
        compactConversation()
        if commandTask == nil { retryAfterCompact = nil }
        updateControls()
    }

    /// Sends the prompt `compactAndRetry` holds once the compaction it started has ended:
    /// again after it completed, not at all after it failed or was stopped.
    func resumeRetryAfterCompact(_ result: AgentChatSnapshot) {
        guard let id = retryAfterCompact, result.status == .idle || result.status == .failed,
              let last = result.turns?.last, last.userItemID != id, last.completedAt != nil else { return }
        retryAfterCompact = nil
        guard last.outcome == .completed, let item = result.items.first(where: { $0.id == id }) else { return }
        // After the request that delivered this snapshot has finished.
        Task { @MainActor [weak self] in self?.resend(item) }
    }

    /// The usage limit's notice: when it resets, how long until then, and a scheduled retry.
    func usageLimitStatus(_ limit: AgentTurnRateLimit, now: Date = Date()) -> String {
        var text = "Usage limit reached"
        if let resets = limit.resetsAt {
            text += " · Resets at " + Self.moment(resets)
            if let countdown = AgentFailurePresentation.countdown(to: resets, now: now) { text += ", " + countdown }
        } else {
            text += " · Reset time unknown"
        }
        if let retryAt = limit.retryAt { text += " · Sends again at " + Self.moment(retryAt) }
        return text
    }

    /// Keeps a usage limit's countdown current while the person can see it: one wake-up at
    /// the moment its text next changes, such as the next minute boundary or the reset
    /// itself, and none while the notice shows something else or the pane is out of sight.
    /// Coming back into view redraws it and schedules the next.
    func updateResetCountdown(now: Date = Date()) {
        let next = countdownVisible ? usageLimit?.resetsAt.flatMap { AgentFailurePresentation.nextCountdownChange(to: $0, now: now) } : nil
        guard next != resetTickerFires else { return }
        resetTicker?.cancel()
        resetTicker = nil
        resetTickerFires = next
        guard let next else { return }
        resetTicker = Task { @MainActor [weak self] in
            // A moment past the change, so the text read then is the new one.
            try? await Task.sleep(for: .seconds(max(0, next.timeIntervalSinceNow) + 0.05))
            guard let self, !Task.isCancelled, !self.disposed else { return }
            self.resetTicker = nil
            self.resetTickerFires = nil
            self.updateControls()
        }
    }

    /// Whether the usage limit's countdown is what the notice shows, in a window on screen.
    private var countdownVisible: Bool {
        guard errorMessage == nil, notice == nil, !disposed else { return false }
        if let isVisibleToPerson { return isVisibleToPerson() }
        guard let window = surface.window, window.isVisible, window.occlusionState.contains(.visible) else { return false }
        return !surface.isHiddenOrHasHiddenAncestor
    }

    // MARK: Background tasks

    /// Whether the conversation's provider can stop one background task: Claude, through a
    /// backend that answers `stopTask`. Others stop only with the whole response.
    var canStopTasks: Bool {
        !disposed && created && !needsAuthoritativeSnapshot && conversationRequest != nil
            && !stopTaskUnsupported && snapshot?.provider == .claude && snapshot?.status != .closed
    }

    /// Stops one running agent or background task; the snapshot then marks it
    /// `stopRequested` until the provider reports it ended.
    func stopBackgroundTask(_ agent: AgentSubagent) {
        guard canStopTasks, let conversationRequest else { surface.subagents.stopFailed(agent.id); return }
        let generation = connectionGeneration, session = session
        Task { @MainActor [weak self] in
            do {
                let reply = try await conversationRequest(.stopTask(session: session, task: agent.id))
                guard let self, !self.disposed, generation == self.connectionGeneration else { return }
                if case .snapshot(let result) = reply { self.accept(result, generation: generation) }
            } catch {
                guard let self, !self.disposed, generation == self.connectionGeneration else { return }
                self.surface.subagents.stopFailed(agent.id)
                if agentErrorCode(error) == .unsupported {
                    self.stopTaskUnsupported = true
                    self.showNotice("This agent can't stop one background task. Stop the response instead.", kind: .warning)
                } else {
                    self.showError(error)
                }
                self.updateControls()
            }
        }
    }

    // MARK: Attention

    /// Whether the person can see the conversation's latest work now: the pane is in a
    /// visible, unobscured window of the active app that is key or main, nothing hides it,
    /// and its transcript shows the end, where a finished or failed turn ends. A reader
    /// scrolled up through earlier messages hasn't seen how the turn ended.
    var conversationIsSeen: Bool {
        if let isVisibleToPerson { return isVisibleToPerson() }
        guard let window = surface.window, window.isVisible, window.occlusionState.contains(.visible),
              window.isKeyWindow || window.isMainWindow, NSApp.isActive,
              !surface.isHiddenOrHasHiddenAncestor, surface.bounds.width > 0, surface.bounds.height > 0 else { return false }
        return surface.showsEnd
    }

    /// Tells the backend the person saw the conversation, ending a finished or failed
    /// turn's `AgentChatSnapshot.attention`, once per revision and only while it shows.
    /// Requests and questions keep theirs until answered.
    func markSeenIfVisible() {
        guard !disposed, created, !needsAuthoritativeSnapshot, !markSeenUnsupported, markSeenTask == nil,
              let snapshot, let attention = snapshot.attention, !attention.waitsForAnswer,
              markedSeenRevision.map({ $0 < snapshot.revision }) ?? true,
              let conversationRequest, conversationIsSeen else { return }
        let revision = snapshot.revision, generation = connectionGeneration, session = session
        markedSeenRevision = revision
        markSeenTask = Task { @MainActor [weak self] in
            do {
                let reply = try await conversationRequest(.markSeen(session: session, revision: revision))
                guard let self, !self.disposed, generation == self.connectionGeneration else { return }
                self.markSeenTask = nil
                if case .snapshot(let result) = reply { self.accept(result, generation: generation) }
            } catch {
                guard let self, !self.disposed else { return }
                self.markSeenTask = nil
                // An older backend keeps no attention to end; a failure tries again on the next change.
                if agentErrorCode(error) == .unsupported { self.markSeenUnsupported = true } else { self.markedSeenRevision = nil }
            }
        }
    }

    /// Marks the conversation seen when its window becomes key or main, the app becomes
    /// active, or the window comes on screen.
    func observeVisibility() {
        guard visibilityObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let windowNotifications: [Notification.Name] = [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification,
                                                         NSWindow.didChangeOcclusionStateNotification]
        for name in windowNotifications {
            visibilityObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let window = note.object as? NSWindow, window === self.surface.window else { return }
                    self.markSeenIfVisible()
                    self.updateResetCountdown()
                }
            })
        }
        visibilityObservers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.markSeenIfVisible() }
        })
        surface.onScroll = { [weak self] in self?.markSeenIfVisible() }
    }

    func stopObservingVisibility() {
        for observer in visibilityObservers { NotificationCenter.default.removeObserver(observer) }
        visibilityObservers.removeAll()
        surface.onScroll = nil
        markSeenTask?.cancel()
        markSeenTask = nil
        resetTicker?.cancel()
        resetTicker = nil
        resetTickerFires = nil
    }
}
