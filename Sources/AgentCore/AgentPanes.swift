import Foundation
/// Last explicit composer choices; optional fields retain provider defaults.
public struct AgentComposerPreferences: Codable, Equatable, Sendable {
    /// The kind of agent last chosen.
    public var provider: AgentChatProvider
    /// Which of the backend's providers of `provider`'s kind; nil is its built-in one.
    public var providerID: String?
    /// The last model chosen; nil keeps the provider's default.
    public var model: String?
    /// The last reasoning effort chosen; nil keeps the provider's default.
    public var effort: AgentReasoningEffort?
    /// The last access mode chosen.
    public var access: AgentAccessMode?
    /// Preferences; only `provider` is required, and nil leaves the choice to the provider.
    public init(provider: AgentChatProvider, providerID: String? = nil, model: String?, effort: AgentReasoningEffort?, access: AgentAccessMode?) {
        self.provider = provider; self.providerID = providerID; self.model = model; self.effort = effort; self.access = access
    }
}
