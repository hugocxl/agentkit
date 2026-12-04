import AgentCore
import Foundation

/// How the conversation shows a typed failure (`AgentTurnFailure`): a short title for its
/// card, and the one action that helps, worded for a button.
///
/// Failures saved before they were typed have none of this; their notice text renders as
/// it always did.
enum AgentFailurePresentation {
    /// What the person can do about a failure from the pane, in the order the runtime
    /// suggests it. `retry` is also offered beside the others once they are done.
    enum Action: Equatable {
        /// Opens the provider's settings page, or runs its sign-in command.
        case signIn
        /// Sends the failed prompt again.
        case retry
        /// Compacts the conversation, then sends the failed prompt again.
        case compactAndRetry
        /// Opens the model picker.
        case chooseModel
        /// Opens the provider's settings, where it installs, or its documentation.
        case installCLI

        /// The button's title.
        var title: String {
            switch self {
            case .signIn: "Sign In…"
            case .retry: "Retry"
            case .compactAndRetry: "Compact and Retry"
            case .chooseModel: "Choose Model…"
            case .installCLI: "Set Up…"
            }
        }

        /// The button's help.
        func help(provider: String) -> String {
            switch self {
            case .signIn: "Sign \(provider) in, then retry the message"
            case .retry: "Send that prompt again as a new message"
            case .compactAndRetry: "Summarize the conversation with /compact, then send that prompt again"
            case .chooseModel: "Choose another model or provider for the next message"
            case .installCLI: "Install \(provider), or tell AgentKit where it is"
            }
        }
    }

    /// The action for a recovery the runtime suggested; nil for one this build doesn't know,
    /// or for waiting on a usage limit, which the pane's Resume at Reset covers.
    static func action(_ recovery: AgentTurnFailure.Recovery?) -> Action? {
        switch recovery {
        case .signIn?: .signIn
        case .retry?: .retry
        case .compact?: .compactAndRetry
        case .chooseModel?: .chooseModel
        case .installCLI?: .installCLI
        default: nil
        }
    }

    /// The card's title for a failure of `kind`.
    static func title(_ kind: AgentTurnFailure.Kind) -> String {
        switch kind {
        case .authenticationRequired: "Sign-in needed"
        case .usageLimit: "Usage limit reached"
        case .overloaded: "Service unavailable"
        case .contextTooLong: "Conversation too long"
        case .network: "Can't reach the service"
        case .missingCLI: "Agent not installed"
        case .sessionNotFound: "Session not found"
        case .cancelled: "Cancelled"
        case .processCrashed: "Agent stopped unexpectedly"
        default: "Agent failed"
        }
    }

    /// What "Show details" opens: the provider's diagnostic, with its code when the
    /// diagnostic doesn't already say it. Nil when there's nothing beyond the message.
    static func details(_ failure: AgentTurnFailure) -> String? {
        let detail = failure.detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = failure.code?.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if let detail, !detail.isEmpty, detail != failure.message { parts.append(detail) }
        if let code, !code.isEmpty, detail?.contains(code) != true { parts.append("Code: " + code) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// How long until `date`, for a usage limit's reset: `in 2h 14m`, `in 5m`, `in under a
    /// minute`; nil once it has passed.
    static func countdown(to date: Date, now: Date = Date()) -> String? {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        let minutes = Int((seconds / 60).rounded(.up))
        if minutes <= 1 { return seconds < 60 ? "in under a minute" : "in 1m" }
        if minutes < 60 { return "in \(minutes)m" }
        let hours = minutes / 60, rest = minutes % 60
        if hours >= 48 { return "in \(hours / 24) days" }
        return rest == 0 ? "in \(hours)h" : "in \(hours)h \(rest)m"
    }

    /// The first moment after `now` at which `countdown(to:now:)` reads differently, so a
    /// notice redraws only then; nil once `date` has passed.
    static func nextCountdownChange(to date: Date, now: Date = Date()) -> Date? {
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return nil }
        let minutes = Int((seconds / 60).rounded(.up))
        // Exactly a minute out reads "in 1m" and changes as soon as less is left.
        if minutes == 1, seconds >= 60 { return date.addingTimeInterval(-59.999) }
        // The whole minutes left once the text changes: a day fewer while it counts days,
        // else a minute fewer; at none it reads "in under a minute", or nothing at `date`.
        let next = minutes / 60 >= 48 ? (minutes / 1440) * 1440 - 1 : minutes - 1
        return date.addingTimeInterval(-Double(next * 60))
    }
}

/// How an approval's Always Allow names what it grants, from the runtime's scoped grant:
/// one command, a command prefix, one file or folder, one domain, or a whole tool.
enum AgentGrantPresentation {
    /// The longest subject a button names before it is shortened in the middle; the
    /// whole of it stays in the button's help.
    static let subjectLimit = 22

