import Foundation

/// A client-generated identity is retained across retries, including reconnects.
public struct AgentPrompt: Codable, Hashable, Sendable, Identifiable {
    /// A UUID the client chooses and reuses on every retry, so a prompt resent after a reconnect is not delivered twice.
    public var id: String
    /// The message the person wrote.
    public var text: String
    /// The model for this message; nil keeps the conversation's.
    public var model: String?
    /// The reasoning effort for this message; nil keeps the provider's default.
    public var effort: AgentReasoningEffort?
    /// The kind of agent that should answer.
    public var provider: AgentChatProvider
    /// Which of the backend's providers of `provider`'s kind runs it; nil is the kind's built-in one.
    public var providerID: String?
    /// Whether the agent plans instead of making changes.
    public var planMode: Bool
    /// Files and images sent with the message, with their bytes.
    public var attachments: [AgentChatAttachment]
    /// A prompt; `id` must be a UUID.
    public init(id: String = UUID().uuidString, text: String, model: String?, effort: AgentReasoningEffort?,
                provider: AgentChatProvider, providerID: String? = nil, planMode: Bool, attachments: [AgentChatAttachment] = []) {
        self.id = id; self.text = text; self.model = model; self.effort = effort
        self.provider = provider; self.providerID = providerID; self.planMode = planMode; self.attachments = attachments
    }
    /// Throws `.badRequest` when the ID isn't a UUID or the text, attachments or settings are outside what a server accepts.
    public func validate() throws(ErrorCode) {
        guard UUID(uuidString: id) != nil else { throw .badRequest }
        try AgentChatRequest.send(session: SessionId(), text: text, model: model, reasoningEffort: effort,
                                  provider: provider, attachments: attachments, providerID: providerID).validate()
    }
}

/// Payload-free queue metadata is shared by all clients of the conversation.
public struct AgentQueuedPrompt: Codable, Hashable, Sendable, Identifiable {
    /// Where the prompt is: waiting, being handed to the provider, handed over with an unknown result, or failed.
    public enum State: String, Codable, Sendable { case queued, delivering, uncertain, failed }
    /// The prompt's ID, shared with the `AgentPrompt` it came from.
    public var id: String
    /// The message text.
    public var text: String
    /// The attachments' metadata; their bytes stay with the host.
    public var attachments: [AgentChatAttachmentDescriptor]
    /// Where the prompt is in delivery.
    public var state: State
    /// Increases with every change to the prompt, so a client can drop a stale update.
    public var revision: UInt64
    /// Why delivery failed, when it did.
    public var error: String?
    /// A queue entry for `prompt`.
    public init(prompt: AgentPrompt, state: State = .queued, revision: UInt64 = 0, error: String? = nil) {
        id = prompt.id; text = prompt.text; attachments = prompt.attachments.map(\.descriptor)
        self.state = state; self.revision = revision; self.error = error
    }
}

/// Questions an agent asks the person, each with its choices, answered together.
public struct AgentQuestionnaire: Codable, Hashable, Sendable {
    /// One choice of a question.
    public struct Option: Codable, Hashable, Sendable {
        /// The choice's text.
        public var label: String
        /// More on what choosing it means.
        public var description: String?
        /// An option; `description` is optional.
        public init(label: String, description: String? = nil) { self.label = label; self.description = description }
    }
    /// One question of a questionnaire.
    public struct Question: Codable, Hashable, Sendable, Identifiable {
        /// Identifies the question within its questionnaire; answers are keyed by it.
        public var id: String
        /// The question as the agent asked it.
        public var title: String
        /// The choices offered; empty for a free-text answer.
        public var options: [Option]
        /// Whether several choices may be picked.
        public var multiple: Bool
        /// Whether the answer is a secret, so a form should mask it.
        public var secret: Bool
        /// Whether the person must answer before sending.
        public var required: Bool
        /// A short label the provider gives the question, such as "Auth method"; older transcripts omit it.
        public var header: String?
        /// A question; only `id` and `title` are required.
        public init(id: String, title: String, options: [Option] = [], multiple: Bool = false,
                    secret: Bool = false, required: Bool = true, header: String? = nil) {
            self.id = id; self.title = title; self.options = options; self.multiple = multiple
            self.secret = secret; self.required = required; self.header = header
        }
    }
    /// The questions, in the order to ask them.
    public var questions: [Question]
    /// A questionnaire of `questions`.
    public init(questions: [Question]) { self.questions = questions }
    /// Throws `.badRequest` when there are no questions or too many, an ID or label repeats, or the text is too long.
    public func validate() throws(ErrorCode) {
        guard transcriptByteCount <= 64 * 1024, !questions.isEmpty, questions.count <= 12, Set(questions.map(\.id)).count == questions.count else { throw .badRequest }
        for q in questions {
            try AgentValidation.message(q.id, limit: 1024)
            try AgentValidation.message(q.title, limit: 8192)
            if let header = q.header { try AgentValidation.message(header, limit: 256) }
            guard q.options.count <= 32, Set(q.options.map(\.label)).count == q.options.count else { throw .badRequest }
            for option in q.options {
                try AgentValidation.message(option.label, limit: 4096)
                if let description = option.description { try AgentValidation.message(description, limit: 8192) }
            }
        }
    }
    /// Throws `.badRequest` unless `answers` name only the questionnaire's questions and, unless `cancelled`, every required one is answered within its limits.
    public func validate(answers: [String: [String]], cancelled: Bool) throws(ErrorCode) {
        guard Set(answers.keys).isSubset(of: Set(questions.map(\.id))) else { throw .badRequest }
        if cancelled { return }
        for question in questions {
            let values = answers[question.id] ?? []
            guard values.count <= (question.multiple ? 32 : 1),
                  !question.required || !values.isEmpty else { throw .badRequest }
            for value in values { try AgentValidation.message(value, limit: 16 * 1024) }
        }
    }
}

