import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// A provider that stays working until told otherwise, so tests control each turn.
private final class HeldRuntime: AgentSessionRuntime, @unchecked Sendable {
    let callback: @Sendable (AgentRuntimeEvent) -> Void
    private let lock = NSLock()
    private var sent: [String] = []
    private var interrupts = 0
    /// Runs as a message is sent, after it is recorded.
    var onSend: (@Sendable () async throws -> Void)?

    init(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) { self.callback = callback }

    var texts: [String] { lock.withLock { sent } }
    var interrupted: Int { lock.withLock { interrupts } }

    func send(text: String, model: String?, reasoningEffort: AgentReasoningEffort?) async throws {
        lock.withLock { sent.append(text) }
        try await onSend?()
    }
    func approve(request: String, allow: Bool) async throws {}
    func setAccess(_ mode: AgentAccessMode) async throws {}
    func interrupt() async throws {
        lock.withLock { interrupts += 1 }
        callback(.status(.idle))
    }
    private var stops = 0
    private var others = false
    func stop() { lock.withLock { stops += 1 } }
    var stopped: Int { lock.withLock { stops } }
    /// Whether it says processes it started still run beside it.
    var keepsOtherProcesses: Bool {
        get { lock.withLock { others } }
        set { lock.withLock { others = newValue } }
    }
    var runsOtherProcesses: Bool { keepsOtherProcesses }
}

/// The latest runtime a conversation store made.
private final class HeldRuntimes: @unchecked Sendable {
    private let lock = NSLock()
    private var made: [HeldRuntime] = []
    var onSend: (@Sendable () async throws -> Void)?
    var latest: HeldRuntime? { lock.withLock { made.last } }

    func make(_ callback: @escaping @Sendable (AgentRuntimeEvent) -> Void) -> HeldRuntime {
        let runtime = HeldRuntime(callback)
        runtime.onSend = onSend
        lock.withLock { made.append(runtime) }
        return runtime
    }
}

/// Values a callback received, from any thread.
private final class Received<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Value] = []
    var all: [Value] { lock.withLock { values } }
    func append(_ value: Value) { lock.withLock { values.append(value) } }
}

final class AgentPersistenceTests: XCTestCase {
    // MARK: - Forks and the queue (H1)

    /// A fork leaves its source's queue and running agents behind, so after a restart its
    /// queue and Stop work.
    func testAColdStartSaysTheAgentIsStartingUntilItAnswers() async throws {
        let root = try root(), runtimes = HeldRuntimes()
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.submit(session: id, prompt: prompt("first")))
        try await waitUntil { runtimes.latest?.texts == ["first"] }
        let starting = try await waitFor(sessions, id) { $0.status == .working }
        XCTAssertEqual(starting.activity?.kind, .starting, "the provider's process hasn't answered yet")
        runtimes.latest?.callback(.textDelta(id: "a1", text: "Hello"))
        let answered = try await waitFor(sessions, id) { $0.items.contains { $0.id == "a1" } }
        XCTAssertNil(answered.activity, "its first event ends the start")
        runtimes.latest?.callback(.status(.idle))
        _ = try await waitFor(sessions, id) { $0.status == .idle }

