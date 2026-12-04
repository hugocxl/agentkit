import Foundation

/// Provider/app identities used by the pinned conversation timeline. Missing data
/// remains unknown; display labels never manufacture retry or item boundaries.
public struct AgentChatWorkContext: Codable, Hashable, Sendable {
    /// The server's accepted native turn identity, distinct from a provider turn ID.
    public var runID: String?
    /// The provider's own ID for the turn the item belongs to.
    public var providerTurnID: String?
    /// What the item is within the provider's stream. The runtime also tags rows it wrote with it; see `AgentChatItem.isAutomaticTurn`.
    public var itemType: String?
    /// The provider's own status word for the item.
    public var sourceStatus: String?
    /// Why a tool call never ran, when it didn't.
    public var toolNonExecutionKind: String?
    /// The kind of provider request the item relates to, when it has one.
    public var requestKind: String?
    /// The token count before a compaction, on the item that reports one.
    public var beforeTokenCount: Int?
    /// The token count after a compaction, on the item that reports one.
    public var afterTokenCount: Int?
    /// Presentation state of an observed plan; never a provider run/attempt ID.
    public var planStatus: String?
    /// A work context; every part is optional because providers report different ones.
    public init(runID: String? = nil, providerTurnID: String? = nil,
                itemType: String? = nil, sourceStatus: String? = nil, toolNonExecutionKind: String? = nil, requestKind: String? = nil,
                beforeTokenCount: Int? = nil, afterTokenCount: Int? = nil, planStatus: String? = nil) {
        self.runID = runID; self.providerTurnID = providerTurnID
        self.itemType = itemType
        self.sourceStatus = sourceStatus; self.toolNonExecutionKind = toolNonExecutionKind; self.requestKind = requestKind
        self.beforeTokenCount = beforeTokenCount; self.afterTokenCount = afterTokenCount
        self.planStatus = planStatus
    }
}
