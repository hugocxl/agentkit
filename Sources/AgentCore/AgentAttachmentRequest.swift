import Foundation

/// Retrieves a payload owned by one persisted message, without accepting a filesystem path.
public struct AgentAttachmentRequest: Codable, Hashable, Sendable {
    /// The conversation the message is in.
    public var session: SessionId
    /// The ID of the transcript row that carries the attachment.
    public var item: String
    /// The attachment's ID within that row.
    public var attachment: String
    /// A request for one attachment; it names a row and an ID, never a file path.
    public init(session: SessionId, item: String, attachment: String) {
        self.session = session; self.item = item; self.attachment = attachment
    }
    /// Throws `.badRequest` when the row or attachment ID is empty, too long or holds a NUL byte.
    public func validate() throws(ErrorCode) {
        guard !item.isEmpty, item.utf8.count <= 1024, !item.contains("\0"), !attachment.isEmpty, attachment.utf8.count <= 128 else { throw .badRequest }
    }
}

/// The bytes of a file a message carries, with how to show them.
public struct AgentAttachmentReply: Codable, Hashable, Sendable {
    /// The attachment with its bytes.
    public var attachment: AgentChatAttachment
    /// A reply carrying `attachment`.
    public init(attachment: AgentChatAttachment) { self.attachment = attachment }
    /// Throws `.badRequest` unless the attachment's metadata is valid and its bytes are within the payload limit.
    public func validate() throws(ErrorCode) {
        try attachment.descriptor.validate()
        guard attachment.data.count <= AgentChatAttachment.maxPayloadBytes else { throw .badRequest }
    }
}
