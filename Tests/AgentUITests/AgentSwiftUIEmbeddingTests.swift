import AppKit
import SwiftUI
import XCTest
import AgentCore
@testable import AgentUI

/// A connection whose revisions the test publishes, with or without changes.
private actor ScriptedConversation {
    nonisolated let session = SessionId()
    nonisolated let project = ProjectId()
    nonisolated let observations = AgentChangeBroadcaster()
    private var snapshot: AgentChatSnapshot

    init(title: String) {
        snapshot = AgentChatSnapshot(session: session, project: project, provider: .claude, revision: 1,
                                     items: [.init(kind: .user, text: title)])
    }

    func handle(_ request: AgentChatRequest) -> AgentChatSnapshot { snapshot }

    /// A new revision; `status` and `title` change it, `nil` leaves it as it was.
    func publish(status: AgentChatStatus? = nil, title: String? = nil, providerTitle: String? = nil) {
        if let status { snapshot.status = status }
        if let title { snapshot.items[0].text = title }
        if let providerTitle { snapshot.providerTitle = providerTitle }
        snapshot.revision += 1
        observations.publish(.init(session: session, revision: snapshot.revision))
    }

    /// A turn that finished out of sight: attention, but nothing to allow or deny.
    func publishFinished() {
        snapshot.status = .idle
        snapshot.attention = AgentAttention(reason: .finished, since: Date(), revision: snapshot.revision + 1)
        publish()
    }

    /// An approval card waiting for the person.
    func publishApproval(id: String) {
        snapshot.status = .waiting
        snapshot.items.append(.init(id: id, kind: .approval, text: "Run `make`?", isComplete: false))
        snapshot.attention = AgentAttention(reason: .needsApproval, since: Date(), revision: snapshot.revision + 1)
        publish()
    }

    nonisolated var connection: AgentConnection {
        var connection = AgentConnection(session: session, project: project, provider: .claude,
                                         request: { [self] in await self.handle($0) },
                                         observe: { [self] in self.observations.stream(session: self.session) })
        connection.capabilities = []
        return connection
    }
}

@MainActor
private final class Holder: ObservableObject {
    @Published var connection: AgentConnection
    @Published var shows = true
    init(_ connection: AgentConnection) { self.connection = connection }
}

private struct HolderView: View {
    @ObservedObject var holder: Holder
    var body: some View {
        if holder.shows { AgentConversationView(connection: holder.connection) } else { Color.clear }
    }
}

