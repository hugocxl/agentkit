import AgentCore
import Darwin
import Foundation
import XCTest
@testable import AgentRuntime

/// Replays a provider session through the real runtime and conversation state machine,
/// against a scripted stand-in for the provider's process: no CLI, no account, no network.
///
/// A scenario is a JSON-lines file in the format `AgentSessionRecording` writes, so a real
/// recording can become a fixture, plus lines the runtime can't record: what the host does,
/// what to wait for, and the outcome to expect. Each line is one of:
///
/// - `{"agentkitRecording":1,"provider":"claude",...}`: the header, naming the provider.
/// - `{"d":"launch","argumentsInclude":["--resume","S"]}`: the next provider process starts,
///   with these arguments among its own.
/// - `{"d":"out","line":"<json>"}` or `{"d":"out","match":{...}}`: the next line AgentKit
///   writes. A recorded `line` matches on its kind (`type`, `method`, request subtype,
///   approval behaviour); `match` is a subset the line must contain. Request ids, follow-up
///   uuids and approval ids are bound to the ones AgentKit really used, and replaced in
///   every later provider line, so a recording replays whatever ids this run picks.
///   A hand-written step may give the line as an object, `"json":{...}`, and may add
///   `"contains":[...]`, text the line must hold, and `"excludes":[...]`, text it must not.
/// - `{"d":"in","line":"<json>"}` (or `"json":{...}`, or `"b64"` for bytes that aren't
///   UTF-8): a provider line. `"pad":n` replaces `%PAD%` in `line` with n letters, and
///   `%FOLDER%` stands for the conversation's project folder.
/// - `{"d":"chunk","text":"..."}` (or `"b64"`): raw provider bytes, with no newline added,
///   to split lines across reads.
/// - `{"d":"err","text":"..."}`: the provider's standard error, written when it exits.
/// - `{"d":"exit","code":1}`: the provider process exits.
/// - `{"host":"send","text":"..."}`, `{"host":"submit","text":"..."}` (through the queue),
///   `{"host":"approve","allow":false,"reason":"..."}`, `{"host":"interrupt"}`,
///   `{"host":"resumeQueue"}`, `{"host":"setAccess","mode":"fullAccess"}`,
///   `{"host":"alwaysAllow"}`: what the person does. `{"host":"policy","name":"offline"}`
///   (or `"name":null`) sets the host's permission policy to one the test named, as a host
///   assigns `permissionPolicy` while conversations run. Actions run without waiting for
///   their answer; `{"await":...}` waits for what they caused.
/// - `{"await":{...}}`: waits until the conversation satisfies the conditions (as `expect`).
/// - `{"expect":{...}}`: the outcome: waited for, then asserted.
///
/// Timings (`"t"`) are ignored: the order of the lines is the order of events, and every wait
/// is for a condition, never for time.
final class AgentReplay: @unchecked Sendable {
    struct Failure: Error, CustomStringConvertible { var description: String }

    let name: String
    private(set) var provider: AgentChatProvider = .claude
    private var steps: [[String: Any]] = []
    private let peer: ReplayPeer
    private var connection: ReplayConnection?
    private var launches = 0
    /// Recorded ids by the ones AgentKit used, applied to every later provider line.
    private var bound: [String: Any] = [:]
    private let hostErrors = AgentLocked<[String]>([])
    /// The host's policy now, as the service's own source reads it at each use.
    private let policy = AgentLocked<AgentPermissionPolicy?>(nil)
    private var policies: [String: AgentPermissionPolicy] = [:]
    let session = SessionId()
    let project = ProjectId()
    private(set) var sessions: AgentSessions?
    let root: URL
    let folder: URL
    /// How long any one wait may take; far above what a step needs, as waits end once their
    /// condition holds and a loaded machine running many test processes can stall for seconds.
    var timeout: TimeInterval = 30

    /// The scenario of fixture `Replays/<name>.agentrec.jsonl`.
    convenience init(_ name: String) throws {
        let fixtures = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let file = fixtures.appendingPathComponent("Replays/\(name).agentrec.jsonl")
        try self.init(name, text: try String(contentsOf: file, encoding: .utf8))
    }

