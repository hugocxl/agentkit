import Foundation

/// Provider-reported context for the latest model request, not cumulative billed usage.
public struct AgentContextUsage: Codable, Hashable, Sendable {
    /// Tokens in the context of the latest request.
    public var usedTokens: Int
    /// Nil when the provider has not reported a capacity; clients must not invent a percentage.
    public var contextWindow: Int?

    /// Usage of `usedTokens`; `contextWindow` is nil when the provider hasn't said.
    public init(usedTokens: Int, contextWindow: Int? = nil) {
        self.usedTokens = usedTokens
        self.contextWindow = contextWindow
    }
}