        _ = try await sessions.handle(.submit(session: id, prompt: prompt("second")))
        try await waitUntil { runtimes.latest?.texts == ["first", "second"] }
        let warm = try await waitFor(sessions, id) { $0.status == .working }
        XCTAssertNil(warm.activity, "a running provider takes the next message without starting")
    }

    func testAStopDuringAColdStartEndsTheStart() async throws {
        let root = try root(), runtimes = HeldRuntimes()
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let id = SessionId()
        _ = try await sessions.handle(.create(session: id, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.submit(session: id, prompt: prompt("first")))
        _ = try await waitFor(sessions, id) { $0.activity?.kind == .starting }
        _ = try await sessions.handle(.interrupt(session: id))
        let stopped = try await waitFor(sessions, id) { $0.status == .idle }
        XCTAssertNil(stopped.activity)
    }

    func testAForkLeavesTheSourceQueueAndAgentsBehindAndStillStopsAfterARestart() async throws {
        let root = try root(), runtimes = HeldRuntimes()
        var sessions: AgentSessions? = try open(root, runtimes)
        let source = SessionId(), fork = SessionId(), project = ProjectId()
        _ = try await sessions?.handle(.create(session: source, project: project, provider: .claude))
        _ = try await sessions?.handle(.submit(session: source, prompt: prompt("first")))
        try await waitUntil { runtimes.latest?.texts == ["first"] }
        runtimes.latest?.callback(.subagents([AgentSubagent(id: "a1", toolUseID: "t1", description: "Background agent")]))
        _ = try await sessions?.handle(.submit(session: source, prompt: prompt("second")))
        let busy = try await waitFor(sessions, source) { $0.queuedPrompts?.count == 1 && $0.subagents?.count == 1 }
        XCTAssertEqual(busy.status, .working)

        let forking = try await sessions?.handle(.fork(session: fork, from: source))
        let forked = try XCTUnwrap(forking)
        XCTAssertEqual(forked.status, .idle)
        XCTAssertNil(forked.queuedPrompts)
        XCTAssertNil(forked.subagents)
        XCTAssertNil(forked.activity)
        sessions?.shutdown()
        sessions = nil

        let reopened = try open(root, runtimes)
        defer { reopened.shutdown() }
        let again = try await reopened.handle(.read(session: fork))
        XCTAssertFalse(again.items.contains { $0.text.contains("Queue recovery failed") }, "\(again.items.map(\.text))")
        _ = try await reopened.handle(.submit(session: fork, prompt: prompt("third")))
        try await waitUntil { runtimes.latest?.texts == ["third"] }
        let stopped = try await reopened.handle(.interrupt(session: fork))
        XCTAssertNotEqual(stopped.status, .working)
        XCTAssertEqual(runtimes.latest?.interrupted, 1)
    }

    /// A fork an earlier version saved with its source's queued prompts, and no queue of its
    /// own, heals as it loads: the prompts it can't deliver are named in a notice, and its
    /// queue and Stop work.
    func testAForkSavedWithItsSourceQueueHealsAsItLoads() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        do {
            let sessions = try open(root, runtimes)
            _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
            sessions.shutdown()
        }
        try editRecord(root, session) { record in
            var snapshot = record["snapshot"] as? [String: Any] ?? [:]
            let display = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AgentQueuedPrompt(prompt: self.prompt("Copied prompt"))))
            snapshot["queuedPrompts"] = [display]
            snapshot["queuePaused"] = false
            record["snapshot"] = snapshot
        }
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let loaded = try await sessions.handle(.read(session: session))
        XCTAssertNil(loaded.queuedPrompts)
        let notice = try XCTUnwrap(loaded.items.last { $0.kind == .notice })
        XCTAssertTrue(notice.text.contains("\u{201C}Copied prompt\u{201D}"), notice.text)
        _ = try await sessions.handle(.submit(session: session, prompt: prompt("Fresh")))
        try await waitUntil { runtimes.latest?.texts == ["Fresh"] }
        _ = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(runtimes.latest?.interrupted, 1)
    }

    // MARK: - Queue storage failures (H2)

    /// A queue that can't be saved pauses with one notice, never keeps Stop from stopping,
    /// and works again once a save succeeds.
    func testAQueueThatCannotBeSavedStillStopsAndRecovers() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "Work", model: nil))
        // A file where the queue's folder belongs: every save of the queue fails.
        let blocker = root.appendingPathComponent("inbox")
        try Data("not a folder".utf8).write(to: blocker)
        do {
            _ = try await sessions.handle(.submit(session: session, prompt: prompt("Queued")))
            XCTFail("The submit must say its queue wasn't saved")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Queue could not be saved"), error.localizedDescription)
        }
        let stopped = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(runtimes.latest?.interrupted, 1, "Stop reached the agent")
        XCTAssertEqual(stopped.queuePaused, true)
        // Once the stop's own save of the queue has failed too.
        sessions.writer.sync {}
        let afterStop = try await sessions.handle(.read(session: session))
        XCTAssertEqual(afterStop.items.filter { $0.text.hasPrefix("Queue could not be saved") }.count, 1, "Reported once")

        try FileManager.default.removeItem(at: blocker)
        let resumed = try await sessions.handle(.resumeQueue(session: session))
        XCTAssertNotEqual(resumed.queuePaused, true)
        try await waitUntil { runtimes.latest?.texts.contains("Queued") == true }
        XCTAssertTrue(FileManager.default.fileExists(atPath: blocker.appendingPathComponent("\(session).json").path))
    }

    /// A queue ledger that can't be read moves aside, kept whole, and the queue starts empty.
    func testAnUnreadableQueueMovesAsideAndTheQueueStartsEmpty() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        try await makeConversation(root, runtimes, session)
        let ledger = root.appendingPathComponent("inbox/\(session).json")
        try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ truncated".utf8).write(to: ledger)
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let loaded = try await sessions.handle(.read(session: session))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
        let kept = try XCTUnwrap(quarantined(root).first { $0.lastPathComponent.hasPrefix("\(session).inbox.") })
        XCTAssertEqual(try Data(contentsOf: kept), Data("{ truncated".utf8))
        XCTAssertTrue(loaded.items.contains { $0.text.contains(kept.lastPathComponent) })
        _ = try await sessions.handle(.submit(session: session, prompt: prompt("After")))
        try await waitUntil { runtimes.latest?.texts == ["After"] }
    }

    /// A queue ledger that can't be read nor moved aside is never replaced: queue changes are
    /// refused, and Stop still stops.
    func testAQueueThatCannotBeMovedAsideRefusesChangesButStillStops() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        try await makeConversation(root, runtimes, session)
        let ledger = root.appendingPathComponent("inbox/\(session).json")
        try FileManager.default.createDirectory(at: ledger.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ truncated".utf8).write(to: ledger)
        // A file where the folder of unreadable records belongs: nothing can move there.
        try Data().write(to: root.appendingPathComponent(AgentQuarantine.folder))
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.send(session: session, text: "Work", model: nil))
        do {
            _ = try await sessions.handle(.submit(session: session, prompt: prompt("Queued")))
            XCTFail("The queue must not change")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Queue storage is unavailable"), error.localizedDescription)
        }
        _ = try await sessions.handle(.interrupt(session: session))
        XCTAssertEqual(runtimes.latest?.interrupted, 1)
        XCTAssertEqual(try Data(contentsOf: ledger), Data("{ truncated".utf8))
    }

    // MARK: - Tolerant records (H4)

    /// Values a newer build saved read as safe ones here, item by item, and the original
    /// record is kept before it is saved over.
    func testARecordFromANewerBuildLoadsWithSafeFallbacks() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        try await makeConversation(root, runtimes, session)
        try editRecord(root, session) { record in
            var snapshot = record["snapshot"] as? [String: Any] ?? [:]
            snapshot["status"] = "paused"
            snapshot["accessMode"] = "readOnly"
            snapshot["futureField"] = ["anything": 1]
            snapshot["items"] = [
                ["id": "u1", "kind": "user", "text": "Hello", "isComplete": true],
                ["id": "r1", "kind": "reasoning", "text": "Thinking", "isComplete": true],
                // A missing non-optional key reads as its empty value.
                ["id": "a1", "kind": "assistant", "text": "Hi"],
                ["id": "t1", "kind": "tool", "text": "Browse", "isComplete": true,
                 "tool": ["category": "browser", "status": "streaming", "title": "Open page"]],
                "Not an item at all",
            ]
            snapshot["queuedPrompts"] = nil
            record["snapshot"] = snapshot
        }
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let loaded = try await sessions.handle(.read(session: session))
        XCTAssertEqual(loaded.status, .idle)
        XCTAssertEqual(loaded.accessMode, .ask, "An unknown access mode asks rather than allowing more")
        XCTAssertEqual(loaded.items.prefix(5).map(\.kind), [.user, .notice, .assistant, .tool, .notice])
        XCTAssertEqual(loaded.items[1].text, "Thinking")
        XCTAssertEqual(loaded.items[2].text, "Hi")
        XCTAssertEqual(loaded.items[3].tool?.category, .other)
        XCTAssertEqual(loaded.items[3].tool?.status, .completed)
        XCTAssertTrue(loaded.items[4].text.contains("newer version"))
        let kept = try XCTUnwrap(quarantined(root).first { $0.lastPathComponent.hasPrefix("\(session).") })
        XCTAssertTrue(try String(contentsOf: kept, encoding: .utf8).contains("readOnly"), "The original is kept as it was")
        XCTAssertTrue(loaded.items.contains { $0.text.contains(kept.lastPathComponent) })
    }

    /// The salvage gives up the smallest part it can: a fallback, then the value, then the
    /// optional value or array element holding it; never an element that must stay.
    func testRecordSalvageGivesUpTheSmallestPart() throws {
        struct Inner: Codable { var kind: AgentChatStatus; var count: Int }
        struct Outer: Codable { var name: String; var inner: Inner?; var list: [Inner]; var kept: [Inner] }
        let json = """
            {"name": "x", "inner": {"kind": "new"}, "list": [{"kind": "idle", "count": 1}, {"kind": "new", "count": 2}],
             "kept": [{"kind": "idle", "count": 3}]}
            """
        let salvage = AgentRecordSalvage(fallbacks: ["kept.*.kind": "idle"], losses: ["kept": .keep])
        let (value, repairs) = try salvage.decode(Outer.self, from: Data(json.utf8))
        XCTAssertNil(value.inner, "Its required kind can't be read, so the optional value holding it goes")
        XCTAssertEqual(value.list.map(\.count), [1])
        XCTAssertEqual(value.kept.map(\.count), [3])
        XCTAssertEqual(Set(repairs), ["inner.kind", "inner", "list.*.kind", "list.*"])

        let broken = Data(#"{"name": "x", "list": [], "kept": ["not an object"]}"#.utf8)
        XCTAssertThrowsError(try salvage.decode(Outer.self, from: broken), "An element that must stay can't be dropped")
        XCTAssertThrowsError(try salvage.decode(Outer.self, from: Data("{ truncated".utf8)))
    }

    // MARK: - Unreadable records (F20)

    /// A record that can't be read moves aside, kept whole; the conversation can start again
    /// under its ID without replacing it, and says where the record went. Other stores'
    /// files beside the records are left alone.
    func testAnUnreadableRecordMovesAsideAndIsNeverOverwritten() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let garbage = Data("{\"snapshot\": truncated".utf8)
        try garbage.write(to: root.appendingPathComponent("\(session).json"))
        let other = root.appendingPathComponent("agent-providers.json")
        try Data("{\"host\": true}".utf8).write(to: other)
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let kept = try XCTUnwrap(quarantined(root).first { $0.lastPathComponent.hasPrefix("\(session).") })
        XCTAssertEqual(try Data(contentsOf: kept), garbage)
        XCTAssertEqual(try Data(contentsOf: other), Data("{\"host\": true}".utf8))

        let created = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        XCTAssertTrue(created.items.contains { $0.kind == .notice && $0.text.contains(kept.lastPathComponent) })
        sessions.writer.sync {}
        XCTAssertEqual(try Data(contentsOf: kept), garbage)
    }

    /// A record that can't be read nor moved aside holds its ID: nothing replaces it.
    func testAnUnreadableRecordThatCannotMoveHoldsItsID() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let garbage = Data("{\"snapshot\": truncated".utf8)
        let record = root.appendingPathComponent("\(session).json")
        try garbage.write(to: record)
        try Data().write(to: root.appendingPathComponent(AgentQuarantine.folder))
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        do {
            _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
            XCTFail("An unreadable record must not be replaced")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains(record.path), error.localizedDescription)
        }
        sessions.writer.sync {}
        XCTAssertEqual(try Data(contentsOf: record), garbage)
    }

    // MARK: - Save failures (M7) and cadence (M9)

    /// A conversation that can't be saved says so once, keeps trying as it changes, and is
    /// saved whole once it can be.
    func testASaveFailureIsReportedOnceAndRetried() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        sessions.writer.sync {}
        // A folder with something in it where the record belongs: no save can replace it.
        let record = root.appendingPathComponent("\(session).json")
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createDirectory(at: record.appendingPathComponent("held"), withIntermediateDirectories: true)
        for enabled in [true, false, true] {
            _ = try await sessions.handle(.setPlan(session: session, enabled: enabled))
            sessions.writer.sync {}
        }
        let failing = try await sessions.handle(.read(session: session))
        XCTAssertEqual(failing.items.filter { $0.text.hasPrefix("This conversation couldn't be saved") }.count, 1)

        try FileManager.default.removeItem(at: record)
        _ = try await sessions.handle(.setPlan(session: session, enabled: false))
        sessions.writer.sync {}
        let saved = try AgentSessions.savedRecords.decode(AgentSessions.Saved.self, from: Data(contentsOf: record)).value
        XCTAssertEqual(saved.snapshot.planMode, false)
        XCTAssertTrue(saved.snapshot.items.contains { $0.text.hasPrefix("This conversation couldn't be saved") })
    }

    /// Saves asked for while the disk is busy collapse into the latest, which holds every change.
    func testSavesQueuedBehindASlowDiskWriteOnlyTheLatest() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let writer = DispatchQueue(label: "slow-disk")
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path }, writer: writer,
                                         factory: { _, _, _, callback in runtimes.make(callback) })
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        writer.sync {}
        let record = root.appendingPathComponent("\(session).json")
        let held = DispatchSemaphore(value: 0)
        writer.async { held.wait() }
        for enabled in [true, false, true] { _ = try await sessions.handle(.setPlan(session: session, enabled: enabled)) }
        try FileManager.default.removeItem(at: record)
        held.signal()
        writer.sync {}
        let saved = try AgentSessions.savedRecords.decode(AgentSessions.Saved.self, from: Data(contentsOf: record)).value
        XCTAssertEqual(saved.snapshot.planMode, true)
        let current = try await sessions.handle(.read(session: session))
        XCTAssertEqual(current.revision, saved.snapshot.revision)
    }

    func testSaveSequenceKnowsTheLatestSave() {
        let saves = AgentSaveSequence(), first = SessionId(), second = SessionId()
        let a = saves.next(first), b = saves.next(first), c = saves.next(second)
        XCTAssertFalse(saves.isLatest(a, of: first))
        XCTAssertTrue(saves.isLatest(b, of: first))
        XCTAssertTrue(saves.isLatest(c, of: second))
    }

    // MARK: - Submission timeout (M3)

    /// A message's timeout starts once its checkpoint baseline is taken, so a slow
    /// repository doesn't fail the turn; a provider that never takes it still times out.
    func testTheSendTimeoutLeavesOutTheCheckpointBaseline() async throws {
        let root = try root(), repo = try GitTestRepo(commit: true), runtimes = HeldRuntimes()
        let tools = root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let gate = tools.appendingPathComponent("gate"), started = tools.appendingPathComponent("started")
        let git = try AgentCheckpointTests.git("""
            for a in "$@"; do
              if [ "$a" = write-tree ]; then touch '\(started.path)'; while [ ! -f '\(gate.path)' ]; do sleep 0.05; done; fi
            done
            """, in: tools)
        let sessions = try AgentSessions(root: root.appendingPathComponent("store"), projectDirectory: { _ in repo.path },
                                         submissionTimeout: 4, checkpoints: AgentCheckpointStore(git: git),
                                         factory: { _, _, _, callback in runtimes.make(callback) })
        defer { sessions.shutdown() }
        let session = SessionId()
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        let sending = Task { try await sessions.handle(.send(session: session, text: "Work", model: nil)) }
        try await waitUntil { FileManager.default.fileExists(atPath: started.path) }
        // Longer than the timeout, with the baseline still being taken. Once it is, the send
        // has the whole timeout, about twenty times what it needs, so a loaded machine running
        // many test processes can't fail it.
        try await Task.sleep(for: .milliseconds(4500))
        try Data().write(to: gate)
        let sent = try await sending.value
        XCTAssertEqual(sent.status, .working)
        XCTAssertEqual(runtimes.latest?.texts, ["Work"])
        XCTAssertFalse(sent.items.contains { $0.text.contains("timed out") })

        // The provider still has its time limit.
        runtimes.latest?.onSend = { try await Task.sleep(for: .seconds(30)) }
        runtimes.latest?.callback(.status(.idle))
        _ = try await waitFor(sessions, session) { $0.status == .idle }
        let hung = try await sessions.handle(.send(session: session, text: "Again", model: nil))
        XCTAssertEqual(hung.status, .failed)
        XCTAssertTrue(hung.items.contains { $0.text.contains("Agent submission timed out") })
    }

    // MARK: - Host callbacks (M2) and observation

    /// A callback set after the service opened learns the state it missed, and setting one
    /// while conversations change is safe.
    func testCallbacksSetLateLearnTheCurrentState() async throws {
        let root = try root(), session = SessionId()
        do {
            let service = try AgentRuntimeService(storageDirectory: root, home: root, projectDirectory: { _ in root })
            _ = try await service.handle(.create(session: session, project: ProjectId(), provider: .claude))
            service.shutdown()
        }
        let service = try AgentRuntimeService(storageDirectory: root, home: root, projectDirectory: { _ in root })
        defer { service.shutdown() }
        let revisions = Received<SessionId>(), activity = Received<SessionId>()
        service.changed = { session, _ in revisions.append(session) }
        service.activityChanged = { snapshot, _ in activity.append(snapshot.session) }
        try await waitUntil { revisions.all.contains(session) && activity.all.contains(session) }

        // Replaced from many threads while the conversation changes.
        DispatchQueue.concurrentPerform(iterations: 64) { index in
            service.changed = { session, _ in revisions.append(session) }
            if index.isMultiple(of: 8) { service.conversationDeleted = { _ in } }
        }
        _ = try await service.handle(.setPlan(session: session, enabled: true))
    }

    /// `snapshots` yields the conversation as it is, then each change.
    func testSnapshotsYieldTheConversationAndItsChanges() async throws {
        let root = try root(), session = SessionId()
        let service = try AgentRuntimeService(storageDirectory: root, home: root, projectDirectory: { _ in root })
        _ = try await service.handle(.create(session: session, project: ProjectId(), provider: .claude))
        var snapshots = service.snapshots(session: session).makeAsyncIterator()
        let opening = try await snapshots.next()
        let first = try XCTUnwrap(opening)
        XCTAssertNotEqual(first.planMode, true)
        _ = try await service.handle(.setPlan(session: session, enabled: true))
        var latest = first
        while latest.planMode != true {
            let next = try await snapshots.next()
            latest = try XCTUnwrap(next)
        }
        XCTAssertGreaterThan(latest.revision, first.revision)
        await service.shutdownInBackground()
        while try await snapshots.next() != nil {}

        do {
            for try await _ in service.snapshots(session: SessionId()) {}
            XCTFail("An unknown conversation must throw")
        } catch {}
    }

    /// `shutdownInBackground` releases the store for its next owner.
    func testShutdownInBackgroundReleasesTheStore() async throws {
        let root = try root()
        let service = try AgentRuntimeService(storageDirectory: root, home: root, projectDirectory: { _ in root })
        await service.shutdownInBackground()
        let next = try AgentRuntimeService(storageDirectory: root, home: root, projectDirectory: { _ in root })
        next.shutdown()
    }

    // MARK: - Frozen formats

    /// Stores saved by earlier versions, kept as they wrote them, still load whole: their
    /// transcript, turns, queue and its acceptance ledger. Add a store here whenever a
    /// release changes what is saved; never edit one.
    func testStoresSavedByEarlierVersionsStillLoad() async throws {
        let session = try XCTUnwrap(SessionId(string: "6b1f2a9e-3c4d-4e5f-8a7b-9c0d1e2f3a4b"))
        let fixtures = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        for version in ["Store-1.16"] {
            let root = try root().appendingPathComponent("store")
            try FileManager.default.copyItem(at: fixtures.appendingPathComponent(version), to: root)
            let record = try Data(contentsOf: root.appendingPathComponent("\(session).json"))
            XCTAssertTrue(try AgentSessions.savedRecords.decode(AgentSessions.Saved.self, from: record).repairs.isEmpty,
                          "\(version) reads without repairs")
            let runtimes = HeldRuntimes(), sessions = try open(root, runtimes)
            let loaded = try await sessions.handle(.read(session: session))
            XCTAssertEqual(loaded.project, ProjectId(string: "1a2b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c5d"), version)
            XCTAssertEqual(loaded.provider, .claude, version)
            XCTAssertEqual(loaded.providerSession, "0f6a3c1e-claude-session", version)
            XCTAssertEqual(loaded.status, .idle, version)
            XCTAssertEqual(loaded.accessMode, .fullAccess, version)
            XCTAssertEqual(loaded.items.map(\.kind), [.user, .assistant, .tool, .user, .notice], version)
            XCTAssertEqual(loaded.items[2].tool?.output, "README.md\n", version)
            XCTAssertEqual(loaded.turns?.map(\.outcome), [.completed, .interrupted], version)
            XCTAssertEqual(loaded.queuedPrompts?.map(\.text), ["Then summarize"], version)
            XCTAssertEqual(loaded.queuePaused, true, version)
            XCTAssertTrue(quarantined(root).isEmpty, version)
            // The ledger still knows the queued prompt: resending it queues nothing new, and
            // resuming delivers it.
            let resent = AgentPrompt(id: "7d8e9f0a-1b2c-4d3e-8f4a-5b6c7d8e9f0a", text: "Then summarize", model: nil, effort: nil,
                                     provider: .claude, planMode: false)
            let again = try await sessions.handle(.submit(session: session, prompt: resent))
            XCTAssertEqual(again.queuedPrompts?.count, 1, version)
            _ = try await sessions.handle(.resumeQueue(session: session))
            try await waitUntil { runtimes.latest?.texts == ["Then summarize"] }
            sessions.shutdown()
        }
    }

    // MARK: - Review fixes

    /// A record a newer build saved, of which no copy can be kept (a full disk, a read-only
    /// folder), isn't opened: saving it would lose what that build wrote, with nothing kept.
    func testANewerRecordWithoutAKeptCopyStaysUnopenedAndUnchanged() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        try await makeConversation(root, runtimes, session)
        try editRecord(root, session) { record in
            var snapshot = record["snapshot"] as? [String: Any] ?? [:]
            snapshot["accessMode"] = "readOnly"
            record["snapshot"] = snapshot
        }
        let file = root.appendingPathComponent("\(session).json")
        let original = try Data(contentsOf: file)
        // A file where the folder of kept records belongs: no copy can go there.
        try Data().write(to: root.appendingPathComponent(AgentQuarantine.folder))
        let sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        do {
            _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
            XCTFail("A conversation must not replace the record")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("newer version"), error.localizedDescription)
        }
        sessions.writer.sync {}
        XCTAssertEqual(try Data(contentsOf: file), original, "Nothing was saved over it")
    }

    /// A queue a newer build saved, of which no copy can be kept, refuses changes rather than
    /// saving over what that build wrote; the conversation itself still opens.
    func testANewerQueueWithoutAKeptCopyRefusesChanges() async throws {
        let session = try XCTUnwrap(SessionId(string: "6b1f2a9e-3c4d-4e5f-8a7b-9c0d1e2f3a4b"))
        let fixtures = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let root = try root().appendingPathComponent("store")
        try FileManager.default.copyItem(at: fixtures.appendingPathComponent("Store-1.16"), to: root)
        let ledger = root.appendingPathComponent("inbox/\(session).json")
        let newer = try String(contentsOf: ledger, encoding: .utf8).replacingOccurrences(of: "\"queued\"", with: "\"heldForLater\"")
        try Data(newer.utf8).write(to: ledger)
        try Data().write(to: root.appendingPathComponent(AgentQuarantine.folder))
        let runtimes = HeldRuntimes(), sessions = try open(root, runtimes)
        defer { sessions.shutdown() }
        let loaded = try await sessions.handle(.read(session: session))
        XCTAssertTrue(loaded.items.contains { $0.text.contains("couldn't be kept") }, "\(loaded.items.map(\.text))")
        do {
            _ = try await sessions.handle(.submit(session: session, prompt: prompt("Another")))
            XCTFail("The queue must not change")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Queue storage is unavailable"), error.localizedDescription)
        }
        sessions.writer.sync {}
        XCTAssertEqual(try String(contentsOf: ledger, encoding: .utf8), newer, "The ledger is left as the newer build saved it")
    }

    /// A title the provider gives its conversation is kept on it, even when it comes before
    /// the provider names its session, and survives reopening the store.
    func testAProviderTitleIsKeptWithTheConversation() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        var sessions: AgentSessions? = try open(root, runtimes)
        _ = try await sessions?.handle(.create(session: session, project: ProjectId(), provider: .openCode))
        _ = try await sessions?.handle(.send(session: session, text: "Fix the build", model: nil))
        try await waitUntil { runtimes.latest != nil }
        runtimes.latest?.callback(.sessionTitle("Repair the CI build"))
        let titled = try await waitFor(sessions, session) { $0.providerTitle == "Repair the CI build" }
        XCTAssertNil(titled.providerSession, "It came before the provider named its session")
        runtimes.latest?.callback(.status(.idle))
        _ = try await waitFor(sessions, session) { $0.status == .idle }
        sessions?.shutdown()
        sessions = nil

        let reopened = try open(root, HeldRuntimes())
        defer { reopened.shutdown() }
        let loaded = try await reopened.handle(.read(session: session))
        XCTAssertEqual(loaded.providerTitle, "Repair the CI build")
    }

    /// An idle provider whose process group still runs processes it started, such as a dev
    /// server, isn't retired, since that would end them; it is once they have ended.
    func testAnIdleProviderRunningOtherProcessesIsRetiredOnlyOnceTheyEnd() async throws {
        let root = try root(), runtimes = HeldRuntimes(), session = SessionId()
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path }, idleRuntimeTimeout: 0.1,
                                         factory: { _, _, _, callback in runtimes.make(callback) })
        sessions.capturesCheckpoints = false
        defer { sessions.shutdown() }
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        _ = try await sessions.handle(.send(session: session, text: "Start the dev server", model: nil))
        try await waitUntil { runtimes.latest != nil }
        let runtime = try XCTUnwrap(runtimes.latest)
        runtime.keepsOtherProcesses = true
        runtime.callback(.providerSession("provider-1"))
        runtime.callback(.status(.idle))
        _ = try await waitFor(sessions, session) { $0.status == .idle && $0.providerSession == "provider-1" }
        // Ten idle spells: long enough to have retired it many times over.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(runtime.stopped, 0, "The dev server it started keeps running")

        runtime.keepsOtherProcesses = false
        try await waitUntil { runtime.stopped > 0 }
    }

    // MARK: - Helpers

    private func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("agentkit-persistence-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func open(_ root: URL, _ runtimes: HeldRuntimes) throws -> AgentSessions {
        let sessions = try AgentSessions(root: root, projectDirectory: { _ in root.path },
                                         factory: { _, _, _, callback in runtimes.make(callback) })
        sessions.capturesCheckpoints = false
        return sessions
    }

    private func makeConversation(_ root: URL, _ runtimes: HeldRuntimes, _ session: SessionId) async throws {
        let sessions = try open(root, runtimes)
        _ = try await sessions.handle(.create(session: session, project: ProjectId(), provider: .claude))
        sessions.shutdown()
    }

    private func prompt(_ text: String) -> AgentPrompt {
        AgentPrompt(text: text, model: nil, effort: nil, provider: .claude, planMode: false)
    }

    /// Rewrites a saved conversation record's JSON, as another build might have saved it.
    private func editRecord(_ root: URL, _ session: SessionId, _ edit: (inout [String: Any]) throws -> Void) throws {
        let file = root.appendingPathComponent("\(session).json")
        var record = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        try edit(&record)
        try JSONSerialization.data(withJSONObject: record).write(to: file)
    }

    private func quarantined(_ root: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(AgentQuarantine.folder),
                                                      includingPropertiesForKeys: nil)) ?? []
    }

    private func waitFor(_ sessions: AgentSessions?, _ session: SessionId,
                         until predicate: (AgentChatSnapshot) -> Bool) async throws -> AgentChatSnapshot {
        // Only bounds a hang: it returns as soon as the conversation gets there.
        let deadline = Date().addingTimeInterval(30)
        while true {
            let read = try await sessions?.handle(.read(session: session))
            let snapshot = try XCTUnwrap(read)
            if predicate(snapshot) { return snapshot }
            guard Date() < deadline else { throw AgentRuntimeError("The conversation never got there") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitUntil(_ timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
