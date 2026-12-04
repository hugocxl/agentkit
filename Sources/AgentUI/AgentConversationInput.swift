import AppKit
import AgentCore

/// What a host puts into a conversation for the person: a prompt sent on their behalf, or
/// text and files added to the composer for them to finish.
extension AgentPaneController {
    /// Sends `text` and `attachments` as the person's next message, with the provider,
    /// model and effort the composer shows, leaving the draft as it is. The backend queues it
    /// while a turn runs.
    func submitPrompt(_ text: String, attachments: [AgentChatAttachment]) async throws {
        guard !disposed else { throw ModelError("The conversation was closed.") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty else {
            throw ModelError("There is nothing to send.")
        }
        guard attachments.isEmpty || capabilities.contains(.attachments) else { throw ModelError(Self.attachmentsUnavailable) }
        // Idempotent, and needed when the host sends before the pane first read its conversation.
        if !created { _ = try await request(.create(session: session, project: project, provider: provider)) }
        let prompt = AgentPrompt(text: text, model: selection.model, effort: reasoningEffort, provider: selection.provider,
                                 providerID: selection.providerKey, planMode: snapshot?.planMode == true, attachments: attachments)
        // The pane shows the turn as the backend reports it, like any other change.
        _ = try await request(.submit(session: session, prompt: prompt))
    }

    /// Inserts `text` at the composer's insertion point and adds `attachments` to the draft,
    /// without sending, so the person can review and finish the message.
    func insertIntoComposer(_ text: String, attachments: [AgentChatAttachment]) {
        guard !disposed else { return }
        if !text.isEmpty {
            let composer = surface.composer
            composer.insertText(text, replacementRange: composer.selectedRange())
            saveDraft()
            updateControls()
        }
        guard !attachments.isEmpty else { return }
        guard capabilities.contains(.attachments) else { showComposerError(Self.attachmentsUnavailable); return }
        prepareAttachments {
            // Images get the thumbnail and normalization a pasted image gets, under their own name.
            try attachments.map { attachment in
                guard attachment.mimeType.hasPrefix("image/") else {
                    return AgentDraftAttachment(id: attachment.id, name: attachment.name, mimeType: attachment.mimeType, data: attachment.data)
                }
                let image = try AgentAttachmentImporter.fromImage(data: attachment.data, mimeType: attachment.mimeType)
                return AgentDraftAttachment(id: attachment.id, name: attachment.name, mimeType: image.mimeType,
                                            data: image.data, thumbnail: image.thumbnail)
            }.reduce(into: AgentAttachmentIntake()) { $0.attachments.append($1) }
        }
    }
}