    /// The button's title, such as `Always Allow “git status”`, `Always Allow Edits to
    /// App.swift` or `Always Allow Fetches from example.com`. A whole-tool grant says
    /// so: `Always Allow Every Read`.
    static func title(_ grant: AgentApprovalGrant) -> String {
        guard let rule = grant.rule else { return "Always Allow Every \(toolName(grant.tool))" }
        switch AgentApprovalScope.subject(of: grant.tool) {
        case .command:
            if let prefix = grant.commandPrefix { return "Always Allow “\(clipped(prefix)) …”" }
            return "Always Allow “\(clipped(rule))”"
        case .path:
            // The whole path, shortened in the middle, so two folders of the same name differ.
            let path = grant.displayPath ?? rule
            let verb = grant.tool == "Write" ? "Writes" : "Edits"
            return grant.isFolder ? "Always Allow \(verb) in \(clippedPath(path))/" : "Always Allow \(verb) to \(clippedPath(path))"
        case .domain:
            let host = rule.hasPrefix("domain:") ? String(rule.dropFirst(7)) : rule
            return "Always Allow Fetches from \(clipped(host))"
        case .tool:
            return "Always Allow \(toolName(grant.tool)) (\(clipped(rule)))"
        }
    }

    /// The button's help: the runtime's own summary of the grant, in full.
    static func help(_ grant: AgentApprovalGrant) -> String {
        let broad = isWholeTool(grant) ? " Every \(toolName(grant.tool)) call runs without asking, not only this one." : ""
        return "Allows \(grant.summary) without asking for the rest of this conversation." + broad
    }

    /// Whether the grant covers every call of its tool rather than one command, file or site.
    static func isWholeTool(_ grant: AgentApprovalGrant) -> Bool { grant.rule == nil }

    /// A tool's name for people: an MCP tool's own name with its server, else as given.
    static func toolName(_ tool: String) -> String {
        let parts = tool.components(separatedBy: "__")
        if parts.count >= 3, parts[0] == "mcp" { return parts[2...].joined(separator: "__") + " (" + parts[1] + ")" }
        return tool
    }

    /// `path` within `subjectLimit` characters, keeping its last folders and name whole and
    /// replacing what leads to them with `…/`; the full path is in the button's help.
    static func clippedPath(_ path: String) -> String {
        guard path.count > subjectLimit else { return path }
        var tail = ""
        for component in path.split(separator: "/").reversed() {
            let next = tail.isEmpty ? String(component) : component + "/" + tail
            guard next.count + 2 <= subjectLimit else { break }
            tail = next
        }
        return tail.isEmpty ? clipped(path) : "…/" + tail
    }

    /// `text` on one line, shortened in the middle past `subjectLimit` characters.
    static func clipped(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        let flat = line.trimmingCharacters(in: .whitespaces) + (line == text ? "" : " …")
        guard flat.count > subjectLimit else { return flat }
        let head = (subjectLimit - 1) * 2 / 3, tail = subjectLimit - 1 - head
        return String(flat.prefix(head)) + "…" + String(flat.suffix(tail))
    }
}
