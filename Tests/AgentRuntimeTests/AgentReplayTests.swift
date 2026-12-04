import AgentCore
import Foundation
import XCTest
@testable import AgentRuntime

/// Provider sessions replayed through the runtime and the conversation state machine against
/// a scripted provider process: each scenario is a fixture in `Fixtures/Replays` with its
/// expected outcome. See `AgentReplay` for the format.
final class AgentReplayTests: XCTestCase {
    /// Replays `name` and returns it, finished at teardown.
    @discardableResult
    private func replay(_ name: String, policy: AgentPermissionPolicy? = nil) async throws -> (AgentReplay, AgentChatSnapshot) {
        let replay = try AgentReplay(name)
        addTeardownBlock { replay.finish() }
        let snapshot = try await replay.run(policy: policy)
        return (replay, snapshot)
    }

    func testClaudeNormalTurn() async throws { try await replay("claude-normal-turn") }
    func testClaudeApprovalAllowed() async throws { try await replay("claude-approval-allow") }
    func testClaudeApprovalDeniedWithAReason() async throws { try await replay("claude-approval-deny") }
    func testClaudeInterruptMidToolThenLateFrames() async throws { try await replay("claude-interrupt-mid-tool") }
    func testClaudeFollowUpWhileRunningJoinsTheTurn() async throws { try await replay("claude-followup-while-running") }
    func testClaudeTurnErrorsKeepTheProcessForTheNextTurn() async throws { try await replay("claude-error-then-success") }
    func testClaudeCrashMidTurnThenResume() async throws {
        let (replay, snapshot) = try await replay("claude-crash-then-resume")
        XCTAssertFalse(snapshot.items.contains { ($0.text + ($0.detail ?? "")).contains("sk-ant-api03") }, "stderr is redacted")
        XCTAssertEqual(replay.launchCount, 2)
    }
    func testClaudeMissingSessionContinuesInAHandoff() async throws { try await replay("claude-missing-session-handoff") }
    func testClaudeApiRetryProgress() async throws { try await replay("claude-api-retry") }
    func testClaudeDamagedOutputDoesNotEndTheSession() async throws { try await replay("claude-damaged-output") }
    func testClaudeBackgroundAgentLifecycle() async throws { try await replay("claude-background-agent") }
    func testClaudeCompaction() async throws { try await replay("claude-compaction") }
    func testClaudeNativePermissionModesAndARefusedOne() async throws {
        let (replay, _) = try await replay("claude-native-permission-mode")
        // Kept with the conversation, apart from the access mode older readers know.
        let saved = try JSONEncoder().encode(try await replay.snapshot())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        XCTAssertEqual(object["accessMode"] as? String, "standard")
        let cleared = try await replay.sessions?.setNativePermissionMode(nil, session: replay.session)
        XCTAssertNil(cleared?.nativePermissionMode)
    }