extension AgentQuestionnaire {
    /// An estimate of the questionnaire's size in the transcript's byte budget.
    public var transcriptByteCount: Int {
        questions.reduce(128) { bytes, question in
            bytes + 128 + question.id.utf8.count + question.title.utf8.count + (question.header?.utf8.count ?? 0)
                + question.options.reduce(0) { $0 + 64 + $1.label.utf8.count + ($1.description?.utf8.count ?? 0) }
        }
    }
}

/// Optional replacement settings when editing a pending prompt; attachments stay server-owned.
public struct AgentQueuedSettings: Codable, Hashable, Sendable {
    /// The model for the edited prompt; nil for the provider's default.
    public var model: String?
    /// The reasoning effort for the edited prompt.
    public var effort: AgentReasoningEffort?
    /// Whether the edited prompt plans instead of making changes.
    public var planMode: Bool
    /// Settings for an edited prompt.
    public init(model: String?, effort: AgentReasoningEffort?, planMode: Bool) {
        self.model = model; self.effort = effort; self.planMode = planMode
    }
}

/// The whole new content of a queued prompt. Attachments are listed in their new order:
/// kept ones by the ID the queue shows, new ones with their bytes.
public struct AgentQueuedEdit: Codable, Hashable, Sendable {
    /// One attachment of an edited prompt: one it already has or a new one.
    public enum Attachment: Codable, Hashable, Sendable {
        /// One of the prompt's current attachments.
        case keep(id: String)
        /// A new attachment, sent with its bytes.
        case add(AgentChatAttachment)
    }
    /// The prompt's new text.
    public var text: String
    /// Nil keeps the prompt's model, reasoning effort and plan mode.
    public var settings: AgentQueuedSettings?
    /// The prompt's attachments in their new order.
    public var attachments: [Attachment]
    /// An edit; `settings` nil keeps the prompt's own.
    public init(text: String, settings: AgentQueuedSettings? = nil, attachments: [Attachment]) {
        self.text = text; self.settings = settings; self.attachments = attachments
    }

    /// Checks what can be checked without the queued prompt: sizes, identities and that
    /// the prompt keeps text or an attachment.
    public func validate() throws(ErrorCode) {
        guard attachments.count <= AgentChatAttachment.maxCount, text.utf8.count <= 64 * 1024 else { throw .badRequest }
        let ids = attachments.map { attachment -> String in
            switch attachment {
            case .keep(let id): return id
            case .add(let added): return added.id
            }
        }
        guard Set(ids).count == ids.count, ids.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) else { throw .badRequest }
        let added = attachments.compactMap { attachment -> AgentChatAttachment? in
            if case .add(let added) = attachment { return added }
            return nil
        }
        try AgentChatAttachment.validate(added)
        if attachments.isEmpty { try AgentValidation.message(text, limit: 64 * 1024) }
        if let model = settings?.model { try AgentValidation.message(model, limit: 256) }
        try settings?.effort?.validate()
    }
}
