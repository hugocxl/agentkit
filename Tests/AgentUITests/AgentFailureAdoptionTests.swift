import AgentCore
import AppKit
import XCTest
@testable import AgentUI

/// Scoped grants, typed failures and their recoveries, stopping one background task, and
/// attention, as the pane presents them.
@MainActor
final class AgentFailureAdoptionTests: XCTestCase {
    @MainActor
    private final class Backend {
        let session = SessionId()
        let project = ProjectId()
        var requests: [AgentChatRequest] = []
        var submissions: [AgentPrompt] = []
        var conversation: [AgentConversationRequest] = []
        var stopReply: Error?
        lazy var snapshot = AgentChatSnapshot(session: session, project: project, provider: .claude, status: .idle, revision: 2)

        func request(_ request: AgentChatRequest) async throws -> AgentChatSnapshot {
            requests.append(request)
            if case .submit(_, let prompt) = request {
                submissions.append(prompt)
                snapshot.status = .working
                snapshot.revision += 1
            }
            return snapshot
        }

        func controller() -> AgentPaneController {
            let pane = AgentPaneController(session: session, project: project, provider: snapshot.provider) { [self] in try await request($0) }
            pane.conversationRequest = { [self] request in
                // Incremental reads aren't offered, so snapshots come whole.
                if case .readSince = request { throw ErrorReply(code: .unsupported, message: "") }
                conversation.append(request)
                switch request {
                case .stopTask(_, let task):
                    if let stopReply { throw stopReply }
                    if let index = snapshot.subagents?.firstIndex(where: { $0.id == task }) { snapshot.subagents?[index].stopRequested = true }
                    snapshot.revision += 1
                    return .snapshot(snapshot)
                case .markSeen(_, let revision):
                    if let attention = snapshot.attention, !attention.waitsForAnswer, attention.revision <= revision { snapshot.attention = nil }
                    snapshot.revision += 1
                    return .snapshot(snapshot)
                default:
                    throw ErrorReply(code: .unsupported, message: "")
                }
            }
            return pane
        }

        /// A failed last turn for `prompt`, carrying `failure` on the turn and its notice.
        func fail(_ prompt: String, _ failure: AgentTurnFailure?, status: AgentChatStatus = .failed) {
            let user = AgentChatItem(id: "u1", kind: .user, text: prompt)
            snapshot.items = [user, AgentChatItem(kind: .notice, text: failure?.message ?? "Something broke",
                                                  detail: failure?.detail, workContext: .init(itemType: "error", sourceStatus: "failed"),
                                                  failure: failure)]
            var turn = AgentChatTurn(userItemID: user.id, startedAt: Date(timeIntervalSinceNow: -5), completedAt: Date(),
                                     status: status, outcome: .failed)
            turn.failure = failure
            snapshot.turns = [turn]
            snapshot.status = status
            snapshot.revision += 1
        }
    }

    private func wait(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition not met", file: file, line: line)
    }

    private func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    // MARK: Scoped grants