    /// The scenario `text` holds, such as a recording with host actions added.
    init(_ name: String, text: String) throws {
        self.name = name
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard !line.hasPrefix("//") else { continue }
            guard let step = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
                throw Failure(description: "\(name): not a JSON object: \(line)")
            }
            if step["agentkitRecording"] != nil {
                provider = AgentChatProvider(rawValue: step["provider"] as? String ?? "") ?? .claude
            } else {
                steps.append(step)
            }
        }
        root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-replay-" + UUID().uuidString)
        folder = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        peer = try ReplayPeer(directory: root.appendingPathComponent("peer", isDirectory: true))
    }

    /// Runs the scenario to its end, then checks its expected outcome; returns the conversation.
    @discardableResult
    func run(policy: AgentPermissionPolicy? = nil, policies: [String: AgentPermissionPolicy] = [:],
             recording: AgentSessionRecording? = nil,
             configure: (AgentSessions) -> Void = { _ in }) async throws -> AgentChatSnapshot {
        let peer = peer
        self.policy.value = policy
        self.policies = policies
        let sessions = try AgentSessions(root: root.appendingPathComponent("store"), projectDirectory: { [folder] _ in folder.path },
                                         submissionTimeout: timeout, interruptTimeout: timeout, idleRuntimeTimeout: 0,
                                         factory: { provider, directory, resume, callback -> any AgentSessionRuntime in
            if provider.spec.wire == .acp {
                let runtime = AcpAgentRuntime(provider: provider, directory: directory, resumeSession: resume, launch: peer.launch([]),
                                              requestTimeout: 10, onEvent: callback)
                // A retry follows at once; the order of events is what a scenario checks.
                runtime.promptRetryDelays = [0.01, 0.01]
                return runtime
            }
            return AgentRuntime(provider: provider, directory: directory, resumeSession: resume, launchBuilder: { peer.launch($0) },
                               requestTimeout: 10, onEvent: callback)
        })
        sessions.capturesCheckpoints = false
        // Auto, where commands and edits ask; a scenario sets another with `setAccess`.
        sessions.defaultAccess = .standard
        let current = self.policy
        sessions.launchContext = { _, _ in
            var launch = AgentLaunch()
            launch.policySource = AgentPolicySource { current.value }
            launch.recording = recording
            return launch
        }
        configure(sessions)
        self.sessions = sessions
        _ = try await sessions.handle(.create(session: session, project: project, provider: provider))
        var expected: [String: Any]?
        for (index, step) in steps.enumerated() {
            do {
                if let expect = step["expect"] as? [String: Any] { expected = expect; continue }
                try await perform(step)
            } catch {
                throw Failure(description: "\(name) step \(index + 1) \(Self.describe(step)): \(error)")
            }
        }
        let snapshot = try await settle(expected ?? [:], what: "expected outcome")
        return snapshot
    }

    /// Stops everything the replay started; call once it ran.
    func finish() {
        sessions?.shutdown()
        connection?.close()
        peer.close()
        try? FileManager.default.removeItem(at: root)
    }

    /// The conversation now.
    func snapshot() async throws -> AgentChatSnapshot {
        guard let sessions else { throw Failure(description: "The replay hasn't started.") }
        return try await sessions.handle(.read(session: session))
    }

    var launchCount: Int { launches }
    var arguments: [[String]] { peer.arguments }

    // MARK: Steps

    private func perform(_ step: [String: Any]) async throws {
        if let action = step["host"] as? String { return try await host(action, step) }
        if let conditions = step["await"] as? [String: Any] { _ = try await settle(conditions, what: "await"); return }
        switch step["d"] as? String {
        case "launch":
            connection?.close()
            launches += 1
            let next = try await peer.connect(launches, timeout: timeout)
            connection = next
            for argument in step["argumentsInclude"] as? [String] ?? [] where !next.arguments.contains(argument) {
                throw Failure(description: "launch \(launches) lacks \(argument): \(next.arguments)")
            }
        case "out":
            let line = try await current().nextLine(timeout: timeout)
            guard let line else { throw Failure(description: "AgentKit closed the provider's input instead of writing a line") }
            try match(line, step)
        case "in":
            if let b64 = step["b64"] as? String, let data = Data(base64Encoded: b64) {
                try current().write(data + Data([10]))
            } else if let object = step["json"] {
                let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
                try current().write(Data(substitute(String(decoding: data, as: UTF8.self)).utf8) + Data([10]))
            } else {
                var text = try XCTUnwrap(step["line"] as? String)
                // A huge line, without a huge fixture.
                if let pad = step["pad"] as? Int { text = text.replacingOccurrences(of: "%PAD%", with: String(repeating: "a", count: pad)) }
                try current().write(Data(substitute(text).utf8) + Data([10]))
            }
        case "chunk":
            if let b64 = step["b64"] as? String, let data = Data(base64Encoded: b64) { try current().write(data) }
            else { try current().write(Data(try XCTUnwrap(step["text"] as? String).utf8)) }
        case "err":
            try current().appendError(step["text"] as? String ?? "")
        case "exit":
            try current().exit(Int32(step["code"] as? Int ?? 0))
        case "eof":
            // AgentKit closes the provider's input: it stops the process.
            if let line = try await current().nextLine(timeout: timeout) {
                throw Failure(description: "expected the input to close, AgentKit wrote \(String(decoding: line.prefix(300), as: UTF8.self))")
            }
        case "truncated", nil:
            break
        case let other?:
            throw Failure(description: "Unknown step \(other)")
        }
    }

    private func current() throws -> ReplayConnection {
        guard let connection else { throw Failure(description: "No provider process; add a launch step") }
        return connection
    }

    private func host(_ action: String, _ step: [String: Any]) async throws {
        guard let sessions else { return }
        let session = session
        let request: AgentChatRequest
        switch action {
        case "send":
            request = .send(session: session, text: step["text"] as? String ?? "", model: nil)
        case "approve":
            let snapshot = try await sessions.handle(.read(session: session))
            guard let pending = snapshot.items.last(where: { $0.kind == .approval && !$0.isComplete }) else {
                throw Failure(description: "No approval is pending")
            }
            request = .approve(session: session, request: pending.id, allow: step["allow"] as? Bool ?? true,
                               reason: step["reason"] as? String)
        case "alwaysAllow":
            let snapshot = try await sessions.handle(.read(session: session))
            guard let pending = snapshot.items.last(where: { $0.kind == .approval && !$0.isComplete }) else {
                throw Failure(description: "No approval is pending")
            }
            request = .approve(session: session, request: pending.id, allow: true, always: true)
        case "decideKind":
            // The pending request's first decision of the kind named, as offered.
            let snapshot = try await sessions.handle(.read(session: session))
            let kind = AgentApprovalDecision.Kind(rawValue: step["kind"] as? String ?? "")
            guard let pending = snapshot.items.last(where: { $0.kind == .approval && !$0.isComplete }),
                  let decision = pending.interaction?.decisions.first(where: { $0.kind == kind }) else {
                throw Failure(description: "No \(kind.rawValue) decision is offered")
            }
            request = .decide(session: session, request: pending.id, decision: decision.id)
        case "decideStanding":
            // The pending request's first standing allow, “for the session” or “always”, as offered.
            let snapshot = try await sessions.handle(.read(session: session))
            guard let pending = snapshot.items.last(where: { $0.kind == .approval && !$0.isComplete }),
                  let decision = pending.interaction?.decisions.first(where: { $0.kind == .allowSession || $0.kind == .allowAlways }) else {
                throw Failure(description: "No standing allow is offered")
            }
            request = .decide(session: session, request: pending.id, decision: decision.id)
        case "policy":
            let name = step["name"] as? String
            guard name == nil || policies[name ?? ""] != nil else { throw Failure(description: "No policy named \(name ?? "")") }
            policy.value = name.flatMap { policies[$0] }
            // As `AgentRuntimeService.permissionPolicy` tells running providers.
            if policy.value != nil { sessions.permissionPolicyChanged() }
            return
        case "submit":
            // A prompt for the queue, which waits while the agent works.
            request = .submit(session: session, prompt: AgentPrompt(text: step["text"] as? String ?? "", model: nil, effort: nil,
                                                                    provider: provider, planMode: false))
        case "interrupt":
            request = .interrupt(session: session)
        case "resumeQueue":
            request = .resumeQueue(session: session)
        case "close":
            request = .close(session: session)
        case "nativeMode":
            // Not a request a transport carries: the service's own method.
            let mode = (step["mode"] as? String).map(AgentNativePermissionMode.init(rawValue:))
            _ = try await sessions.setNativePermissionMode(mode, session: session)
            return
        case "setAccess":
            request = .setAccess(session: session, mode: AgentAccessMode(rawValue: step["mode"] as? String ?? "") ?? .standard)
        default:
            throw Failure(description: "Unknown host action \(action)")
        }
        let errors = hostErrors
        Task {
            do { _ = try await sessions.handle(request) }
            catch { errors.withValue { $0.append("\(action): \(error.localizedDescription)") } }
        }
    }

    // MARK: Matching host lines

    /// Key paths that say what a host line is.
    private static let kinds: [[String]] = [["type"], ["method"], ["request", "subtype"], ["response", "subtype"],
                                             ["response", "response", "behavior"], ["result", "outcome", "outcome"],
                                             ["result", "decision"]]
    /// Key paths of ids AgentKit picks, which later provider lines answer.
    private static let ids: [[String]] = [["request_id"], ["id"], ["uuid"], ["response", "request_id"]]

    private func match(_ data: Data, _ step: [String: Any]) throws {
        guard let actual = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(description: "AgentKit wrote a line that isn't a JSON object: \(String(decoding: data, as: UTF8.self))")
        }
        let shown = String(decoding: data.prefix(600), as: UTF8.self)
        let raw = String(decoding: data, as: UTF8.self)
        for needle in step["contains"] as? [String] ?? [] where !raw.contains(needle) {
            throw Failure(description: "expected a line saying “\(needle)”, AgentKit wrote \(shown)")
        }
        for needle in step["excludes"] as? [String] ?? [] where raw.contains(needle) {
            throw Failure(description: "expected a line without “\(needle)”, AgentKit wrote \(shown)")
        }
        if let subset = step["match"] as? [String: Any] {
            guard Self.contains(actual, subset) else {
                throw Failure(description: "expected a line containing \(Self.json(subset)), AgentKit wrote \(shown)")
            }
            return bind(recorded: subset, actual: actual)
        }
        let recordedObject = try step["json"] ?? JSONSerialization.jsonObject(with: Data(try XCTUnwrap(step["line"] as? String).utf8))
        guard let recorded = recordedObject as? [String: Any] else {
            throw Failure(description: "The recorded line isn't a JSON object")
        }
        for path in Self.kinds {
            guard let want = Self.value(recorded, path) else { continue }
            guard let got = Self.value(actual, path), Self.same(want, got) else {
                throw Failure(description: "expected \(path.joined(separator: ".")) \(want), AgentKit wrote \(shown)")
            }
        }
        bind(recorded: recorded, actual: actual)
    }

    private func bind(recorded: [String: Any], actual: [String: Any]) {
        for path in Self.ids {
            guard let want = Self.value(recorded, path), let got = Self.value(actual, path) else { continue }
            bound[Self.key(want)] = got
        }
    }

    /// `text` with every recorded id AgentKit bound replaced by the one it used.
    private func substitute(_ text: String) -> String {
        // `%FOLDER%` is the project folder, which each run makes anew.
        let text = text.replacingOccurrences(of: "%FOLDER%", with: folder.path)
        guard !bound.isEmpty, var object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return text }
        for path in Self.ids {
            guard let value = Self.value(object, path), let replacement = bound[Self.key(value)] else { continue }
            Self.set(&object, path, replacement)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return text }
        return String(decoding: data, as: UTF8.self)
    }

    private static func key(_ value: Any) -> String { "\(type(of: value) == NSNumber.self ? "n" : "s"):\(value)" }

    private static func value(_ object: [String: Any], _ path: [String]) -> Any? {
        var current: Any? = object
        for key in path { current = (current as? [String: Any])?[key] }
        return current is NSNull ? nil : current
    }

    private static func set(_ object: inout [String: Any], _ path: [String], _ value: Any) {
        guard let first = path.first else { return }
        if path.count == 1 { object[first] = value; return }
        guard var inner = object[first] as? [String: Any] else { return }
        set(&inner, Array(path.dropFirst()), value)
        object[first] = inner
    }

    private static func same(_ a: Any, _ b: Any) -> Bool {
        if let a = a as? String, let b = b as? String { return a == b }
        if let a = a as? NSNumber, let b = b as? NSNumber { return a == b }
        return "\(a)" == "\(b)"
    }

    private static func contains(_ actual: Any, _ subset: Any) -> Bool {
        if let subset = subset as? [String: Any] {
            guard let actual = actual as? [String: Any] else { return false }
            return subset.allSatisfy { key, value in actual[key].map { contains($0, value) } ?? false }
        }
        if let subset = subset as? [Any] {
            guard let actual = actual as? [Any], actual.count == subset.count else { return false }
            return zip(actual, subset).allSatisfy { contains($0, $1) }
        }
        return same(actual, subset)
    }

    private static func json(_ value: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    }

    private static func describe(_ step: [String: Any]) -> String { String(json(step).prefix(200)) }

    // MARK: Conditions

    /// Waits until the conversation satisfies `conditions`, then returns it; throws with what
    /// still differs when it doesn't in time.
    private func settle(_ conditions: [String: Any], what: String) async throws -> AgentChatSnapshot {
        let deadline = Date().addingTimeInterval(timeout)
        var problems: [String] = []
        var snapshot = try await self.snapshot()
        while true {
            problems = check(snapshot, conditions)
            if problems.isEmpty { return snapshot }
            guard Date() < deadline else { break }
            try await Task.sleep(for: .milliseconds(10))
            snapshot = try await self.snapshot()
        }
        let items = snapshot.items.map { "\($0.kind.rawValue)[\($0.isComplete ? "done" : "open")]: \($0.text.prefix(120))" }
        throw Failure(description: "\(name): \(what) not reached: \(problems.joined(separator: "; "))\n"
                      + "status \(snapshot.status.rawValue), host errors \(hostErrors.value), items:\n  " + items.joined(separator: "\n  "))
    }

    /// Everything an item says: its text, its detail and its tool's output.
    private static func words(_ item: AgentChatItem) -> String {
        [item.text, item.detail ?? "", item.tool?.output ?? ""].joined(separator: "\n")
    }

    private func check(_ snapshot: AgentChatSnapshot, _ conditions: [String: Any]) -> [String] {
        var problems: [String] = []
        let items = snapshot.items
        func texts(_ kind: AgentChatItem.Kind) -> [String] { items.filter { $0.kind == kind }.map(\.text) }
        for (key, value) in conditions {
            switch key {
            case "status":
                if snapshot.status.rawValue != value as? String { problems.append("status is \(snapshot.status.rawValue), not \(value)") }
            case "assistant":
                let want = value as? [String] ?? []
                let got = texts(.assistant).filter { !$0.isEmpty }
                if got != want { problems.append("assistant texts are \(got), not \(want)") }
            case "kinds":
                let got = items.map(\.kind.rawValue)
                if got != value as? [String] ?? [] { problems.append("item kinds are \(got), not \(value)") }
            case "user":
                let got = texts(.user)
                if got != value as? [String] ?? [] { problems.append("user texts are \(got), not \(value)") }
            case "noticesInclude":
                for wanted in value as? [String] ?? [] where !texts(.notice).contains(where: { $0.contains(wanted) }) {
                    problems.append("no notice says “\(wanted)”: \(texts(.notice))")
                }
            case "noticesExclude":
                for unwanted in value as? [String] ?? [] where texts(.notice).contains(where: { $0.contains(unwanted) }) {
                    problems.append("a notice says “\(unwanted)”")
                }
            case "approvals":
                let got = texts(.approval)
                if got != value as? [String] ?? [] { problems.append("approval texts are \(got), not \(value)") }
            case "approvalPending":
                let pending = items.contains { $0.kind == .approval && !$0.isComplete }
                if pending != (value as? Bool ?? true) { problems.append(pending ? "an approval is pending" : "no approval is pending") }
            case "failures":
                let got = items.compactMap(\.failure?.kind.rawValue)
                if got != value as? [String] ?? [] { problems.append("failure kinds are \(got), not \(value)") }
            case "toolsComplete":
                if items.contains(where: { $0.kind == .tool && !$0.isComplete }) == (value as? Bool ?? true) {
                    problems.append("tool items aren't all \((value as? Bool ?? true) ? "complete" : "open")")
                }
            case "tools":
                let got = items.filter { $0.kind == .tool }.map { "\($0.text):\($0.isComplete ? "done" : "open")" }
                if got != value as? [String] ?? [] { problems.append("tools are \(got), not \(value)") }
            case "queued":
                let count = snapshot.queuedPrompts?.count ?? 0
                if count != value as? Int { problems.append("\(count) prompts queued, not \(value)") }
            case "providerSession":
                if snapshot.providerSession != value as? String { problems.append("provider session is \(snapshot.providerSession ?? "nil")") }
            case "launches":
                if launches != value as? Int { problems.append("\(launches) launches, not \(value)") }
            case "activity":
                let got = snapshot.activity?.kind.rawValue
                if got != value as? String { problems.append("activity is \(got ?? "nil"), not \(value)") }
            case "activityAttempt":
                if snapshot.activity?.attempt != value as? Int { problems.append("activity attempt is \(snapshot.activity?.attempt.map(String.init) ?? "nil")") }
            case "hostErrors":
                let count = hostErrors.value.count
                if count != value as? Int { problems.append("\(count) host requests failed (\(hostErrors.value)), not \(value)") }
            case "subagents":
                let got = (snapshot.subagents ?? []).map { "\($0.description):\($0.status.rawValue)" }
                if got != value as? [String] ?? [] { problems.append("agents are \(got), not \(value)") }
            case "itemsInclude":
                for wanted in value as? [String] ?? [] where !items.contains(where: { Self.words($0).contains(wanted) }) {
                    problems.append("no item says “\(wanted)”")
                }
            case "itemsExclude":
                for unwanted in value as? [String] ?? [] where items.contains(where: { Self.words($0).contains(unwanted) }) {
                    problems.append("an item says “\(unwanted)”")
                }
            case "nativeMode":
                let got = snapshot.nativePermissionMode?.rawValue
                if got != value as? String { problems.append("native mode is \(got ?? "nil"), not \(value)") }
            case "assistantLengths":
                let got = items.filter { $0.kind == .assistant }.map(\.text.utf8.count)
                if got != value as? [Int] ?? [] { problems.append("assistant text lengths are \(got), not \(value)") }
            default:
                problems.append("unknown condition \(key)")
            }
        }
        return problems
    }
}

