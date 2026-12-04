import Foundation

/// Bytes travel to the project host, never a client-local file path.
public struct AgentChatAttachment: Codable, Hashable, Sendable, Identifiable {
    // 8 MiB expands to ~10.7 MiB base64, leaving ample envelope/escaped-text
    // space below the 16 MiB frame cap without introducing partial uploads.
    /// Retrieval supports tool images up to 10 MiB within the 16 MiB wire frame.
    public static let maxPayloadBytes = 10 * 1024 * 1024
    /// The largest a single attachment may be. 8 MiB expands to about 10.7 MiB as base64, which fits the wire frame.
    public static let maxFileBytes = 8 * 1024 * 1024
    /// The most all attachments of one message may total, which is the size of one file.
    public static let maxTotalBytes = 8 * 1024 * 1024
    /// The most attachments one message may carry.
    public static let maxCount = 10

    /// Identifies the attachment within its message; must be unique there.
    public var id: String
    /// The file name shown on the chip, at most 255 bytes and without control characters.
    public var name: String
    /// The content type, as printable ASCII.
    public var mimeType: String
    /// The bytes. They travel to the host that runs the agent; a client-local path never does.
    public var data: Data

    /// An attachment; `validate(_:)` checks its limits.
    public init(id: String = UUID().uuidString, name: String, mimeType: String, data: Data) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.data = data
    }

    /// The metadata the transcript keeps in place of the bytes.
    public var descriptor: AgentChatAttachmentDescriptor {
        .init(id: id, name: name, mimeType: mimeType, byteCount: data.count)
    }

    /// Throws `.badRequest` when there are too many attachments, an ID repeats, or one file or the total exceeds its limit.
    public static func validate(_ attachments: [Self]) throws(ErrorCode) {
        guard attachments.count <= maxCount,
              Set(attachments.map(\.id)).count == attachments.count else { throw .badRequest }
        var total = 0
        for attachment in attachments {
            try attachment.descriptor.validate()
            guard attachment.data.count <= maxFileBytes else { throw .badRequest }
            total += attachment.data.count
            guard total <= maxTotalBytes else { throw .badRequest }
        }
    }
}

/// Lightweight persisted transcript metadata. Payloads are kept only in host storage.
public struct AgentChatAttachmentDescriptor: Codable, Hashable, Sendable, Identifiable {
    /// Identifies the attachment within its message.
    public var id: String
    /// The file name shown on the chip.
    public var name: String
    /// The content type.
    public var mimeType: String
    /// The size of the bytes kept in host storage.
    public var byteCount: Int

    /// A descriptor of an attachment's metadata.
    public init(id: String, name: String, mimeType: String, byteCount: Int) {
        self.id = id
        self.name = name
        self.mimeType = mimeType
        self.byteCount = byteCount
    }

    /// Throws `.badRequest` unless the ID, name and content type are within their length limits, the name has no control characters, and the size is between 0 and `maxPayloadBytes`.
    public func validate() throws(ErrorCode) {
        guard !id.isEmpty, id.utf8.count <= 128,
              !name.isEmpty, name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !mimeType.isEmpty, mimeType.utf8.count <= 128,
              mimeType.utf8.allSatisfy({ $0 > 32 && $0 < 127 }),
              byteCount >= 0, byteCount <= AgentChatAttachment.maxPayloadBytes else { throw .badRequest }
    }

    /// An estimate of the descriptor's size in the transcript's byte budget.
    public var transcriptByteCount: Int { 128 + id.utf8.count + name.utf8.count + mimeType.utf8.count }
}