@MainActor
final class AgentSwiftUIEmbeddingTests: XCTestCase {
    private func window(_ view: NSView, appearance: NSAppearance.Name? = nil) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 600), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = view
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    private func host(in view: NSView) -> AgentConversationHostController? {
        if let host = view as? AgentConversationHostView { return host.host }
        for subview in view.subviews { if let found = host(in: subview) { return found } }
        return nil
    }

    func testUnconstrainedContainersGiveTheConversationItsIdealSize() {
        XCTAssertEqual(AgentConversationRepresentable.size(for: .unspecified), AgentConversationRepresentable.idealSize)
        XCTAssertEqual(AgentConversationRepresentable.size(for: .zero), AgentConversationRepresentable.minimumSize)
        XCTAssertEqual(AgentConversationRepresentable.size(for: .init(width: 320, height: 700)), CGSize(width: 320, height: 700),
                       "A column's proposal is taken as is, so the conversation reflows to it")
        let stacked = NSHostingView(rootView: VStack { AgentConversationView(connection: .preview()) })
        XCTAssertEqual(stacked.fittingSize.width, 380, accuracy: 1, "A stack sized by its content must not collapse it")
        XCTAssertEqual(stacked.fittingSize.height, 560, accuracy: 1)
        let fixed = NSHostingView(rootView: AgentConversationView(connection: .preview()).fixedSize())
        XCTAssertGreaterThan(fixed.fittingSize.width, 0)
    }

    func testOwnedControllerIsReplacedForANewSessionAndDisposedWhenTheViewGoes() async throws {
        let first = ScriptedConversation(title: "First"), second = ScriptedConversation(title: "Second")
        let holder = Holder(first.connection)
        let hosting = NSHostingView(rootView: HolderView(holder: holder))
        _ = window(hosting)
        hosting.layoutSubtreeIfNeeded()
        let host = try XCTUnwrap(host(in: hosting))
        let shown = try XCTUnwrap(host.child)
        XCTAssertEqual(shown.connection.session, first.session)

        holder.connection = first.connection
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.child === shown, "The same session keeps its controller")

        holder.connection = second.connection
        let swapped = await ModelFixtures.wait { host.child?.connection.session == second.session }
        XCTAssertTrue(swapped, "A new session replaces the conversation without .id")
        XCTAssertTrue(shown.isDisposed, "The replaced controller the view owned is released")
        let replacement = try XCTUnwrap(host.child)

        holder.shows = false
        let dismantled = await ModelFixtures.wait { replacement.isDisposed }
        XCTAssertTrue(dismantled, "The view's own controller goes with the view")
    }

    func testGivenControllersSwapButAreNeverDisposed() throws {
        let host = AgentConversationHostController()
        _ = host.view
        let first = AgentConversationViewController(connection: .preview())
        let second = AgentConversationViewController(connection: .preview())
        host.show(first, owned: false)
        XCTAssertTrue(first.view.superview === host.view)
        host.show(second, owned: false)
        XCTAssertNil(first.view.superview)
        XCTAssertFalse(first.isDisposed, "The host owns a controller it gave")
        host.show(nil, owned: false)
        XCTAssertFalse(second.isDisposed)
        first.dispose(); second.dispose()
    }

    func testDefaultThemeFollowsTheWindowAppearanceWithoutForcingItsOwn() async throws {
        let conversation = ScriptedConversation(title: "Theme")
        let hosting = NSHostingView(rootView: AgentConversationView(connection: conversation.connection))
        let window = window(hosting, appearance: .darkAqua)
        hosting.layoutSubtreeIfNeeded()
        let controller = try XCTUnwrap(host(in: hosting)?.child)
        let dark = await ModelFixtures.wait { controller.theme.systemIsDark }
        XCTAssertTrue(dark, "A dark window gets a dark conversation, whatever the system's appearance")
        XCTAssertTrue(controller.theme.usesSystemAppearance, "The default draws with the system's colors")
        XCTAssertNil(controller.view.appearance, "The conversation leaves its appearance to the host")
        XCTAssertFalse(controller.drawsBackground, "The host's own background shows behind it")

        window.appearance = NSAppearance(named: .aqua)
        hosting.layoutSubtreeIfNeeded()
        let light = await ModelFixtures.wait { !controller.theme.systemIsDark }
        XCTAssertTrue(light, "Changing the window's appearance changes the conversation's live")
    }

    func testExplicitThemeIsUsed() throws {
        let theme = AgentTheme(systemIsDark: true)
        let hosting = NSHostingView(rootView: AgentConversationView(connection: .preview()).agentTheme(theme))
        _ = window(hosting)
        hosting.layoutSubtreeIfNeeded()
        let controller = try XCTUnwrap(host(in: hosting)?.child)
        XCTAssertTrue(controller.theme === theme)
        XCTAssertTrue(controller.drawsBackground, "Only the default system look leaves the background to the host")
    }

    func testChangeCallbacksFireOnlyOnRealChanges() async throws {
        let conversation = ScriptedConversation(title: "Plan the release")
        let controller = AgentConversationViewController(connection: conversation.connection)
        defer { controller.dispose() }
        var titles: [String] = [], changes = 0
        controller.onTitleChange = { titles.append($0) }
        controller.onChange = { changes += 1 }
        controller.refresh()
        let loaded = await ModelFixtures.wait { controller.state.title == "Plan the release" }
        XCTAssertTrue(loaded)
        let initialChanges = changes

        for _ in 0..<20 { await conversation.publish() }
        await conversation.publish(status: .working)
        let working = await ModelFixtures.wait { controller.state.isWorking }
        XCTAssertTrue(working)
        for _ in 0..<20 { await conversation.publish() }
        await conversation.publish(title: "Plan the next release")
        let retitled = await ModelFixtures.wait { controller.state.title == "Plan the next release" }
        XCTAssertTrue(retitled)

        XCTAssertEqual(titles, ["Plan the release", "Plan the next release"], "Unchanged revisions call nobody")
        XCTAssertEqual(changes - initialChanges, 2, "One call for the status, one for the title")
    }

    func testApprovalMenuItemsFollowAWaitingApprovalNotAttention() async throws {
        let conversation = ScriptedConversation(title: "Build it")
        let controller = AgentConversationViewController(connection: conversation.connection)
        defer { controller.dispose() }
        controller.refresh()
        let loaded = await ModelFixtures.wait { controller.state.title == "Build it" }
        XCTAssertTrue(loaded)
        XCTAssertEqual(AgentConversationMenuItems.enabledItems(controller), [.ask])
        XCTAssertEqual(AgentConversationMenuItems.enabledItems(nil), [])

        await conversation.publishFinished()
        let finished = await ModelFixtures.wait { controller.state.attention?.reason == .finished }
        XCTAssertTrue(finished)
        XCTAssertTrue(controller.state.needsAttention)
        XCTAssertEqual(AgentConversationMenuItems.enabledItems(controller), [.ask],
                       "A finished turn wants a look but has nothing to allow, deny or stop")

        await conversation.publishApproval(id: "approval-1")
        let waiting = await ModelFixtures.wait { controller.state.pendingApprovalID == "approval-1" }
        XCTAssertTrue(waiting)
        XCTAssertEqual(AgentConversationMenuItems.enabledItems(controller), [.stop, .allow, .deny, .ask])
        XCTAssertFalse(controller.answerApproval("approval-0", allow: true), "An item answers only the request it was enabled for")
        XCTAssertFalse(controller.state.canTogglePlan, "A backend without plan mode never enables it")
    }

    func testFocusRequestedBeforeTheWindowAppliesOnceShown() throws {
        let host = AgentConversationHostController()
        let controller = AgentConversationViewController(connection: .preview())
        defer { controller.dispose() }
        controller.focusComposer()
        host.show(controller, owned: false)
        let window = window(host.view)
        window.makeKeyAndOrderFront(nil)
        XCTAssertTrue(window.firstResponder === controller.controller.surface.composer,
                      "Focus asked for from onAppear lands once the view is in a window")
    }

    func testDefaultKeysMapFindAndLeaveOthers() throws {
        func event(_ key: String, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0))
        }
        XCTAssertEqual(AgentConversationHostView.shortcut(for: try event("f", .command)), .find)
        XCTAssertEqual(AgentConversationHostView.shortcut(for: try event("g", .command)), .findNext)
        XCTAssertEqual(AgentConversationHostView.shortcut(for: try event("G", [.command, .shift])), .findPrevious)
        XCTAssertNil(AgentConversationHostView.shortcut(for: try event("f", [.command, .option])))
        XCTAssertEqual(AgentConversationHostView.defaultShortcutDisplay(.stopAgent), "⎋")
    }

    func testAControllerShownByTwoContainersStaysInTheOneShowingItLast() throws {
        let first = AgentConversationHostController(), second = AgentConversationHostController()
        _ = first.view; _ = second.view
        let controller = AgentConversationViewController(connection: .preview())
        defer { controller.dispose() }
        first.show(controller, owned: false)
        second.show(controller, owned: false)
        XCTAssertTrue(controller.view.superview === second.view)
        XCTAssertTrue(controller.parent === second)

        // The first container goes away, as SwiftUI dismantles it after a transition.
        first.show(nil, owned: false)
        XCTAssertTrue(controller.view.superview === second.view, "The other container keeps showing it")
        XCTAssertTrue(controller.parent === second)
        XCTAssertFalse(controller.isDisposed)

        // Shown again by a container that had lost it, it comes back there.
        first.show(controller, owned: false)
        second.show(controller, owned: false)
        XCTAssertTrue(controller.view.superview === second.view)
    }

    func testAnAppThemeIsNeverChangedByTheView() throws {
        let theme = AgentTheme(systemIsDark: false)
        let hosting = NSHostingView(rootView: AgentConversationView(connection: .preview()).agentTheme(theme))
        _ = window(hosting, appearance: .darkAqua)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(try XCTUnwrap(host(in: hosting)?.child).theme === theme)
        XCTAssertFalse(theme.followsHostAppearance, "A theme the app shares with its other views keeps following the system")
        XCTAssertNil(host(in: hosting)?.followsAppearance)
    }

    func testSnapshotChangesAreReportedForEveryRevision() async throws {
        let conversation = ScriptedConversation(title: "Plan the release")
        let controller = AgentConversationViewController(connection: conversation.connection)
        defer { controller.dispose() }
        var revisions = 0, changes = 0
        controller.onSnapshotChange = { revisions += 1 }
        controller.onChange = { changes += 1 }
        controller.refresh()
        let loaded = await ModelFixtures.wait { controller.state.title == "Plan the release" }
        XCTAssertTrue(loaded)
        let changesBefore = changes
        for _ in 0..<5 {
            let seen = revisions
            await conversation.publish()
            let reported = await ModelFixtures.wait { revisions > seen }
            XCTAssertTrue(reported, "Each revision applied is reported")
        }
        XCTAssertEqual(changes, changesBefore, "None of them changed what onChange reports")
    }

    func testTheTitleTheAgentGaveTheConversationIsShown() async throws {
        let conversation = ScriptedConversation(title: "can you look at why ci fails on main")
        let controller = AgentConversationViewController(connection: conversation.connection)
        defer { controller.dispose() }
        controller.refresh()
        let prompt = await ModelFixtures.wait { controller.state.title == "can you look at why ci fails on main" }
        XCTAssertTrue(prompt, "The first prompt until the agent names it")
        await conversation.publish(providerTitle: "Fix CI on main")
        let named = await ModelFixtures.wait { controller.state.title == "Fix CI on main" }
        XCTAssertTrue(named, controller.state.title)
    }

    func testAPreviewWrittenInlineKeepsItsConversation() {
        func body() -> AgentConnection { .preview(transcript: [], reply: "Hi") }
        XCTAssertEqual(body().session, body().session, "Evaluating the same body again keeps the conversation")
        XCTAssertNotEqual(AgentConnection.preview(transcript: [], reply: "Hi").session,
                          AgentConnection.preview(transcript: [], reply: "Hi").session, "Each place has its own")
        func replying(_ reply: String) -> AgentConnection { .preview(transcript: [], reply: reply) }
        XCTAssertNotEqual(replying("One").session, replying("Two").session, "Other arguments start another")
    }

    func testPreviewConnectionStreamsAReplyOffline() async throws {
        let connection = AgentConnection.preview(transcript: [], reply: "one two three")
        _ = try await connection.request(.create(session: connection.session, project: connection.project, provider: .claude))
        _ = try await connection.request(.send(session: connection.session, text: "hello", model: nil))
        var snapshot = try await connection.request(.read(session: connection.session))
        let deadline = Date().addingTimeInterval(3)
        while snapshot.status != .idle, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
            snapshot = try await connection.request(.read(session: connection.session))
        }
        XCTAssertEqual(snapshot.items.map(\.kind), [.user, .assistant])
        XCTAssertEqual(snapshot.items.last?.text.trimmingCharacters(in: .whitespaces), "one two three")
        XCTAssertEqual(snapshot.items.last?.isComplete, true)
    }
}
