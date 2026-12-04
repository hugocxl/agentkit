import AgentCore
import Foundation

/// Turns what a provider reported about a failure into an `AgentTurnFailure`: structured
/// fields first (an HTTP status, a provider error code), then the provider's words.
///
/// The person-facing message is always AgentKit's own sentence; what the provider said goes,
/// redacted and bounded, into the diagnostic, so raw stderr and JSON never become the
/// transcript's headline.
///
/// A session the provider no longer has (`.sessionNotFound`) is never read from words alone:
/// the conversation then drops its provider session for good, and words can come from
/// anywhere, such as a tool's output an error result quotes. Only the answer to resuming
/// one says so: Claude's own sentence from a resumed process before its session started,
/// Codex's answer to `thread/resume`, and an ACP agent's `resource_not_found` (-32002) to
/// `session/load` or `session/resume`.
enum AgentFailureClassifier {
    /// Claude's prefix when `--resume` names a session its config folder no longer has.
    static let claudeMissingSession = "No conversation found with session ID"

    /// Whether a line of `text` starts with Claude's sentence for a resumed session it lacks;
    /// read only from a process resuming one that hasn't started its session yet.
    static func claudeResumeFoundNothing(_ text: String) -> Bool {
        text.split(whereSeparator: \.isNewline).prefix(64).contains {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix(claudeMissingSession)
        }
    }

    /// Whether Codex's answer to `thread/resume` says it has no such thread; read only from
    /// that answer, never from a turn's error.
    static func codexResumeFoundNothing(_ text: String) -> Bool {
        let lower = text.lowercased()
        return ["no rollout found", "thread not found", "session not found", "no such session", "unknown session"].contains(where: lower.contains)
    }

    /// A failure from text alone, such as a process's stderr or an error's description.
    static func classify(_ text: String, provider: String, status: Int? = nil, code: String? = nil,
                         kind known: AgentTurnFailure.Kind? = nil) -> AgentTurnFailure {
        let detail = diagnostic(text)
        let kind = known ?? self.kind(of: text, status: status, code: code)
        return failure(kind, provider: provider, detail: detail, code: code ?? status.map(String.init))
    }

    /// A Claude `result` frame with `is_error`. `resuming` says the process was started to
    /// resume a session and hasn't started it: only then can the result mean it is gone.
    static func claudeResult(_ message: [String: Any], provider: String = AgentChatProvider.claude.name,
                             resuming: Bool = false) -> AgentTurnFailure {
        let errors = (message["errors"] as? [Any])?.compactMap { $0 as? String } ?? []
        let text = ([message["result"] as? String] + errors.map { Optional($0) }).compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        let status = (message["api_error_status"] as? NSNumber)?.intValue
        let subtype = message["subtype"] as? String
        if resuming, claudeResumeFoundNothing(text) {
            return failure(.sessionNotFound, provider: provider, detail: diagnostic(text), code: subtype)
        }
        if subtype == "error_max_turns" || subtype == "error_max_budget_usd" {
            let what = subtype == "error_max_turns" ? "the most turns it may take" : "its spending limit"
            return AgentTurnFailure(kind: .unknown, message: "\(provider) stopped after \(what) for one message.",
                                    detail: diagnostic(text), recovery: .retry, code: subtype)
        }
        return classify(text.isEmpty ? (subtype ?? "The turn failed.") : text, provider: provider, status: status,
                        code: (message["error"] as? String) ?? subtype)
    }

    /// A Codex `turn/completed` or `error` notification's error object.
    static func codexError(_ error: [String: Any]?) -> AgentTurnFailure {
        let text = error?["message"] as? String ?? "Codex turn failed."
        let info = error?["codexErrorInfo"]
        let code = (info as? String) ?? (info as? [String: Any])?.keys.sorted().first
        let kind: AgentTurnFailure.Kind?
        switch code {
        case "usageLimitExceeded", "rateLimitExceeded": kind = .usageLimit
        case "contextWindowExceeded": kind = .contextTooLong
        case "unauthorized": kind = .authenticationRequired
        case "serverOverloaded", "internalServerError", "responseStreamDisconnected", "responseStreamConnectionFailed": kind = .overloaded
        case "httpConnectionFailed": kind = .network
        default: kind = nil
        }
        let status = ((info as? [String: Any]).flatMap { $0.values.first as? [String: Any] }?["httpStatusCode"] as? NSNumber)?.intValue
        return classify(text, provider: "Codex", status: status, code: code, kind: kind)
    }

    /// An error an ACP agent answered with, by its code first: `auth_required` (-32000).
    /// `resource_not_found` (-32002) means a lost session only as the answer to loading or
    /// resuming one; see `acpSessionLoad`.
    static func acp(_ error: Error, provider: String) -> AgentTurnFailure {
        guard let acp = error as? AcpError else {
            if let typed = error as? AgentFailureError { return typed.failure }
            return classify(error.localizedDescription, provider: provider)
        }
        let kind: AgentTurnFailure.Kind? = acp.isAuthRequired ? .authenticationRequired : acp.isRateLimit ? .usageLimit : nil
        return classify(acp.message, provider: provider, code: String(acp.code), kind: kind)
    }

