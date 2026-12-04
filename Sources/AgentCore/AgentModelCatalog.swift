import Foundation

/// Asks for the models and reasoning efforts a provider offers in a project.
public struct AgentModelCatalogRequest: Hashable, Codable, Sendable {
    /// The project whose folder the provider runs in.
    public var project: ProjectId
    /// The kind of provider to ask.
    public var provider: AgentChatProvider
    /// Asks the provider again instead of answering from what it last said.
    public var forceRefresh: Bool
    /// One of the backend's providers of `provider`'s kind; nil is the kind's built-in one.
    /// The reply lists its models in the user's order with custom ones added; backends
    /// that predate it list the built-in provider's models as reported.
    public var providerID: String?
    /// Also lists the models the user hid from the menu.
    public var includeHidden: Bool

    /// A request; every part but `project` and `provider` is optional.
    public init(project: ProjectId, provider: AgentChatProvider, forceRefresh: Bool = false,
                providerID: String? = nil, includeHidden: Bool = false) {
        self.project = project
        self.provider = provider
        self.forceRefresh = forceRefresh
        self.providerID = providerID
        self.includeHidden = includeHidden
    }

    private enum CodingKeys: String, CodingKey { case project, provider, forceRefresh, providerID, includeHidden }

    /// Reads a request, with the parts older clients leave out defaulting to false or nil.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        project = try container.decode(ProjectId.self, forKey: .project)
        provider = try container.decode(AgentChatProvider.self, forKey: .provider)
        forceRefresh = try container.decodeIfPresent(Bool.self, forKey: .forceRefresh) ?? false
        providerID = try container.decodeIfPresent(String.self, forKey: .providerID)
        includeHidden = try container.decodeIfPresent(Bool.self, forKey: .includeHidden) ?? false
    }
}

/// A model a provider offers, with the reasoning efforts it takes.
public struct AgentModelDescriptor: Hashable, Codable, Sendable, Identifiable {
    /// The ID the provider takes for the model, as `AgentChatSnapshot.model` carries it.
    public var id: String
    /// The label the model menu shows.
    public var title: String
    /// The concrete model an alias stands for, when the provider says.
    public var resolvedModel: String?
    /// Whether the provider uses it when none is chosen.
    public var isDefault: Bool
    /// The reasoning efforts it takes; empty when it has none to choose.
    public var reasoningEfforts: [AgentReasoningEffort]
    /// The effort the provider uses when none is chosen.
    public var defaultReasoningEffort: AgentReasoningEffort?

    /// A model; only `id`, `title` and `reasoningEfforts` are required.
    public init(id: String, title: String, reasoningEfforts: [AgentReasoningEffort],
                defaultReasoningEffort: AgentReasoningEffort? = nil, resolvedModel: String? = nil,
                isDefault: Bool = false) {
        self.id = id
        self.title = title
        self.resolvedModel = resolvedModel
        self.isDefault = isDefault
        self.reasoningEfforts = reasoningEfforts
        self.defaultReasoningEffort = defaultReasoningEffort
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, resolvedModel, isDefault, reasoningEfforts, defaultReasoningEffort
    }

    /// Reads a model; `isDefault` defaults to false when missing.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        resolvedModel = try container.decodeIfPresent(String.self, forKey: .resolvedModel)
        isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        reasoningEfforts = try container.decode([AgentReasoningEffort].self, forKey: .reasoningEfforts)
        defaultReasoningEffort = try container.decodeIfPresent(AgentReasoningEffort.self, forKey: .defaultReasoningEffort)
    }
}

/// The models a provider offers, in its order.
public struct AgentModelCatalogReply: Hashable, Codable, Sendable {
    /// The most models a reply may list.
    public static let maxModels = 256
    /// The models, in the order the menu shows them.
    public var models: [AgentModelDescriptor]
    /// Discovery mechanism only; never contains account identity or filesystem paths.
    public var source: String?

    /// A reply of `models`; `source` names how they were found.
    public init(models: [AgentModelDescriptor], source: String? = nil) {
        self.models = models
        self.source = source
    }

    /// Throws `.badRequest` when there are too many models, an ID or title is empty, oversized or repeats, or an effort is invalid or repeats.
    public func validate() throws(ErrorCode) {
        guard models.count <= Self.maxModels, (source?.utf8.count ?? 0) <= 64 else { throw .badRequest }
        var ids = Set<String>()
        for model in models {
            guard !model.id.isEmpty, model.id.utf8.count <= 256, !model.id.utf8.contains(0),
                  !model.title.isEmpty, model.title.utf8.count <= 512, !model.title.utf8.contains(0),
                  (model.resolvedModel?.utf8.count ?? 0) <= 256,
                  model.resolvedModel?.utf8.contains(0) != true,
                  model.reasoningEfforts.count <= 32,
                  Set(model.reasoningEfforts).count == model.reasoningEfforts.count,
                  ids.insert(model.id).inserted else { throw .badRequest }
            for effort in model.reasoningEfforts { try effort.validate() }
            try model.defaultReasoningEffort?.validate()
        }
    }
}
