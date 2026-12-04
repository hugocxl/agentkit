import Foundation

/// Lists server-local skills for the selected project's composer. No arbitrary path reads.
public struct AgentComposerContextRequest: Hashable, Codable, Sendable {
    /// The project whose folder the skills are read from.
    public var project: ProjectId
    /// The kind of provider to ask.
    public var provider: AgentChatProvider
    /// Reads the skills again instead of answering from what was discovered last.
    public var forceRefresh: Bool?

    /// A request; `forceRefresh` is optional.
    public init(project: ProjectId, provider: AgentChatProvider, forceRefresh: Bool? = nil) {
        self.project = project
        self.provider = provider
        self.forceRefresh = forceRefresh
    }
}

/// A skill the provider offers in a project, for the composer's suggestions.
public struct AgentComposerSkill: Hashable, Codable, Sendable, Identifiable {
    /// Identifies the skill within the reply.
    public var id: String
    /// The name the person types after `/skill:`.
    public var name: String
    /// What the skill is for, shown in the completion menu.
    public var description: String
    /// Where the skill's file is on the server.
    public var path: ServerPath
    /// Full skill text, including frontmatter, bounded to 32 KiB UTF-8.
    public var instructions: String

    /// A skill; `instructions` is its full text, cut to `maxInstructionBytes`.
    public init(id: String, name: String, description: String, path: ServerPath, instructions: String) {
        self.id = id
        self.name = name
        self.description = description
        self.path = path
        self.instructions = instructions
    }
}

/// The slash commands and skills a provider offers in a project.
public struct AgentComposerContextReply: Hashable, Codable, Sendable {
    /// The most skills one reply lists.
    public static let maxSkills = 128
    /// The most bytes of one skill's instructions.
    public static let maxInstructionBytes = 32 * 1024
    /// Includes metadata and instructions (before JSON escaping).
    public static let maxCatalogBytes = 128 * 1024
    /// The skills, in the order the menu shows them.
    public var skills: [AgentComposerSkill]
    /// The provider's slash commands; nil from servers that predate it.
    public var commands: [AgentCommandDescriptor]?
    /// A line to show when discovery fell back or left something out.
    public var discoveryNotice: String?
    /// Some entries were omitted because discovery or content limits were reached.
    public var truncated: Bool

    /// A reply of `skills`; `truncated` says some were left out.
    public init(skills: [AgentComposerSkill], truncated: Bool = false) {
        self.skills = skills
        self.truncated = truncated
    }

    /// Throws `.badRequest` when there are too many skills or commands, a path isn't absolute, or the catalog exceeds its byte limits.
    public func validate() throws(ErrorCode) {
        if let commands {
            guard commands.count <= 256, commands.allSatisfy(\.isValid) else { throw .badRequest }
        }
        guard (discoveryNotice?.utf8.count ?? 0) <= 2048 else { throw .badRequest }
        guard skills.count <= Self.maxSkills else { throw .badRequest }
        var total = 0
        var ids = Set<String>()
        for skill in skills {
            try skill.path.validateAbsolute()
            guard !skill.id.isEmpty, skill.id.utf8.count <= 4096,
                  !skill.name.isEmpty, skill.name.utf8.count <= 128,
                  skill.name.unicodeScalars.allSatisfy({
                      CharacterSet.alphanumerics.contains($0) || "-_.:".unicodeScalars.contains($0)
                  }), skill.description.utf8.count <= 2048,
                  !skill.instructions.isEmpty, !skill.instructions.utf8.contains(0),
                  skill.instructions.utf8.count <= Self.maxInstructionBytes,
                  ids.insert(skill.id).inserted else { throw .badRequest }
            total += skill.id.utf8.count + skill.name.utf8.count + skill.description.utf8.count
                + skill.path.byteCount + skill.instructions.utf8.count
            if total > Self.maxCatalogBytes { throw .badRequest }
        }
    }
}