    func testANativeModeIsKeptApartAndReadByOlderAndNewerBuilds() throws {
        var snapshot = AgentChatSnapshot(session: SessionId(), project: ProjectId(), provider: .claude)
        snapshot.nativePermissionMode = .acceptEdits
        let data = try JSONEncoder().encode(snapshot)
        XCTAssertEqual(try JSONDecoder().decode(AgentChatSnapshot.self, from: data).nativePermissionMode, .acceptEdits)
        // A mode a newer build adds round-trips; a record without one has none.
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\"acceptEdits\"", with: "\"reviewEverything\"")
        XCTAssertEqual(try JSONDecoder().decode(AgentChatSnapshot.self, from: Data(newer.utf8)).nativePermissionMode?.rawValue, "reviewEverything")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "nativePermissionMode")
        XCTAssertNil(try JSONDecoder().decode(AgentChatSnapshot.self, from: JSONSerialization.data(withJSONObject: object)).nativePermissionMode)
        XCTAssertEqual(AgentNativePermissionMode.available(for: .codex), [])
    }

    func testCodexApprovalThenFailedTurnKeepsTheProcess() async throws { try await replay("codex-approval-then-failed-turn") }

    func testAcpCancelIgnoresTheStoppedTurnsLateUpdate() async throws {
        let (_, snapshot) = try await replay("acp-permission-cancel-late-update")
        XCTAssertFalse(snapshot.items.contains(where: \.isProviderTurn), "No turn the agent began on its own")
    }
    func testAcpPromptErrorAfterAToolFailsTheTurnOnly() async throws { try await replay("acp-prompt-error-then-success") }
    func testAcpFollowUpWaitsInTheQueueForTheNextPrompt() async throws { try await replay("acp-followup-queued") }
    func testAcpRetriesAPassingPromptErrorBeforeAnythingRan() async throws { try await replay("acp-retry-transient-error") }
    func testAcpClosesTheSessionOfAnAgentThatClosesSessions() async throws { try await replay("acp-session-close") }

    // MARK: Host permission policy

    /// Allows edits inside the project, denies the network, and asks for the rest.
    private static let offline = AgentPermissionPolicy { request in
        switch request.kind {
        case .network: return .deny(reason: "This app keeps agents offline (\(request.domain ?? "unknown")).")
        case .edit where request.pathsAreInside(): return .allow
        default: return .ask
        }
    }

    func testClaudeAsksTheHostPolicyBeforeTheAccessModeOrThePerson() async throws {
        let seen = AgentLocked<[AgentPermissionRequest]>([])
        let policy = AgentPermissionPolicy { request in
            seen.withValue { $0.append(request) }
            return Self.offline.decide(request)
        }
        try await replay("claude-permission-policy", policy: policy)
        let requests = seen.value
        XCTAssertEqual(requests.map(\.tool), ["Edit", "WebFetch", "Bash"])
        XCTAssertEqual(requests.map(\.kind), [.edit, .network, .command])
        XCTAssertEqual(requests[0].paths, ["Sources/App.swift"])
        XCTAssertEqual(requests[1].domain, "example.com")
        XCTAssertEqual(requests[2].command, "make docs")
        XCTAssertEqual(requests[2].provider, .claude)
    }

    func testCodexInFullAccessAsksSoTheHostPolicyCanDeny() async throws {
        try await replay("codex-permission-policy", policy: Self.offline)
    }

    func testAcpHostPolicyRejectsWithTheAgentsOwnOption() async throws {
        try await replay("acp-permission-policy", policy: Self.offline)
    }

    // MARK: The approval boundary (review 3)

    /// Allows every command, as a policy that trusts the agent's shell might.
    private static let commands = AgentPermissionPolicy { $0.kind == .command ? .allow : .ask }

    func testAlwaysAllowOnAMultiRuleSuggestionGrantsOnlyWhatItNames() async throws {
        try await replay("claude-always-allow-multi-rule")
    }

    func testEndingAGrantWhileClaudeRunsAsksAgainAtOnce() async throws {
        try await replay("claude-revoke-grant-live")
    }

    func testAnAcpSessionIsTakenForGoneOnlyWhenLoadingItFails() async throws {
        try await replay("acp-session-not-found-only-on-load")
    }

    func testAHandoffKeepsForgedDelimitersInsideItsFencedRecord() async throws {
        try await replay("claude-handoff-forged-delimiter")
    }

    func testAPolicySetAfterLaunchMakesCodexAskAgainFromItsNextTurn() async throws {
        let replay = try AgentReplay("codex-policy-set-after-launch")
        addTeardownBlock { replay.finish() }
        try await replay.run(policies: ["offline": Self.offline])
    }

    /// An ACP request touching more locations than an approval carries lists what fits and
    /// counts the rest, so the card never shows less than the call affects.
    func testAnAcpApprovalListsOrCountsEveryLocation() async throws {
        let locations = (1...70).map { #"{"path":"/repo/file\#($0).swift"}"# }.joined(separator: ",")
        let scenario = """
        {"agentkitRecording":1,"provider":"opencode","wire":"acp"}
        {"host":"send","text":"Rename the type"}
        {"d":"launch"}
        {"d":"out","json":{"jsonrpc":"2.0","id":1,"method":"initialize"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1,"agentCapabilities":{}}}}
        {"d":"out","json":{"jsonrpc":"2.0","id":2,"method":"session/new"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":2,"result":{"sessionId":"acp-many"}}}
        {"d":"out","json":{"jsonrpc":"2.0","id":3,"method":"session/prompt"}}
        {"d":"in","json":{"jsonrpc":"2.0","id":7,"method":"session/request_permission","params":{"sessionId":"acp-many","toolCall":{"toolCallId":"call-1","title":"Rename","kind":"edit","locations":[\(locations)]},"options":[{"optionId":"yes","name":"Allow","kind":"allow_once"},{"optionId":"no","name":"Reject","kind":"reject_once"}]}}}
        {"expect":{"approvalPending":true,"status":"waiting"}}
        """
        let replay = try AgentReplay("many-locations", text: scenario)
        addTeardownBlock { replay.finish() }
        let snapshot = try await replay.run()
        let requested = try XCTUnwrap(snapshot.items.last { $0.kind == .approval }?.interaction?.requested)
        XCTAssertEqual(requested.count, 64, "As many as a request carries")
        XCTAssertEqual(requested.filter { $0.hasPrefix("Path: ") }.count, 62)
        XCTAssertEqual(requested.last, "And 8 more locations not listed")
    }

    func testAPolicySetDuringACodexTurnThatAsksNothingSaysSoAndAppliesFromTheNextTurn() async throws {
        let replay = try AgentReplay("codex-policy-set-mid-turn")
        addTeardownBlock { replay.finish() }
        try await replay.run(policies: ["offline": Self.offline])
    }

    func testAPolicySetDuringAClaudeTurnInAcceptEditsLeavesItAtOnce() async throws {
        let replay = try AgentReplay("claude-policy-set-mid-turn")
        addTeardownBlock { replay.finish() }
        try await replay.run(policies: ["offline": Self.offline])
    }

    func testAPolicySetAfterLaunchAnswersClaudesNextRequest() async throws {
        let replay = try AgentReplay("claude-policy-set-after-launch")
        addTeardownBlock { replay.finish() }
        try await replay.run(policies: ["offline": Self.offline])
    }

    func testAnAcpAgentOfferingOnlyAlwaysAllowIsAskedAboutDespiteThePolicy() async throws {
        try await replay("acp-policy-always-only", policy: Self.commands)
    }

    func testClaudesNativeModesNeverStepAroundTheHostPolicy() async throws {
        let noRemoval = AgentPermissionPolicy { request in
            request.command?.hasPrefix("rm ") == true ? .deny(reason: "Nothing is removed here.") : .ask
        }
        try await replay("claude-native-mode-with-policy", policy: noRemoval)
    }

    // MARK: Review 4

    /// A policy allowing edits inside the project, and Accept edits applied by AgentKit,
    /// both still ask about the files that configure agents, git and the shell.
    func testProtectedPathsAskWhateverThePolicyOrAcceptEditsAllow() async throws {
        try await replay("claude-protected-paths", policy: Self.offline)
        try await replay("claude-protected-paths", policy: AgentPermissionPolicy { _ in .ask })
    }

    /// Denies pushes and asks about everything else.
    private static let noPushing = AgentPermissionPolicy { request in
        request.command?.contains("push") == true ? .deny(reason: "No pushing.") : .ask
    }

    /// A standing approval chosen while a policy is set stays in AgentKit, so the policy
    /// still sees, and denies, every later call.
    func testACodexStandingApprovalStaysInAgentKitWhileAPolicyIsSet() async throws {
        try await replay("codex-policy-standing-approval", policy: Self.noPushing)
    }

    func testAnAcpAlwaysAllowStaysInAgentKitWhileAPolicyIsSet() async throws {
        try await replay("acp-policy-standing-approval", policy: Self.noPushing)
    }

    /// A pending request answered by a later grant or access change asks the policy first.
    func testAPendingRequestAsksTheChangedPolicyBeforeAnAccessChangeAllowsIt() async throws {
        let replay = try AgentReplay("claude-pending-policy-recheck")
        addTeardownBlock { replay.finish() }
        let noRemoval = AgentPermissionPolicy { request in
            request.command?.hasPrefix("rm ") == true ? .deny(reason: "Nothing is removed here.") : .ask
        }
        try await replay.run(policies: ["noRemoval": noRemoval])
    }

    /// Every approval offers a one-time Decline, even when the agent offers no such refusal.
    func testAnAcpAgentWithoutAOneTimeRejectionCanStillBeDeclinedOnce() async throws {
        try await replay("acp-decline-without-reject-once")
    }

    func testCodexOfferingNoRefusalCanStillBeDeclined() async throws {
        try await replay("codex-decline-without-refusal")
    }

    // MARK: Recording

    func testARecordedSessionIsRedactedAndReplaysThroughTheRuntime() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let secret = "sk-ant-api03-" + String(repeating: "Q", count: 32)
        let scenario = """
        {"agentkitRecording":1,"provider":"claude"}
        {"host":"send","text":"Say hello"}
        {"d":"launch"}
        {"d":"out","json":{"type":"control_request","request_id":"1","request":{"subtype":"initialize"}}}
        {"d":"in","json":{"type":"control_response","response":{"subtype":"success","request_id":"1","response":{}}}}
        {"d":"out","json":{"type":"user"}}
        {"d":"in","json":{"type":"system","subtype":"init","session_id":"s-recorded"}}
        {"d":"in","json":{"type":"assistant","message":{"id":"msg_r","content":[{"type":"text","text":"Hello. Your key is \(secret)."}]},"parent_tool_use_id":null}}
        {"d":"in","b64":"\(Data([0x2a, 0xff, 0x2a]).base64EncodedString())"}
        {"d":"in","json":{"type":"result","subtype":"success","is_error":false,"result":"Hello."}}
        {"expect":{"status":"idle"}}
        """
        let recorded = try AgentReplay("recorded", text: scenario)
        let recording = AgentSessionRecording(directory: folder)
        _ = try await recorded.run(recording: recording)
        let session = recorded.session
        recorded.finish()

        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(files.count, 1)
        XCTAssertTrue(file.lastPathComponent.hasPrefix(session.description))
        XCTAssertTrue(file.lastPathComponent.contains("-claude-"))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
        // The exit is recorded once the process is gone, which shutdown only starts; a loaded
        // machine can take a while, so this waits for it rather than for a fixed time. Every
        // other event's order is fixed by the recorder: a request is recorded before it is
        // written, so its reply always follows it, and times never go back.
        let deadline = Date().addingTimeInterval(60)
        var text = ""
        while Date() < deadline {
            text = try String(contentsOf: file, encoding: .utf8)
            if text.contains(#""d":"exit""#) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(text.contains(secret), "Secrets are redacted")
        XCTAssertTrue(text.contains("[REDACTED]"))
        let events = try text.split(separator: "\n").map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(events.first?["provider"] as? String, "claude")
        XCTAssertEqual(events.dropFirst().first?["d"] as? String, "launch")
        let directions = events.compactMap { $0["d"] as? String }
        XCTAssertEqual(directions.filter { $0 == "out" }.count, 2, "initialize and the prompt")
        XCTAssertTrue(events.contains { $0["b64"] as? String == Data([0x2a, 0xff, 0x2a]).base64EncodedString() }, "Bytes that aren't UTF-8 are kept")
        let times = events.compactMap { ($0["t"] as? NSNumber)?.doubleValue }
        XCTAssertEqual(times, times.sorted(), "Events are in order")
        XCTAssertEqual(directions.last, "exit")

        // The recording, with the host's message added, replays to the same conversation. Its
        // exit is left out: it records the shutdown after the conversation, and its code is
        // the signal that stopped the provider (15) when a loaded machine kept it from ending
        // within the stop's grace, which would end the replayed conversation failed.
        let lines = text.split(separator: "\n").map(String.init)
        let replayed = ([lines[0], #"{"host":"send","text":"Say hello"}"#] + lines.dropFirst().filter { !$0.contains(#""d":"exit""#) }
                        + [#"{"expect":{"status":"idle","assistant":["Hello. Your key is [REDACTED]."],"providerSession":"s-recorded"}}"#])
            .joined(separator: "\n")
        let replay = try AgentReplay("replayed", text: replayed)
        addTeardownBlock { replay.finish() }
        try await replay.run()
    }

    func testRecordingIsOnlyOnWhenAskedFor() {
        XCTAssertNil(AgentSessionRecording.fromEnvironment([:]))
        XCTAssertNil(AgentSessionRecording.fromEnvironment(["AGENTKIT_RECORD_SESSIONS": "relative/folder"]))
        XCTAssertEqual(AgentSessionRecording.fromEnvironment(["AGENTKIT_RECORD_SESSIONS": "/tmp/rec"])?.directory.path, "/tmp/rec")
    }

    // MARK: Recording: review 3 L5

    /// The variable that turns recording on is for the host only: a provider, or tests an
    /// agent runs with AgentKit, never inherit it and record too.
    func testTheRecordingVariableIsNotPassedToProviders() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let lines = AgentLocked<[String]>([])
        let process = try AgentProcess(launch: .init(executable: URL(fileURLWithPath: "/bin/sh"),
                                                     arguments: ["-c", #"echo "[${AGENTKIT_RECORD_SESSIONS-unset}]""#],
                                                     environment: ["PATH": "/usr/bin:/bin", AgentSessionRecording.environmentVariable: folder.path]),
                                       directory: folder.path, onLine: { line in lines.withValue { $0.append(String(decoding: line, as: UTF8.self)) } },
                                       onExit: { _, _ in })
        defer { process.stop() }
        let deadline = Date().addingTimeInterval(30)
        while lines.value.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(lines.value, ["[unset]"])
        XCTAssertNil(AgentProcess.environment(inherited: [AgentSessionRecording.environmentVariable: "/tmp/x", "PATH": "/bin"])[
            AgentSessionRecording.environmentVariable])
    }

    /// A provider that answers at once, as `cat` echoes, must never have its answer recorded
    /// ahead of the request: such a recording doesn't replay, and its times went back.
    func testARequestIsAlwaysRecordedBeforeItsReply() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let recorder = try XCTUnwrap(AgentWireRecorder(AgentSessionRecording(directory: folder), session: nil, provider: "claude", wire: "claude-stream-json"))
        let exited = expectation(description: "exit")
        let process = try AgentProcess(launch: .init(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], environment: ["PATH": "/usr/bin:/bin"]),
                                       directory: folder.path, recorder: recorder, onLine: { _ in }, onExit: { _, _ in exited.fulfill() })
        for index in 0..<200 { try process.write(["n": index]) }
        process.closeInput()
        wait(for: [exited], timeout: 30)
        recorder.flush()
        let events = try String(contentsOf: recorder.url, encoding: .utf8).split(separator: "\n")
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        var written = Set<String>()
        for event in events {
            guard let line = event["line"] as? String else { continue }
            if event["d"] as? String == "out" { written.insert(line) }
            if event["d"] as? String == "in" { XCTAssertTrue(written.contains(line), "\(line) was recorded before it was sent") }
        }
        XCTAssertEqual(written.count, 200)
        let times = events.compactMap { ($0["t"] as? NSNumber)?.doubleValue }
        XCTAssertEqual(times, times.sorted(), "Times never go back")
    }

    func testARecordingFolderIsMadePrivateEvenWhenItExists() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = try XCTUnwrap(AgentWireRecorder(AgentSessionRecording(directory: folder), session: nil, provider: "claude", wire: "claude-stream-json"))
        recorder.flush()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700)
    }

    /// A line that isn't UTF-8 is still redacted: a secret beside a stray byte isn't kept.
    func testALineThatIsNotUTF8IsRedactedToo() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = try XCTUnwrap(AgentWireRecorder(AgentSessionRecording(directory: folder), session: nil, provider: "claude", wire: "claude-stream-json"))
        let secret = "sk-ant-api03-" + String(repeating: "Q", count: 32)
        recorder.read(Data(#"{"key":""#.utf8) + Data(secret.utf8) + Data([0xff, 0xfe]) + Data(#""}"#.utf8))
        recorder.read(Data([0x2a, 0xff, 0x2a]))
        recorder.flush()
        let text = try String(contentsOf: recorder.url, encoding: .utf8)
        XCTAssertFalse(text.contains(secret))
        for line in text.split(separator: "\n") {
            let event = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            if let b64 = event["b64"] as? String, let bytes = Data(base64Encoded: b64) {
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(secret), "kept as bytes: \(line)")
            }
        }
        XCTAssertTrue(text.contains("[REDACTED]"))
        XCTAssertTrue(text.contains(Data([0x2a, 0xff, 0x2a]).base64EncodedString()), "harmless bytes are kept as they were")
    }

    /// Recordings share a total budget; the oldest go first.
    func testRecordingsKeepWithinATotalSizeDroppingTheOldest() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let limits = AgentSessionRecording(directory: folder, maxBytes: 2000, maxLineBytes: 1000, maxTotalBytes: 5000)
        var urls: [URL] = []
        for index in 0..<6 {
            let recorder = try XCTUnwrap(AgentWireRecorder(limits, session: nil, provider: "codex", wire: "codex-app-server"))
            for _ in 0..<20 { recorder.wrote(Data(#"{"id":\#(index),"pad":"\#(String(repeating: "x", count: 60))"}"#.utf8)) }
            recorder.exited(0)
            recorder.flush()
            urls.append(recorder.url)
            // Distinct times, so the oldest is plain.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 10))], ofItemAtPath: recorder.url.path)
        }
        let left = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        let total = try left.reduce(0) { $0 + (try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        XCTAssertLessThanOrEqual(total, 5000 + 2000)
        XCTAssertTrue(left.map(\.lastPathComponent).contains(urls[5].lastPathComponent), "the newest stays")
        XCTAssertFalse(left.map(\.lastPathComponent).contains(urls[0].lastPathComponent), "the oldest went")
    }

    func testARecordingStopsAtItsLimitsAndKeepsLongLinesOut() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agent-recordings-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let recorder = try XCTUnwrap(AgentWireRecorder(AgentSessionRecording(directory: folder, maxBytes: 600, maxLineBytes: 64),
                                                       session: nil, provider: "codex", wire: "codex-app-server"))
        recorder.read(Data(String(repeating: "x", count: 65).utf8))
        for index in 0..<20 { recorder.wrote(Data(#"{"id":\#(index)}"#.utf8)) }
        recorder.flush()
        let text = try String(contentsOf: recorder.url, encoding: .utf8)
        XCTAssertTrue(text.contains(#""omitted":65"#))
        XCTAssertTrue(text.hasSuffix(#"{"d":"truncated"}"# + "\n"))
        XCTAssertLessThanOrEqual(text.utf8.count, 600 + 32)
    }
}