/// The provider's stand-in: a shell bridge per launch that copies its input to one FIFO and
/// a second FIFO to its output, so the test, on the other ends, plays the provider.
final class ReplayPeer: @unchecked Sendable {
    let directory: URL
    private let bridge: URL
    static let maxLaunches = 6

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        bridge = directory.appendingPathComponent("bridge.sh")
        let script = """
        #!/bin/sh
        dir="$1"; shift
        n=1
        while [ -e "$dir/args-$n" ]; do n=$((n+1)); done
        printf '%s\\n' "$@" > "$dir/args-$n.tmp"
        mv "$dir/args-$n.tmp" "$dir/args-$n"
        # A background command reads /dev/null unless its input is named.
        exec 3<&0
        cat <&3 > "$dir/up-$n" &
        cat < "$dir/down-$n"
        [ -f "$dir/stderr-$n" ] && cat "$dir/stderr-$n" >&2
        code=$(cat "$dir/exit-$n" 2>/dev/null || echo 0)
        exit "$code"
        """
        try script.write(to: bridge, atomically: true, encoding: .utf8)
        for n in 1...Self.maxLaunches {
            for name in ["up-\(n)", "down-\(n)"] {
                guard mkfifo(directory.appendingPathComponent(name).path, 0o600) == 0 else {
                    throw AgentReplay.Failure(description: "mkfifo failed: \(String(cString: strerror(errno)))")
                }
            }
        }
    }

    func launch(_ arguments: [String]) -> AgentProcess.Launch {
        .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [bridge.path, directory.path] + arguments,
              environment: ["PATH": "/usr/bin:/bin"])
    }

    /// Every launch's arguments so far.
    var arguments: [[String]] {
        (1...Self.maxLaunches).compactMap { n in
            (try? String(contentsOf: directory.appendingPathComponent("args-\(n)"), encoding: .utf8))
                .map { $0.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init) }
        }
    }

    /// Waits for launch `n` and connects to it.
    func connect(_ n: Int, timeout: TimeInterval) async throws -> ReplayConnection {
        guard n <= Self.maxLaunches else { throw AgentReplay.Failure(description: "More than \(Self.maxLaunches) launches") }
        let args = directory.appendingPathComponent("args-\(n)")
        let deadline = Date().addingTimeInterval(timeout)
        while !FileManager.default.fileExists(atPath: args.path) {
            guard Date() < deadline else { throw AgentReplay.Failure(description: "AgentKit never launched provider process \(n)") }
            try await Task.sleep(for: .milliseconds(5))
        }
        let arguments = (try String(contentsOf: args, encoding: .utf8)).split(separator: "\n").map(String.init)
        // Both ends are opened on threads of their own: a FIFO's open waits for its peer.
        let up = Self.open(directory.appendingPathComponent("up-\(n)").path, O_RDONLY)
        let down = Self.open(directory.appendingPathComponent("down-\(n)").path, O_WRONLY)
        let input = try await up.value(until: deadline), output = try await down.value(until: deadline)
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        return ReplayConnection(index: n, directory: directory, input: input, output: output, arguments: arguments)
    }

    private static func open(_ path: String, _ flags: Int32) -> ReplayResult<Int32> {
        let result = ReplayResult<Int32>()
        Thread.detachNewThread {
            let descriptor = Darwin.open(path, flags)
            result.set(descriptor >= 0 ? .success(descriptor) : .failure(AgentReplay.Failure(description: "open \(path): \(String(cString: strerror(errno)))")))
        }
        return result
    }

    func close() {}
}