    /// An ACP agent's answer to `session/load` or `session/resume`: `resource_not_found`
    /// (-32002) says the session is gone; nil for any other error.
    static func acpSessionLoad(_ error: Error, provider: String) -> AgentTurnFailure? {
        guard let acp = error as? AcpError, acp.code == -32002 else { return nil }
        return failure(.sessionNotFound, provider: provider, detail: diagnostic(acp.message), code: String(acp.code))
    }

    /// What kind of failure `text` describes.
    static func kind(of text: String, status: Int? = nil, code: String? = nil) -> AgentTurnFailure.Kind {
        let lower = text.lowercased()
        let code = code?.lowercased() ?? ""
        func has(_ needles: String...) -> Bool { needles.contains { lower.contains($0) || code == $0 } }
        if has("was not found. install", "is not an executable file", "has no command to run", "command not found",
               "no such file or directory (os error 2)") { return .missingCLI }
        if status == 401 || status == 403 || has("authentication_error", "authentication_failed", "invalid api key", "please run /login",
               "not logged in", "oauth token has expired", "isn't signed in", "not signed in", "unauthorized", "invalid x-api-key",
               "credit balance is too low", "login required", "codex login", "please log in", "please sign in", "sign in with")
        { return .authenticationRequired }
        if status == 413 || has("prompt is too long", "prompt_too_long", "context_length_exceeded", "context window",
               "maximum context length", "input is too long", "exceed context limit", "model_context_window_exceeded") { return .contextTooLong }
        if has("usage limit", "rate_limit", "rate limit", "quota", "resource_exhausted", "too many requests", "limit reached")
            || status == 429 { return .usageLimit }
        if let status, [500, 502, 503, 504, 529].contains(status) { return .overloaded }
        if has("overloaded", "overloaded_error", "api_error", "internal server error", "service unavailable", "bad gateway",
               "server_error", "temporarily unavailable", "experiencing high demand") { return .overloaded }
        if has("stream disconnected before completion", "econnreset", "enotfound", "etimedout", "econnrefused", "eai_again", "fetch failed", "socket hang up",
               "getaddrinfo", "network error", "connection error", "unable to connect", "network is unreachable",
               "connection refused", "certificate has expired", "self signed certificate", "unable to get local issuer certificate") {
            return .network
        }
        return .unknown
    }

    /// The failure of `kind`, with AgentKit's sentence and recovery for it.
    static func failure(_ kind: AgentTurnFailure.Kind, provider: String, detail: String?, code: String? = nil) -> AgentTurnFailure {
        let message: String, recovery: AgentTurnFailure.Recovery?
        switch kind {
        case .authenticationRequired: (message, recovery) = ("\(provider) isn't signed in, or its sign-in expired.", .signIn)
        case .usageLimit: (message, recovery) = ("\(provider) reached its usage limit.", .waitForReset)
        case .overloaded: (message, recovery) = ("\(provider)'s service is overloaded or unavailable right now.", .retry)
        case .contextTooLong: (message, recovery) = ("The conversation is too long for the model's context window.", .compact)
        case .network: (message, recovery) = ("\(provider) couldn't reach its service.", .retry)
        case .missingCLI: (message, recovery) = ("\(provider) isn't installed, or its command can't be found.", .installCLI)
        case .sessionNotFound: (message, recovery) = ("\(provider) couldn't find its earlier session.", .retry)
        case .cancelled: (message, recovery) = ("The response was cancelled.", nil)
        case .processCrashed: (message, recovery) = ("\(provider) stopped unexpectedly.", .retry)
        default:
            // Unknown failures keep the provider's own first line, since nothing else says what happened.
            let line = detail.flatMap(headline)
            (message, recovery) = (line.map { "\(provider) couldn't finish this response: \($0)" }
                                   ?? "\(provider) couldn't finish this response.", .retry)
        }
        return AgentTurnFailure(kind: kind, message: message, detail: detail, recovery: recovery, code: code)
    }

    /// The provider's words for a disclosure: a JSON error's own message when it wraps one,
    /// redacted, bounded, and nil when it says nothing.
    static func diagnostic(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let bounded = trimmed.utf8.count > 16 * 1024 ? String(decoding: Array(trimmed.utf8.prefix(16 * 1024)), as: UTF8.self) : trimmed
        return AgentRedaction.redact(bounded)
    }

    /// A one-line, human sentence from `detail`: a nested JSON error's message, or its first
    /// line when that reads as prose rather than data.
    static func headline(_ detail: String) -> String? {
        if let message = nestedMessage(detail) { return clipped(message) }
        guard let line = detail.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces), !line.isEmpty,
              !line.hasPrefix("{"), !line.hasPrefix("["), !line.hasPrefix("at "), !line.contains("Error: {") else { return nil }
        return clipped(line)
    }

    /// The innermost `message` of a JSON error inside `text`, such as Claude's
    /// `API Error: 400 {"type":"error","error":{"message":"…"}}`.
    static func nestedMessage(_ text: String) -> String? {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
              let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any] else { return nil }
        var current: [String: Any]? = object
        var found: String?
        while let value = current {
            if let message = value["message"] as? String, !message.isEmpty { found = message }
            current = value["error"] as? [String: Any]
        }
        return found
    }

    private static func clipped(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return line.count > 200 ? String(line.prefix(199)) + "…" : line
    }
}
