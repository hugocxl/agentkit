import AgentCore
import Darwin
import os
import XCTest
@testable import AgentRuntime

/// The subprocess layer: process trees, `ProcessRunner`'s bounds, the launch environment and
/// redaction.
final class AgentProcessHardeningTests: XCTestCase {
    // MARK: Process trees

    /// A provider's shells, dev servers and MCP servers end with it, however it is stopped,
    /// including ones that ignore SIGTERM.
    func testStoppingAProviderEndsEveryProcessItStarted() throws {
        let grace = AgentProcess.stopGrace
        AgentProcess.stopGrace = 0.2
        defer { AgentProcess.stopGrace = grace }
        for release in [false, true] {
            let fixture = try AgentRuntimeFixture("""
            sh -c "trap '' TERM; sleep 300 & echo \\$! > '$log.grandchild'; wait" &
            echo $! > "$log.child"
            while [ ! -s "$log.grandchild" ]; do sleep 0.01; done
            emit '{"type":"ready"}'
            hold
            """)
            defer { fixture.remove() }
            let ready = DispatchSemaphore(value: 0)
            var process: AgentProcess? = try AgentProcess(
                launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                              environment: AgentProcess.environment()),
                directory: fixture.directory.path, onLine: { _ in ready.signal() }, onExit: { _, _ in })
            XCTAssertEqual(ready.wait(timeout: .now() + 30), .success)
            let child = try pid(fixture.log.path + ".child"), grandchild = try pid(fixture.log.path + ".grandchild")
            XCTAssertTrue(isRunning(child) && isRunning(grandchild))
            if release {
                process = nil // Released without a stop, as a runtime that fails or is dropped does.
            } else {
                process?.stop()
                process?.waitForExit(grace: 5)
            }
            XCTAssertTrue(waitUntil { !self.isRunning(child) && !self.isRunning(grandchild) },
                          "Its child and grandchild are gone (\(release ? "released" : "stopped"))")
        }
    }

    /// A provider that exits by itself leaves nothing running, and its exit is reported even
    /// while a process it started still holds its output.
    func testAProviderThatExitsEndsWhatItStartedAndReportsItsExit() throws {
        let fixture = try AgentRuntimeFixture("""
        sleep 300 &
        echo $! > "$log.orphan"
        exit 3
        """)
        defer { fixture.remove() }
        let exited = DispatchSemaphore(value: 0)
        let status = OSAllocatedUnfairLock<Int32?>(initialState: nil)
        let process = try AgentProcess(
            launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                          environment: AgentProcess.environment()),
            directory: fixture.directory.path, onLine: { _ in }, onExit: { code, _ in
                status.withLock { $0 = code }
                exited.signal()
            })
        defer { process.stop(); process.waitForExit() }
        XCTAssertEqual(exited.wait(timeout: .now() + 30), .success, "The exit is reported")
        XCTAssertEqual(status.withLock { $0 }, 3)
        let orphan = try pid(fixture.log.path + ".orphan")
        XCTAssertTrue(waitUntil { !self.isRunning(orphan) }, "What it started is gone")
    }

    /// Failure text built from stderr names no secret, nor the tail of one cut short.
    func testProviderStderrIsRedactedAndStartsAtAWholeLine() throws {
        let fixture = try AgentRuntimeFixture("""
        printf 'Invalid key ANTHROPIC_API_KEY=sk-ant-api03-abcdefghijklmnopqrstuvwxyz\\n' >&2
        exit 1
        """)
        defer { fixture.remove() }
        let exited = DispatchSemaphore(value: 0)
        let stderr = OSAllocatedUnfairLock(initialState: "")
        let process = try AgentProcess(
            launch: .init(executable: URL(fileURLWithPath: "/bin/sh"), arguments: [fixture.script.path, fixture.log.path],
                          environment: AgentProcess.environment()),
            directory: fixture.directory.path, onLine: { _ in }, onExit: { _, text in
                stderr.withLock { $0 = text }
                exited.signal()
            })
        defer { process.stop(); process.waitForExit() }
        XCTAssertEqual(exited.wait(timeout: .now() + 30), .success)
        XCTAssertEqual(stderr.withLock { $0 }, "Invalid key ANTHROPIC_API_KEY=[REDACTED]")

        let tail = AgentProcessStderr(limit: 24)
        tail.append(Data("token abcdefghij0123456789\nsecond line\n".utf8))
        XCTAssertEqual(tail.text, "second line", "The line cut short is dropped")
        let whole = AgentProcessStderr(limit: 24)
        whole.append(Data("one\ntwo\n".utf8))
        XCTAssertEqual(whole.text, "one\ntwo")
    }

    func testResolveSkipsAFolderNamedLikeTheCLI() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-resolve-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = root.appendingPathComponent("folders"), tools = root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: folders.appendingPathComponent("claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        let tool = tools.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let found = try AgentProcess.resolve("claude", environment: ["PATH": "\(folders.path):\(tools.path)"])
        XCTAssertEqual(found.path, tool.path)
    }

    // MARK: ProcessRunner

    /// Input to a program that exits without reading it neither ends the host with SIGPIPE
    /// nor holds the run.
    func testProcessRunnerSurvivesAProgramThatIgnoresItsInput() throws {
        let input = Data(repeating: 0x61, count: 4 * 1024 * 1024)
        let output = try ProcessRunner.run("/usr/bin/true", [], input: input, timeout: 10)
        XCTAssertTrue(output.succeeded)
    }

    /// A program that closes its output and keeps running is killed at the deadline instead
    /// of being waited for forever.
    func testProcessRunnerKillsAProgramThatClosesItsOutputAndRunsOn() throws {
        let started = Date()
        XCTAssertThrowsError(try ProcessRunner.run("/bin/sh", ["-c", "exec >/dev/null 2>&1; sleep 30"],
                                                   input: Data(repeating: 0x61, count: 1024 * 1024), timeout: 0.5)) { error in
            XCTAssertEqual(error as? ProcessFailure, .timedOut("sh"))
        }
        // Well short of the program's 30 seconds, with room for a loaded machine to be slow.
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
    }

    func testProcessRunnerCanStartAProgramInASessionOfItsOwn() throws {
        let output = try ProcessRunner.run("/bin/sh", ["-c", #"echo $$ $(ps -o pgid= -o tty= -p $$)"#], newSession: true)
        XCTAssertTrue(output.succeeded, output.stderrText)
        let fields = output.stdoutText.split(whereSeparator: \.isWhitespace).map(String.init)
        XCTAssertEqual(fields.count, 3, output.stdoutText)
        XCTAssertEqual(fields.first, fields.dropFirst().first, "It leads its own group")
        XCTAssertEqual(fields.last, "??", "It has no terminal")
    }

    // MARK: Launch environment

    func testInheritedSessionMarkersAndBillingCredentialsAreRemoved() {
        let inherited = ["CLAUDECODE": "1", "CLAUDE_CODE_SESSION_ID": "parent", "CLAUDE_CODE_MESSAGING_SOCKET": "/tmp/s",
                         "CLAUDE_EFFORT": "high", "CODEX_THREAD_ID": "t", "TAB_SESSION_ID": "tab",
                         "ANTHROPIC_API_KEY": "sk-ant-inherited", "ANTHROPIC_AUTH_TOKEN": "token", "CLAUDE_CODE_OAUTH_TOKEN": "oauth",
                         "CLAUDE_CONFIG_DIR": "/h/.claude-work", "CLAUDE_CODE_USE_BEDROCK": "1", "GEMINI_API_KEY": "g",
                         "HTTPS_PROXY": "http://proxy", "PATH": "/usr/bin"]
        XCTAssertEqual(AgentLaunchEnvironment.sanitized(inherited),
                       ["CLAUDE_CONFIG_DIR": "/h/.claude-work", "CLAUDE_CODE_USE_BEDROCK": "1", "GEMINI_API_KEY": "g",
                        "HTTPS_PROXY": "http://proxy", "PATH": "/usr/bin"])
        let gateway = AgentLaunchEnvironment.sanitized(["ANTHROPIC_BASE_URL": "https://gateway", "ANTHROPIC_AUTH_TOKEN": "token"])
        XCTAssertEqual(gateway["ANTHROPIC_AUTH_TOKEN"], "token", "A gateway's token is how the user signs in there")
    }

    /// A key the provider is configured with, or the host passes, survives the scrub.
    func testAConfiguredAPIKeyIsKept() {
        let base = AgentProcess.environment(inherited: ["ANTHROPIC_API_KEY": "sk-ant-inherited", "CLAUDECODE": "1"])
        XCTAssertNil(base["ANTHROPIC_API_KEY"])
        XCTAssertNil(base["CLAUDECODE"])
        var config = AgentProviderConfig.builtIn(.claude)
        config.environment = [AgentProviderVariable(name: "ANTHROPIC_API_KEY", value: "sk-ant-configured")]
        XCTAssertEqual(AgentProviderLaunch.environment(config, base: base)["ANTHROPIC_API_KEY"], "sk-ant-configured")
    }

    func testLoginShellVariablesWinAndItsPathComesFirst() {
        let merged = AgentLoginEnvironment.merged(
            host: ["PATH": "/usr/bin:/bin", "HOME": "/h", "XPC_SERVICE_NAME": "app"],
            shell: ["PATH": "/h/.pyenv/shims:/usr/bin", "HOME": "/h", "HTTPS_PROXY": "http://proxy", "SHLVL": "1", "PWD": "/h",
                    "_": "/usr/bin/env", AgentLoginEnvironment.probeVariable: "1"])
        XCTAssertEqual(merged, ["PATH": "/h/.pyenv/shims:/usr/bin:/usr/bin:/bin", "HOME": "/h", "XPC_SERVICE_NAME": "app",
                                "HTTPS_PROXY": "http://proxy"])
        XCTAssertEqual(AgentLoginEnvironment.merged(host: ["PATH": "/usr/bin"], shell: nil), ["PATH": "/usr/bin"])
    }

    func testLoginShellOutputIsReadOnlyBetweenItsMarkers() {
        var output = Data("\u{1b}]0;title\u{07}Welcome back!\nMARK".utf8)
        output += Data("A=1\0MULTI=line one\nline two\0=bad\0EMPTY=\0".utf8)
        output += Data("MARKgoodbye\n".utf8)
        XCTAssertEqual(AgentLoginEnvironment.parse(output, marker: "MARK"), ["A": "1", "MULTI": "line one\nline two", "EMPTY": ""])
        XCTAssertNil(AgentLoginEnvironment.parse(Data("MARK only once".utf8), marker: "MARK"))
    }

    func testLoginShellIsAskedOnlyOutsideTestsAndCIUnlessChosen() {
        XCTAssertTrue(AgentLoginEnvironment.isEnabled([:], underTests: false))
        XCTAssertFalse(AgentLoginEnvironment.isEnabled([:], underTests: true))
        XCTAssertFalse(AgentLoginEnvironment.isEnabled(["CI": "true"], underTests: false))
        XCTAssertTrue(AgentLoginEnvironment.isEnabled(["CI": "true", "AGENTKIT_LOGIN_SHELL_ENVIRONMENT": "1"], underTests: true))
        XCTAssertFalse(AgentLoginEnvironment.isEnabled(["AGENTKIT_LOGIN_SHELL_ENVIRONMENT": "0"], underTests: false))
        XCTAssertFalse(AgentLoginEnvironment.isEnabled(), "These tests never read the developer's profile")
    }

    /// The shell is asked once; a caller that can't wait gets the host's environment meanwhile.
    func testLoginShellIsAskedOnceAndNeverWaitedForPastTheWait() {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let gate = DispatchSemaphore(value: 0)
        let environment = AgentLoginEnvironment {
            calls.withLock { $0 += 1 }
            gate.wait()
            return ["FROM_SHELL": "1"]
        }
        XCTAssertNil(environment.variables(waitingUpTo: 0), "Not waited for")
        XCTAssertEqual(environment.inherited(["HOST": "1"]), ["HOST": "1"], "The main thread never waits")
        gate.signal()
        XCTAssertEqual(environment.variables(waitingUpTo: 10), ["FROM_SHELL": "1"])
        XCTAssertEqual(environment.variables(waitingUpTo: 10), ["FROM_SHELL": "1"])
        XCTAssertEqual(calls.withLock { $0 }, 1)
        environment.refresh()
        gate.signal()
        XCTAssertEqual(environment.variables(waitingUpTo: 10), ["FROM_SHELL": "1"])
        XCTAssertEqual(calls.withLock { $0 }, 2, "Asked again after a refresh")
    }

    /// A real login shell's profile reaches the agents, its noise doesn't, and one that hangs
    /// is given up on in time.
    func testLoginShellCaptureReadsTheProfileAndGivesUpOnAHangingOne() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agent-login-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let profile = home.appendingPathComponent(".profile")
        try Data("echo 'Welcome!'\nexport AGENTKIT_TEST_PROXY=http://proxy:3128\nexport PATH=\"$HOME/bin:$PATH\"\n".utf8).write(to: profile)
        let host = ["HOME": home.path, "PATH": "/usr/bin:/bin", "SHELL": "/bin/sh"]
        let variables = try XCTUnwrap(AgentLoginEnvironment.capture(timeout: 10, host: host))
        XCTAssertEqual(variables["AGENTKIT_TEST_PROXY"], "http://proxy:3128")
        XCTAssertTrue(variables["PATH"]?.hasPrefix("\(home.path)/bin:") == true, "The profile's PATH, after /etc/profile's")
        XCTAssertEqual(variables[AgentLoginEnvironment.probeVariable], "1", "Profiles can tell they are asked")

        try Data("sleep 30\n".utf8).write(to: profile)
        let started = Date()
        XCTAssertNil(AgentLoginEnvironment.capture(timeout: 0.5, host: host))
        // Well short of the profile's 30 seconds, with room for a loaded machine to be slow.
        XCTAssertLessThan(Date().timeIntervalSince(started), 20)
        XCTAssertNil(AgentLoginEnvironment.capture(shell: "/bin/csh", host: host), "A shell it can't ask")
    }

    /// A group is signalled only while it can still be the provider's: once its leader exited
    /// longer ago than a stop takes, the number may be another program's group by now.
    func testAGroupLongAfterItsLeaderExitedIsNeverSignalled() throws {
        let leader = Process()
        leader.executableURL = URL(fileURLWithPath: "/bin/sleep")
        leader.arguments = ["30"]
        try leader.run()
        defer { leader.terminate(); leader.waitUntilExit() }
        let group = AgentProcessGroup(leader: leader.processIdentifier)
        XCTAssertTrue(group.isGroup, "Foundation starts it as a group's leader")
        XCTAssertTrue(group.hasMembers)

        // As if a provider of this number had been reaped hours ago and the number reused since.
        group.leaderExited(at: Date(timeIntervalSinceNow: -3600))
        XCTAssertFalse(group.inReach)
        XCTAssertFalse(group.hasMembers, "Whatever runs under that number now isn't the provider's")
        group.send(SIGKILL, leaderRunning: false)
        usleep(200_000)
        XCTAssertTrue(leader.isRunning, "Nothing was signalled")

        // Within a stop's grace, what the provider left is still reached.
        let fresh = AgentProcessGroup(leader: leader.processIdentifier)
        fresh.leaderExited()
        XCTAssertTrue(fresh.inReach)
        XCTAssertTrue(fresh.hasMembers)
    }

    /// A group seen empty is never signalled again, as its number is free for reuse.
    func testAGroupSeenEmptyStaysGone() throws {
        let leader = Process()
        leader.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try leader.run()
        let group = AgentProcessGroup(leader: leader.processIdentifier)
        leader.waitUntilExit()
        XCTAssertTrue(waitUntil { !group.hasMembers })
        XCTAssertFalse(group.inReach, "Once empty, its number may name another group")
    }

    /// Other processes in a provider's group, such as a dev server it left running, are found;
    /// a provider alone in its group has none.
    func testOtherMembersOfAProvidersGroupAreFound() throws {
        let alone = Process()
        alone.executableURL = URL(fileURLWithPath: "/bin/sleep")
        alone.arguments = ["30"]
        try alone.run()
        defer { alone.terminate(); alone.waitUntilExit() }
        XCTAssertFalse(AgentProcessGroup.hasOtherMembers(leader: alone.processIdentifier))

        let parent = Process()
        parent.executableURL = URL(fileURLWithPath: "/bin/sh")
        parent.arguments = ["-c", "sleep 30 & wait"]
        try parent.run()
        defer { kill(-parent.processIdentifier, SIGKILL); parent.waitUntilExit() }
        XCTAssertTrue(waitUntil { AgentProcessGroup.hasOtherMembers(leader: parent.processIdentifier) })
        XCTAssertFalse(AgentProcessGroup.hasOtherMembers(leader: getpid()), "Never the host's own group")
    }

    /// A Claude Code sign-in failure says when the user's shell set a key AgentKit held back,
    /// and how to use it, without passing the key on.
    func testASignInFailureExplainsAKeyHeldBackFromTheShell() {
        let shell = ["ANTHROPIC_API_KEY": "sk-ant-api03-from-profile", "PATH": "/usr/bin"]
        XCTAssertNil(AgentLaunchEnvironment.sanitized(shell)["ANTHROPIC_API_KEY"], "The key is still held back")
        XCTAssertEqual(AgentLaunchEnvironment.withheldCredentials(shell), ["ANTHROPIC_API_KEY"])
        let advice = AgentLaunchEnvironment.withheldCredentialAdvice(failure: "Invalid API key · Please run /login", inherited: shell)
        XCTAssertTrue(advice?.contains("ANTHROPIC_API_KEY from your shell") == true, advice ?? "")
        XCTAssertTrue(advice?.contains("under Variables") == true, advice ?? "")
        XCTAssertFalse(advice?.contains("sk-ant") == true, "The key itself is never shown")

        XCTAssertNil(AgentLaunchEnvironment.withheldCredentialAdvice(failure: "Rate limit reached", inherited: shell),
                     "Only a sign-in failure")
        XCTAssertNil(AgentLaunchEnvironment.withheldCredentialAdvice(failure: "Not logged in", inherited: ["PATH": "/usr/bin"]),
                     "Only when a key was held back")
        let gateway = shell.merging(["ANTHROPIC_BASE_URL": "https://gateway.example"]) { _, new in new }
        XCTAssertNil(AgentLaunchEnvironment.withheldCredentialAdvice(failure: "Not logged in", inherited: gateway),
                     "A gateway's key is passed on, so nothing was held back")
    }

    /// The runtimes a service makes for Claude add that advice to the failure they report.
    func testClaudeRuntimesAddTheAdviceToASignInFailure() throws {
        let fixture = try AgentRuntimeFixture("""
        while IFS= read -r line; do
            case "$line" in
                *'"type":"control_request"'*)
                    id=$(printf '%s' "$line" | sed -n 's/.*"request_id":"\\([^"]*\\)".*/\\1/p')
                    emit "{\\"type\\":\\"control_response\\",\\"response\\":{\\"subtype\\":\\"success\\",\\"request_id\\":\\"$id\\",\\"response\\":{}}}"
                    ;;
                *'"type":"user"'*)
                    emit '{"type":"result","subtype":"success","is_error":true,"result":"Invalid API key · Please run /login"}'
                    ;;
            esac
        done
        """)
        defer { fixture.remove() }
        let executable = fixture.directory.appendingPathComponent("claude")
        try "#!/bin/sh\nexec /bin/sh '\(fixture.script.path)' '\(fixture.log.path)' \"$@\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let make = AgentRuntimeService.factory(executables: [.claude: executable],
                                               inheritedEnvironment: { ["ANTHROPIC_API_KEY": "sk-ant-api03-from-profile"] })
        let recorder = AgentRuntimeRecorder()
        let runtime = make(nil)(.claude, fixture.directory.path, nil) { recorder.receive($0) }
        defer { runtime.terminate() }
        let sent = DispatchSemaphore(value: 0)
        Task { try? await runtime.send(text: "Hello", model: nil, reasoningEffort: nil); sent.signal() }
        XCTAssertTrue(waitUntil { !recorder.failures.isEmpty })
        let failure = recorder.failures.first ?? ""
        XCTAssertTrue(failure.contains("Invalid API key"), failure)
        XCTAssertFalse(failure.contains("sk-ant"), "The key itself is never shown")
        XCTAssertTrue(failure.contains("ANTHROPIC_API_KEY from your shell isn't passed to Claude Code"), failure)
        _ = sent.wait(timeout: .now() + 5)
    }

    // MARK: Redaction

    func testSecretsAreRedacted() {
        let cases: [(String, String)] = [
            ("key sk-ant-api03-AbCdEf0123456789_-xyz rejected", "key [REDACTED] rejected"),
            ("OPENAI sk-proj-AbCdEf0123456789abcdef", "OPENAI [REDACTED]"),
            ("Authorization: Bearer abc.def.ghi-jkl", "Authorization: [REDACTED]"),
            (#"{"authorization":"Basic dXNlcjpwYXNz"}"#, #"{"authorization":"[REDACTED]"}"#),
            ("sent bearer 0123456789abcdef", "sent bearer [REDACTED]"),
            ("ANTHROPIC_AUTH_TOKEN=abc123 claude", "ANTHROPIC_AUTH_TOKEN=[REDACTED] claude"),
            (#"{"api_key": "hunter2"}"#, #"{"api_key": "[REDACTED]"}"#),
            ("password: hunter2", "password: [REDACTED]"),
            ("https://user:hunter2@proxy.example:3128", "https://[REDACTED]@proxy.example:3128"),
            ("gh token ghp_0123456789abcdefghijABCDEFGHIJ", "gh token [REDACTED]"),
            ("aws AKIAABCDEFGHIJKLMNOP", "aws [REDACTED]"),
            ("jwt eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.c2lnbmF0dXJlMTIz", "jwt [REDACTED]"),
            ("-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----", "[REDACTED]"),
            ("google ya29.a0AfH6SMBx0123456789abcdefghij", "google [REDACTED]"),
            ("stripe sk_live_0123456789abcdefABCD", "stripe [REDACTED]"),
            ("token: 9f8e7d6c5b4a", "token: [REDACTED]"),
            ("SECRET: abcdefghijklmnopqrstuvwxyz", "SECRET: [REDACTED]"),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(AgentRedaction.redact(text), expected, text)
            XCTAssertEqual(AgentRedaction.redact(expected), expected, "Idempotent: \(expected)")
        }
    }

    func testOrdinaryTextIsLeftAlone() {
        for text in ["Claude exited (1). Check CLI installation and authentication.", "input_tokens: 1234, max_tokens=4096",
                     "Invalid API key · Please run /login", "task-runner-for-the-project failed", "OAuth: sign in again",
                     "https://example.com/path@v2", "Token: expired", "password: incorrect",
                     "OAuth token: missing; run claude /login", ""] {
            XCTAssertEqual(AgentRedaction.redact(text), text)
        }
    }

    func testRuntimeLogForwardsRedactedMessages() {
        let messages = OSAllocatedUnfairLock<[String]>(initialState: [])
        AgentRuntimeLog.setErrorHandler { message in messages.withLock { $0.append(message) } }
        defer { AgentRuntimeLog.setErrorHandler(nil) }
        AgentLog.error("provider said ANTHROPIC_API_KEY=sk-ant-api03-abcdefghijklmnopqrstuvwxyz")
        XCTAssertEqual(messages.withLock { $0 }, ["provider said ANTHROPIC_API_KEY=[REDACTED]"])
    }

    // MARK: Support

    private func pid(_ path: String) throws -> pid_t {
        var value: pid_t?
        _ = waitUntil {
            value = (try? String(contentsOfFile: path, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return value != nil
        }
        return try XCTUnwrap(value, "\(path) names a process")
    }

    /// Whether `pid` runs, not counting a zombie its new parent has yet to reap.
    private func isRunning(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status != UInt32(SZOMB)
    }

    /// Returns as soon as `condition` holds; the deadline only bounds a hang.
    private func waitUntil(timeout: TimeInterval = 30, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(10_000)
        }
        return true
    }
}