    func testAlwaysAllowNamesItsScopeAndWholeToolGrantsReadAsBroader() {
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Bash", rule: "git status")), "Always Allow “git status”")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Bash", rule: "npm test:*")), "Always Allow “npm test …”")
        // Review 3 L3: a path keeps its folders, so two `Sources` folders read apart.
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Edit", rule: "//Users/me/App/Sources/Foo.swift")),
                       "Always Allow Edits to …/Sources/Foo.swift")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Edit", rule: "//Users/me/App/Sources/**")),
                       "Always Allow Edits in /Users/me/App/Sources/")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Edit", rule: "~/Work/App/**")), "Always Allow Edits in ~/Work/App/")
        // Review 3 L1: an exact command ending in ` *` reads as itself, not as a prefix.
        XCTAssertEqual(AgentGrantPresentation.title(.command("rm -rf build *")), "Always Allow “rm -rf build *”")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "WebFetch", rule: "domain:example.com")),
                       "Always Allow Fetches from example.com")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "Read")), "Always Allow Every Read")
        XCTAssertEqual(AgentGrantPresentation.title(AgentApprovalGrant(tool: "mcp__github__create_issue")),
                       "Always Allow Every create_issue (github)")
        let long = AgentGrantPresentation.title(AgentApprovalGrant(tool: "Bash", rule: "swift test --filter AgentFailureAdoptionTests --parallel"))
        XCTAssertLessThanOrEqual(long.count, "Always Allow “”".count + AgentGrantPresentation.subjectLimit, "Long commands shorten: \(long)")
        XCTAssertTrue(long.contains("…"))
        XCTAssertTrue(AgentGrantPresentation.help(AgentApprovalGrant(tool: "Read")).contains("not only this one"))
        XCTAssertTrue(AgentGrantPresentation.help(AgentApprovalGrant(tool: "Bash", rule: "git status")).contains("git status"))
    }

    func testApprovalCardOffersTheScopedGrantAndNeverBindsReturnToIt() async throws {
        let row = AgentMessageRow(frame: NSRect(x: 0, y: 0, width: 340, height: 300))
        row.alwaysAllowable = true
        row.onApprovalChoice = { _, _ in }
        row.update([AgentChatItem(id: "a", kind: .approval, text: "Bash", detail: #"{"command":"git status"}"#, isComplete: false,
                                  grant: AgentApprovalGrant(tool: "Bash", rule: "git status"))])
        _ = row.preferredHeight(for: 340)
        row.layoutRow(width: 340)
        let buttons = all(row).compactMap { $0 as? PillButton }.filter { !$0.isHidden }
        let always = try XCTUnwrap(buttons.first { $0.title.hasPrefix("Always Allow") })
        XCTAssertEqual(always.title, "Always Allow “git status”")
        XCTAssertTrue(always.toolTip?.contains("the command “git status”") == true, always.toolTip ?? "")
        XCTAssertTrue(buttons.allSatisfy { $0.keyEquivalent.isEmpty }, "Return never answers an approval, least of all with a grant")
        XCTAssertNotEqual(always.style, .primary)

        // From a backend that predates scoped grants, only tools safe to grant whole offer it.
        row.update([AgentChatItem(id: "b", kind: .approval, text: "Bash", isComplete: false)])
        XCTAssertFalse(all(row).compactMap { $0 as? PillButton }.contains { !$0.isHidden && $0.title.hasPrefix("Always Allow") })
        row.update([AgentChatItem(id: "c", kind: .approval, text: "Read", isComplete: false)])
        XCTAssertTrue(all(row).compactMap { $0 as? PillButton }.contains { !$0.isHidden && $0.title == "Always Allow Every Read" })

        // A child agent's offered decisions name the grant too, and it never leads.
        let interaction = AgentApprovalRequest(method: "can_use_tool", decisions: [
            .init(id: "allow", kind: .allowOnce, label: "Allow"),
            .init(id: "allowAlways", kind: .allowSession, label: "Always Allow"),
            .init(id: "deny", kind: .decline, label: "Deny")])
        row.update([AgentChatItem(id: "d", kind: .approval, text: "WebFetch", isComplete: false, interaction: interaction,
                                  grant: AgentApprovalGrant(tool: "WebFetch", rule: "domain:example.com"))])
        let offered = all(row).compactMap { $0 as? PillButton }.filter { !$0.isHidden }
        let grant = try XCTUnwrap(offered.first { $0.title == "Always Allow Fetches from example.com" })
        XCTAssertNotEqual(grant.style, .primary)
        XCTAssertEqual(offered.first { $0.title == "Allow" }?.style, .primary)
    }

    func testApprovalShortcutAllowsOnceEvenWhenAGrantIsOffered() async throws {
        let backend = Backend()
        backend.snapshot.status = .waiting
        backend.snapshot.items = [AgentChatItem(kind: .user, text: "go"),
                                  AgentChatItem(id: "a", kind: .approval, text: "Bash", isComplete: false,
                                                grant: AgentApprovalGrant(tool: "Bash", rule: "git status"))]
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        XCTAssertTrue(pane.performApprovalShortcut(allow: true))
        try await wait { backend.requests.contains { if case .approve = $0 { return true }; return false } }
        XCTAssertTrue(backend.requests.contains(.approve(session: backend.session, request: "a", allow: true, always: nil, reason: nil)))
    }

    // MARK: Typed failures

    func testErrorCardShowsTheTypedSentenceWithBoundedSelectableDetails() throws {
        let row = AgentErrorCardRow(frame: .zero)
        let pasteboard = NSPasteboard(name: .init("AgentFailureAdoptionTests-\(UUID().uuidString)"))
        row.pasteboard = pasteboard
        let failure = AgentTurnFailure(kind: .overloaded, message: "Claude's service is overloaded or unavailable right now.",
                                       detail: #"API Error: 529 {"type":"error","error":{"type":"overloaded_error"}}"#,
                                       recovery: .retry, code: "overloaded_error")
        row.update([AgentChatItem(kind: .notice, text: failure.message, detail: failure.detail,
                                  workContext: .init(itemType: "error", sourceStatus: "failed"), failure: failure)])
        XCTAssertEqual(row.titleText, "Service unavailable")
        XCTAssertEqual(row.bodyText, failure.message, "The sentence leads; the provider's words wait behind Show details")
        XCTAssertTrue(row.showsDetailsButton)
        XCTAssertTrue(row.copyDetails.isHidden)
        row.toggleDetails()
        XCTAssertTrue(row.bodyText.hasPrefix(failure.message))
        XCTAssertTrue(row.bodyText.contains("API Error: 529"))
        XCTAssertFalse(row.copyDetails.isHidden)
        row.copyDetails.perform()
        XCTAssertTrue(pasteboard.string(forType: .string)?.contains("overloaded_error") == true)
        pasteboard.releaseGlobally()

        // An untyped notice from an older transcript reads as it always did.
        let legacy = AgentErrorCardRow(frame: .zero)
        legacy.update([AgentChatItem(kind: .notice, text: "Error: boom", workContext: .init(itemType: "error"))])
        XCTAssertEqual(legacy.titleText, "Agent failed")
        XCTAssertEqual(legacy.bodyText, "Error: boom")
        XCTAssertFalse(legacy.showsDetailsButton)
    }

    func testSignInRecoveryOpensTheProvidersSettingsAndRetryStaysBeside() async throws {
        let backend = Backend()
        backend.fail("Build it", AgentTurnFailure(kind: .authenticationRequired, message: "Claude isn't signed in, or its sign-in expired.",
                                                 detail: "Please run /login", recovery: .signIn))
        backend.snapshot.providerID = "claude-work"
        let pane = backend.controller()
        defer { pane.dispose() }
        var opened: [String?] = []
        pane.openAgentSettings = { opened.append($0) }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.recover.isHidden }
        XCTAssertEqual(pane.surface.feedback.stringValue, AgentFailurePresentation.title(.authenticationRequired),
                       "The banner says the card's headline; the sentence stays in the transcript")
        XCTAssertEqual(pane.surface.recover.title, "Sign In…")
        XCTAssertFalse(pane.surface.retryTurn.isHidden, "Retry stays available once signed in")
        pane.surface.recover.perform()
        XCTAssertEqual(opened, ["claude-work"])
    }

    func testTheBannerGoesWhenTheFailureOffersNothingOrIsClosed() async throws {
        let backend = Backend()
        backend.snapshot.commands = ["compact"]
        backend.fail("Summarize everything", AgentTurnFailure(kind: .contextTooLong, message: "The conversation is too long.", recovery: .compact))
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.recover.isHidden }
        XCTAssertEqual(pane.surface.feedback.stringValue, "Conversation too long")
        XCTAssertFalse(pane.surface.dismissNotice.isHidden, "The banner can be closed")
        pane.surface.dismissNotice.perform()
        XCTAssertEqual(pane.surface.feedback.stringValue, "")
        XCTAssertTrue(pane.surface.recover.isHidden)
        XCTAssertTrue(pane.surface.retryTurn.isHidden)
        XCTAssertTrue(pane.surface.dismissNotice.isHidden)
    }

    func testCompactAndRetryCompactsThenSendsThePromptAgainWithItsProvider() async throws {
        let backend = Backend()
        backend.snapshot.providerID = "claude-work"
        backend.snapshot.commands = ["compact"]
        backend.fail("Summarize everything", AgentTurnFailure(kind: .contextTooLong, message: "The conversation is too long for the model's context window.",
                                                             recovery: .compact))
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.recover.isHidden }
        XCTAssertEqual(pane.surface.recover.title, "Compact and Retry")
        pane.surface.recover.perform()
        try await wait { backend.submissions.count == 1 }
        XCTAssertEqual(backend.submissions.first?.text, "/compact")
        // The compaction runs its own turn and ends well; the failed prompt goes again.
        let compact = AgentChatItem(id: "c1", kind: .user, text: "/compact")
        backend.snapshot.items.append(compact)
        backend.snapshot.turns?.append(AgentChatTurn(userItemID: compact.id, startedAt: Date(), completedAt: Date(), status: .idle, outcome: .completed))
        backend.snapshot.status = .idle
        backend.snapshot.revision += 1
        pane.sessionChanged(session: backend.session, revision: backend.snapshot.revision)
        try await wait { backend.submissions.count == 2 }
        XCTAssertEqual(backend.submissions.last?.text, "Summarize everything")
        XCTAssertEqual(backend.submissions.last?.providerID, "claude-work", "Retry carries the configured provider")
    }

    func testInstallRecoveryFallsBackToTheProvidersGuideAndOtherRecoveriesNameTheirAction() async throws {
        let backend = Backend()
        backend.fail("Hi", AgentTurnFailure(kind: .missingCLI, message: "Claude isn't installed, or its command can't be found.", recovery: .installCLI))
        let pane = backend.controller()
        defer { pane.dispose() }
        var browsed: [URL] = []
        pane.openBrowser = { browsed.append($0) }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.recover.isHidden }
        XCTAssertEqual(pane.surface.recover.title, "Set Up…")
        pane.surface.recover.perform()
        XCTAssertEqual(browsed.first?.host, URL(string: AgentChatProvider.claude.spec.documentationURL ?? "")?.host)

        XCTAssertEqual(AgentFailurePresentation.action(.chooseModel)?.title, "Choose Model…")
        XCTAssertNil(AgentFailurePresentation.action(.waitForReset), "A usage limit keeps Resume at Reset")
        XCTAssertNil(AgentFailurePresentation.action(.init(rawValue: "future")), "Unknown recoveries offer nothing")
        XCTAssertEqual(AgentFailurePresentation.countdown(to: Date(timeIntervalSinceNow: 2 * 3600 + 14 * 60 - 1)), "in 2h 14m")
        XCTAssertEqual(AgentFailurePresentation.countdown(to: Date(timeIntervalSinceNow: 30)), "in under a minute")
        XCTAssertNil(AgentFailurePresentation.countdown(to: Date(timeIntervalSinceNow: -5)))
    }

    func testAnUntypedFailureReadsAsBefore() async throws {
        let backend = Backend()
        backend.fail("Hi", nil)
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.openAgentSettings = { _ in }
        pane.refresh()
        try await wait { pane.snapshot != nil && !pane.surface.retryTurn.isHidden }
        XCTAssertTrue(pane.surface.feedback.stringValue.hasPrefix("Turn failed"))
        XCTAssertTrue(pane.surface.recover.isHidden)
    }

    // MARK: Background tasks

    func testRunningAgentStopsOnItsOwnAndSaysStoppingUntilItEnds() async throws {
        let backend = Backend()
        backend.snapshot.status = .working
        backend.snapshot.subagents = [AgentSubagent(id: "task-1", toolUseID: "t1", description: "Audit fixtures", background: true)]
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil && pane.surface.subagents.canStop }
        let row = try XCTUnwrap(all(pane.surface.subagents).compactMap { $0 as? AgentSubagentRow }.first)
        XCTAssertFalse(row.stopButton.isHidden)
        row.stopButton.onPress?()
        XCTAssertTrue(row.isStopping, "Says Stopping… at once")
        try await wait { pane.snapshot?.subagents?.first?.stopRequested == true }
        XCTAssertTrue(backend.conversation.contains(.stopTask(session: backend.session, task: "task-1")))
        let labels = all(row).compactMap { $0 as? NSTextField }.map(\.stringValue)
        XCTAssertTrue(labels.contains { $0.hasPrefix("Stopping…") }, "\(labels)")
        XCTAssertFalse(row.stopButton.isEnabled)

        // A backend that can't stop one task says so and stops offering it.
        backend.stopReply = ErrorReply(code: .unsupported, message: "")
        backend.snapshot.subagents = [AgentSubagent(id: "task-2", description: "Run checks", background: true)]
        backend.snapshot.revision += 1
        pane.sessionChanged(session: backend.session, revision: backend.snapshot.revision)
        try await wait { pane.snapshot?.subagents?.first?.id == "task-2" }
        pane.surface.subagents.stop("task-2")
        try await wait { !pane.surface.subagents.canStop }
        XCTAssertEqual(pane.notice?.kind, .warning)
    }

    func testProvidersThatCantStopOneTaskOfferNoStop() async throws {
        let backend = Backend()
        backend.snapshot = AgentChatSnapshot(session: backend.session, project: backend.project, provider: .codex, status: .working, revision: 2)
        backend.snapshot.subagents = [AgentSubagent(id: "a", description: "Audit")]
        let pane = backend.controller()
        defer { pane.dispose() }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        let row = try XCTUnwrap(all(pane.surface.subagents).compactMap { $0 as? AgentSubagentRow }.first)
        XCTAssertTrue(row.stopButton.isHidden)
    }

    // MARK: Attention

    func testFinishedTurnIsMarkedSeenOnlyOnceItShowsAndAnswersAreNeverMarked() async throws {
        let backend = Backend()
        backend.snapshot.revision = 7
        backend.snapshot.attention = AgentAttention(reason: .finished, since: Date(), revision: 7)
        let pane = backend.controller()
        defer { pane.dispose() }
        var visible = false
        pane.isVisibleToPerson = { visible }
        pane.refresh()
        try await wait { pane.snapshot != nil }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(backend.conversation.isEmpty, "Out of sight, the attention stays for the host to badge")
        visible = true
        pane.didShow()
        try await wait { pane.snapshot?.attention == nil }
        XCTAssertEqual(backend.conversation.filter { if case .markSeen = $0 { return true }; return false },
                       [.markSeen(session: backend.session, revision: 7)])

        backend.snapshot.attention = AgentAttention(reason: .needsApproval, since: Date(), revision: backend.snapshot.revision)
        backend.snapshot.status = .waiting
        backend.snapshot.revision += 1
        pane.sessionChanged(session: backend.session, revision: backend.snapshot.revision)
        try await wait { pane.snapshot?.attention?.reason == .needsApproval }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(backend.conversation.count, 1, "Only answering ends a request's attention")
    }

    func testStateBadgesAttentionForHosts() {
        let state = AgentConversationState()
        XCTAssertFalse(state.needsAttention)
        state.update(.init(title: "Fix", status: .idle, provider: .claude, providerID: "claude",
                           attention: AgentAttention(reason: .failed, since: Date(), revision: 3)))
        XCTAssertTrue(state.needsAttention)
        XCTAssertEqual(state.attention?.reason, .failed)
        state.update(.init(title: "Fix", status: .waiting, provider: .claude, providerID: "claude"))
        XCTAssertTrue(state.needsAttention, "An older backend still badges a pending approval")
        XCTAssertNil(state.attention)
    }

    // MARK: First run

    func testFirstRunExplainsWhatToInstallOrHowToSignIn() {
        let claude = AgentProviderConfig.builtIn(.claude), codex = AgentProviderConfig.builtIn(.codex)
        let missing = AgentPaneController.providerSetup([claude, codex], health: [
            claude.id: AgentProviderHealth(provider: claude.id, installed: false, checkedAt: Date()),
            codex.id: AgentProviderHealth(provider: codex.id, installed: false, checkedAt: Date())])
        XCTAssertEqual(missing?.title, "Install a coding agent to start")
        XCTAssertTrue(missing?.detail.contains("Claude Code or Codex") == true, missing?.detail ?? "")
        let signedOut = AgentPaneController.providerSetup([claude], health: [
            claude.id: AgentProviderHealth(provider: claude.id, installed: true, auth: .signedOut, checkedAt: Date(),
                                           signInCommand: "claude auth login")])
        XCTAssertEqual(signedOut?.action, "Sign In…")
        XCTAssertTrue(signedOut?.detail.contains("claude auth login") == true)
        XCTAssertNil(AgentPaneController.providerSetup([claude], health: [:]), "Unchecked providers may well run")
        XCTAssertNil(AgentPaneController.providerSetup([claude, codex], health: [
            claude.id: AgentProviderHealth(provider: claude.id, installed: false, checkedAt: Date())]), "One that can run is enough")
    }
}
