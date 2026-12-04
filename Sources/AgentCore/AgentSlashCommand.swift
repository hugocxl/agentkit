import Foundation

/// A leading slash invocation, shared by the composer and provider adapters.
public struct AgentSlashCommand: Equatable, Sendable {
    /// The command's name without the slash.
    public var name: String
    /// The text after the name, trimmed.
    public var arguments: String

    /// Reads a leading `/name` from `text`; nil when the text isn't a command or the name isn't valid.
    public init?(text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let token = text.dropFirst().prefix { !$0.isWhitespace }
        guard Self.validName(String(token)) else { return nil }
        name = String(token)
        arguments = String(text.dropFirst(token.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether `name` is 1 to 128 bytes of letters, digits and `-_:.`.
    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || "-_:.".unicodeScalars.contains($0)
        }
    }

    /// The commands the conversation itself runs, such as `/clear` and `/model`, which never go to the provider.
    public static let localNames: Set<String> = [
        "clear", "new", "resume", "skills", "status", "plan", "copy", "export", "help", "fork",
        "outline", "previous-prompt", "next-prompt", "model", "effort", "attach", "stop", "clear-draft", "stash", "stashes"
    ]

    /// The providers' own commands whose terminal UI or settings are not represented by an
    /// agent pane. Plugin commands (`plugin:command`) are left out: whether one draws in the
    /// terminal can't be told from its name, and AgentKit can't track every plugin, so a host
    /// that knows of one lists it in `validationError(provider:commands:hasAttachments:descriptors:unavailable:)`'s
    /// `unavailable`, which AgentUI fills from `AgentHostServices.unavailableSlashCommands`.
    public static let unavailableNames: Set<String> = [
        "agents", "auto-mode-setup", "color", "extra-usage", "fast", "focus", "heapdump", "workflow-launch-exec",
        "config", "settings", "reset", "import", "plugin-authoring", "update-config",
        "fewer-permission-prompts", "statusline", "terminal-setup", "vim", "theme"
    ]

    /// Whether the pane can't show what the command does, so it is refused whatever the provider says.
    public static func unavailable(_ name: String) -> Bool {
        unavailable(name, also: [])
    }

    /// Whether the pane can't show what the command does, counting the host's own `also` list.
    public static func unavailable(_ name: String, also hostNames: Set<String>) -> Bool {
        name.hasPrefix("__") || unavailableNames.contains(name) || hostNames.contains(name)
    }

    /// Ordinary absolute paths must remain usable as prompts.
    public var isPath: Bool {
        ["tmp", "Users", "Applications", "Library", "System", "Volumes", "private", "usr", "opt", "var", "etc", "dev"].contains(name)
    }

    /// The reason this command can't run now, worded for the person, or nil when it can: unavailable, a conversation action, unknown to the provider, given attachments it can't take, or given arguments it rejects.
    /// `unavailable` adds the host's own commands, such as a plugin's, to `unavailableNames`.
    public func validationError(provider: AgentChatProvider, commands: [String], hasAttachments: Bool = false,
                                descriptors: [AgentCommandDescriptor] = [], unavailable hostNames: Set<String> = []) -> String? {
        if isPath { return nil }
        if Self.unavailable(name, also: hostNames) { return "/\(name) is not available here. Use the provider's terminal interface." }
        if Self.localNames.contains(name) { return "/\(name) is a conversation action. Run it from the conversation composer." }
        if let canonical = descriptors.first(where: { $0.names.contains(name) })?.name, canonical != name {
            if Self.unavailable(canonical, also: hostNames) { return "/\(name) is not available here. Use the provider's terminal interface." }
            if Self.localNames.contains(canonical) { return "Use /\(canonical) in this pane instead of /\(name)." }
        }
        if name.hasPrefix("skill:") { return nil }
        guard commands.contains(name) || (provider == .claude && ["compact", "context", "cost", "usage"].contains(name)) else {
            return "Unknown command /\(name). Use /help to see available commands."
        }
        let attachmentFree: Set<String> = ["compact", "review", "context", "cost", "usage", "mcp", "autocompact",
            "output-style", "advisor", "reload-plugins", "reload-skills", "rename", "usage-credits", "recap", "skill-doctor", "list-agents"]
        if hasAttachments, provider == .codex || attachmentFree.contains(name) { return "/\(name) does not accept attachments. Remove them or send them in a separate message." }
        if provider == .codex {
            if name == "compact", !arguments.isEmpty { return "Codex /compact does not accept instructions. Use /compact without arguments." }
            if name == "review", !arguments.isEmpty,
               !arguments.hasPrefix("branch "), !arguments.hasPrefix("commit ") {
                return "Use /review, /review branch <name>, or /review commit <sha>."
            }
        }
        return nil
    }
}

/// Provider metadata is optional so older servers can continue sending command names.
public struct AgentCommandDescriptor: Codable, Hashable, Sendable {
    /// The command's name, without the slash.
    public var name: String
    /// What it does, for the completion menu.
    public var description: String
    /// A hint for its arguments, shown after the name.
    public var argumentHint: String?
    /// Whether the command is a skill.
    public var isSkill: Bool?
    /// Other names that run the same command.
    public var aliases: [String]?

    /// A descriptor; only `name` and `description` are required.
    public init(name: String, description: String, argumentHint: String? = nil, isSkill: Bool? = nil, aliases: [String]? = nil) {
        self.name = name; self.description = description; self.argumentHint = argumentHint; self.isSkill = isSkill; self.aliases = aliases
    }

    /// The name and every alias.
    public var names: [String] { [name] + (aliases ?? []) }

    /// Whether the names and lengths are within what a client accepts.
    public var isValid: Bool {
        AgentSlashCommand.validName(name) && description.utf8.count <= 2048 && (argumentHint?.utf8.count ?? 0) <= 512
            && (aliases?.count ?? 0) <= 16 && (aliases ?? []).allSatisfy(AgentSlashCommand.validName)
    }
}
