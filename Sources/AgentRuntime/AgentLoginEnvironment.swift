import Darwin
import Foundation

/// The environment of the user's login shell, which a host started from the Dock or Finder
/// lacks: the PATH, proxy (`HTTPS_PROXY`), certificate (`NODE_EXTRA_CA_CERTS`) and cloud
/// variables their shell profile sets, so agent CLIs behave as they do in Terminal.
///
/// The shell is asked once, in the background and in a session of its own, under a strict
/// timeout. Until it answers, or when it fails, hangs or isn't wanted, agents start from the
/// host's own environment and the PATH `AgentProcess.path(inherited:home:)` builds.
///
/// It is skipped in tests and on CI, where a developer's profile must not change results;
/// `AGENTKIT_LOGIN_SHELL_ENVIRONMENT=1` turns it on there and `=0` turns it off anywhere.
/// Shell profiles see `AGENTKIT_SHELL_ENVIRONMENT_PROBE=1` while asked, to skip slow or
/// interactive setup.
final class AgentLoginEnvironment: @unchecked Sendable {
    /// The host's, capturing from the user's shell when `isEnabled` allows.
    static let shared: AgentLoginEnvironment = {
        let enabled = isEnabled()
        return AgentLoginEnvironment { enabled ? capture() : nil }
    }()

    /// How long the shell has to answer before its process group is killed.
    static let timeout: TimeInterval = 5

    /// Set for the shell while it is asked.
    static let probeVariable = "AGENTKIT_SHELL_ENVIRONMENT_PROBE"

    /// Variables that describe the asking shell itself, not the user's environment.
    static let shellStateVariables: Set<String> = ["_", "PWD", "OLDPWD", "SHLVL", probeVariable]

    private enum State {
        case idle
        case capturing
        case captured([String: String]?)
    }

    private let capture: @Sendable () -> [String: String]?
    private let condition = NSCondition()
    private var state = State.idle

    /// - Parameter capture: Asks the shell for its variables; nil when it couldn't.
    init(capture: @escaping @Sendable () -> [String: String]?) {
        self.capture = capture
    }

    /// Starts asking the shell in the background, unless it was asked already.
    func prepare() {
        condition.lock()
        defer { condition.unlock() }
        guard case .idle = state else { return }
        state = .capturing
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let variables = capture()
            condition.lock()
            state = .captured(variables)
            condition.broadcast()
            condition.unlock()
        }
    }

    /// Asks the shell again at the next use, as after the user changed their profile.
    func refresh() {
        condition.lock()
        defer { condition.unlock() }
        if case .captured = state { state = .idle }
    }

    /// The shell's variables, waiting up to `wait` for an answer under way; nil without one.
    func variables(waitingUpTo wait: TimeInterval) -> [String: String]? {
        prepare()
        let deadline = Date().addingTimeInterval(wait)
        condition.lock()
        defer { condition.unlock() }
        while case .capturing = state, condition.wait(until: deadline) {}
        guard case .captured(let variables) = state else { return nil }
        return variables
    }

    /// The host's environment completed by the shell's. The main thread never waits for the
    /// shell, so a host's interface can't stall on a slow profile; other threads, which launch
    /// agents, wait up to the shell's timeout the first time.
    func inherited(_ host: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let wait = Thread.isMainThread ? 0 : Self.timeout + 1
        return Self.merged(host: host, shell: variables(waitingUpTo: wait))
    }

    /// `host` with the shell's variables on top, as the user set them in their profile, and
    /// a PATH searching the shell's folders first, then the host's.
    static func merged(host: [String: String], shell: [String: String]?) -> [String: String] {
        guard let shell else { return host }
        var merged = host
        for (name, value) in shell where !shellStateVariables.contains(name) { merged[name] = value }
        merged["PATH"] = [shell["PATH"], host["PATH"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        return merged
    }

    /// Whether to ask the shell: on unless under tests or CI, as `AGENTKIT_LOGIN_SHELL_ENVIRONMENT` overrides.
    static func isEnabled(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                          underTests: Bool = NSClassFromString("XCTestCase") != nil) -> Bool {
        switch environment["AGENTKIT_LOGIN_SHELL_ENVIRONMENT"] {
        case "1", "true", "yes": return true
        case "0", "false", "no": return false
        default: return !underTests && environment["XCTestConfigurationFilePath"] == nil && environment["CI"] == nil
        }
    }

    /// Asks `shell` (by default the user's) for its environment as an interactive login shell
    /// would set it, in a session of its own so it can't reach the host's terminal; nil when
    /// it fails, isn't a shell this knows how to ask, or takes longer than `timeout`.
    static func capture(shell: String? = nil, timeout: TimeInterval = timeout,
                        host: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]? {
        // Profiles may print anything; only what lies between the markers is read.
        let marker = "__AGENTKIT_ENVIRONMENT_\(UUID().uuidString)__"
        let command = "printf '%s' '\(marker)'; /usr/bin/env -0; printf '%s' '\(marker)'"
        guard let shell = shell ?? userShell(host), let arguments = arguments(for: shell, command: command) else { return nil }
        var environment = host
        environment[probeVariable] = "1"
        guard let output = try? ProcessRunner.run(shell, arguments, directory: NSHomeDirectory(), environment: environment,
                                                  timeout: timeout, newSession: true) else { return nil }
        return parse(output.stdout, marker: marker)
    }

    /// The arguments that run `command` in `shell` as an interactive login shell; nil for a
    /// shell that doesn't take them, such as csh.
    static func arguments(for shell: String, command: String) -> [String]? {
        let known: Set<String> = ["zsh", "bash", "sh", "ksh", "dash", "fish"]
        guard known.contains((shell as NSString).lastPathComponent) else { return nil }
        return ["-i", "-l", "-c", command]
    }

    /// The user's shell: `SHELL`, or their account's when it is unset.
    static func userShell(_ host: [String: String]) -> String? {
        if let shell = host["SHELL"], shell.hasPrefix("/") { return shell }
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return nil }
        let path = String(cString: shell)
        return path.hasPrefix("/") ? path : nil
    }

    /// The `NAME=value` entries `env -0` printed between two `marker`s.
    static func parse(_ output: Data, marker: String) -> [String: String]? {
        let bytes = Data(marker.utf8)
        guard let start = output.range(of: bytes),
              let end = output.range(of: bytes, options: .backwards, in: start.upperBound..<output.endIndex) else { return nil }
        var variables: [String: String] = [:]
        for entry in output[start.upperBound..<end.lowerBound].split(separator: 0) {
            let text = String(decoding: entry, as: UTF8.self)
            guard let equals = text.firstIndex(of: "="), equals != text.startIndex else { continue }
            variables[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        return variables.isEmpty ? nil : variables
    }
}