/// A value another thread delivers, waited for until a deadline.
final class ReplayResult<Value: Sendable>: @unchecked Sendable {
    private let state = AgentLocked<Result<Value, Error>?>(nil)
    func set(_ result: Result<Value, Error>) { state.value = result }
    func value(until deadline: Date) async throws -> Value {
        while true {
            if let result = state.value { return try result.get() }
            guard Date() < deadline else { throw AgentReplay.Failure(description: "Timed out waiting for the provider's pipes") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// One launch of the stand-in: the lines AgentKit writes, and the provider's output.
final class ReplayConnection: @unchecked Sendable {
    let index: Int
    let arguments: [String]
    private let directory: URL
    private let input: Int32
    private let output: Int32
    private let state = AgentLocked<(lines: [Data], ended: Bool)>(([], false))
    private let closed = AgentLocked(false)

    init(index: Int, directory: URL, input: Int32, output: Int32, arguments: [String]) {
        self.index = index; self.directory = directory; self.input = input; self.output = output; self.arguments = arguments
        let state = state
        Thread.detachNewThread {
            var buffer = Data()
            var bytes = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = read(input, &bytes, bytes.count)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                buffer.append(contentsOf: bytes.prefix(count))
                while let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                    state.withValue { $0.lines.append(line) }
                }
            }
            Darwin.close(input)
            state.withValue { $0.ended = true }
        }
    }

    /// The next line AgentKit wrote, or nil once it closed the provider's input.
    func nextLine(timeout: TimeInterval) async throws -> Data? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let next: Data?? = state.withValue { state in
                if !state.lines.isEmpty { return .some(state.lines.removeFirst()) }
                return state.ended ? .some(nil) : .none
            }
            if let next { return next }
            guard Date() < deadline else { throw AgentReplay.Failure(description: "AgentKit wrote nothing more to provider process \(index)") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    func write(_ data: Data) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(output, base.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw AgentReplay.Failure(description: "The provider's output closed: \(String(cString: strerror(errno)))") }
                offset += count
            }
        }
    }

    func appendError(_ text: String) throws {
        let file = directory.appendingPathComponent("stderr-\(index)")
        let existing = (try? Data(contentsOf: file)) ?? Data()
        try (existing + Data(text.utf8)).write(to: file)
    }

    /// Ends the process with `code` once its output closes.
    func exit(_ code: Int32) throws {
        try "\(code)\n".write(to: directory.appendingPathComponent("exit-\(index)"), atomically: true, encoding: .utf8)
        close()
    }

    func close() {
        guard closed.withValue({ closed -> Bool in defer { closed = true }; return !closed }) else { return }
        Darwin.close(output)
    }
}
