import Foundation

/// What a provider CLI may inherit from the host.
///
/// A host is often started from inside another agent's session (a terminal in Claude Code or
/// Codex, `swift run` from an agent), or from a shell profile that exports API keys. Inherited
/// as they are, those variables change who the launched agent is and who pays for it:
///
/// - Session markers make a CLI believe it runs nested in the parent's session: it reports to
///   the parent's messaging socket, takes its effort, or refuses to start.
/// - An inherited Anthropic API key or auth token makes Claude Code bill the API silently
///   instead of the subscription the user signed in with.
///
/// `sanitized(_:)` removes both from the inherited environment only. A key a provider is
/// configured with (`AgentProviderConfig.environment`, the provider's "API key" sign-in) or that
/// the host passes explicitly is applied afterwards, on top, and is kept.
enum AgentLaunchEnvironment {
    /// Variables an agent CLI sets for its own children, which name the parent's session.
    static let sessionMarkers: Set<String> = [
        "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT", "CLAUDE_CODE_SESSION_ID", "CLAUDE_CODE_CHILD_SESSION",
        "CLAUDE_CODE_SESSION_ATTENDED", "CLAUDE_CODE_MESSAGING_SOCKET", "CLAUDE_CODE_MESSAGING_TOKEN",
        "CLAUDE_CODE_EXECPATH", "CLAUDE_CODE_SSE_PORT", "CLAUDE_PID", "CLAUDE_EFFORT", "CLAUDE_AGENT_SDK_VERSION",
        "CODEX_THREAD_ID", "CODEX_SESSION_ID", "CODEX_SANDBOX", "CODEX_SANDBOX_NETWORK_DISABLED",
        "AI_AGENT",
        // A terminal host's own session (the Tab terminal's); an inherited one isn't this agent's.
        "TAB_SESSION_ID",
    ]

    /// `environment` without session markers, for a CLI started from an environment that was
    /// assembled already, such as one a provider's configuration was applied to.
    static func withoutSessionMarkers(_ environment: [String: String]) -> [String: String] {
        environment.filter { !sessionMarkers.contains($0.key) }
    }

    /// Credentials that switch Claude Code from the user's subscription to paid API access.
    static let billingCredentials: Set<String> = ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN"]

    /// `inherited` without session markers and, unless the user routes Claude through a gateway
    /// of their own (`ANTHROPIC_BASE_URL`), where those credentials are the only way to sign in,
    /// without billing credentials.
    static func sanitized(_ inherited: [String: String]) -> [String: String] {
        let usesGateway = inherited["ANTHROPIC_BASE_URL"]?.isEmpty == false
        return inherited.filter { name, _ in
            !sessionMarkers.contains(name) && (usesGateway || !billingCredentials.contains(name))
                // The host's own recording switch; see `AgentSessionRecording.environmentVariable`.
                && name != AgentSessionRecording.environmentVariable
        }
    }

    /// The billing credentials set in `inherited`, for a host that opted in to pass them on;
    /// see `AgentLaunchOptions.inheritsBillingCredentials`.
    static func billingCredentials(in inherited: [String: String]) -> [String: String] {
        inherited.filter { billingCredentials.contains($0.key) && !$0.value.isEmpty }
    }

    /// The billing credentials `sanitized(_:)` holds back from `inherited`, by name, in order.
    static func withheldCredentials(_ inherited: [String: String]) -> [String] {
        let kept = sanitized(inherited)
        return billingCredentials.filter { inherited[$0]?.isEmpty == false && kept[$0] == nil }.sorted()
    }

    /// What to tell someone whose Claude Code couldn't sign in when their shell set a key this
    /// held back, as for a person who uses Claude Code with an API key from their profile
    /// rather than a subscription; nil when `failure` isn't about signing in or nothing was held back.
    static func withheldCredentialAdvice(failure: String, inherited: [String: String]) -> String? {
        let lower = failure.lowercased()
        let signIn = ["invalid api key", "/login", "not logged in", "not signed in", "authentication", "unauthorized", "oauth token"]
        guard signIn.contains(where: lower.contains), let name = withheldCredentials(inherited).first else { return nil }
        return "\(name) from your shell isn't passed to Claude Code, so a key in a shell profile can't bill the API "
            + "in place of your Claude subscription. To use it, add \(name) under Variables in this provider's Agent "
            + "Settings; or sign in with `claude /login`."
    }
}
