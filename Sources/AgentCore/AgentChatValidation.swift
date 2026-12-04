import Foundation

extension AgentChatRequest {
    /// Throws `.badRequest` when a request carries values outside the limits a server accepts, so a transport can refuse it before acting.
    public func validate() throws(ErrorCode) {
        switch self {
        case .submit(_, let prompt): try prompt.validate()
        case .editQueued(_, let id, let text, _, let settings):
            if let model = settings?.model { try AgentValidation.message(model, limit: 256) }
            try settings?.effort?.validate()
            guard UUID(uuidString: id) != nil else { throw .badRequest }
            try AgentValidation.message(text, limit: 64 * 1024)
        case .updateQueued(_, let id, let edit, _):
            guard UUID(uuidString: id) != nil else { throw .badRequest }
            try edit.validate()
        case .removeQueued(_, let id, _), .deliverQueued(_, let id, _):
            guard UUID(uuidString: id) != nil else { throw .badRequest }
        case .moveQueued(_, let id, let before, _):
            guard UUID(uuidString: id) != nil, UUID(uuidString: before) != nil, id != before else { throw .badRequest }
        case .resumeQueue: break
        case .answer(_, let request, let answers, _):
            try AgentValidation.message(request, limit: 1024)
            guard answers.count <= 12 else { throw .badRequest }
            for (id, values) in answers {
                try AgentValidation.message(id, limit: 1024)
                guard values.count <= 32 else { throw .badRequest }
                for value in values { try AgentValidation.message(value, limit: 16 * 1024) }
            }

        case .send(_, let text, let model, let effort, _, let attachments, let providerID):
            try AgentChatAttachment.validate(attachments ?? [])
            if let providerID { try AgentValidation.message(providerID, limit: 64) }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !(attachments ?? []).isEmpty {
                guard text.utf8.count <= 64 * 1024 else { throw .badRequest }
            } else {
                try AgentValidation.message(text, limit: 64 * 1024)
            }
            if let model { try AgentValidation.message(model, limit: 256) }
            try effort?.validate()
        case .approve(_, let request, let allow, let always, let reason):
            try AgentValidation.message(request, limit: 1024)
            if always == true, !allow { throw .badRequest }
            if let reason {
                guard !allow else { throw .badRequest }
                try AgentValidation.message(reason, limit: 4096)
            }
        case .clear(let session, let from, _), .fork(let session, let from, _):
            guard session != from else { throw .badRequest }
        case .decide(_, let request, let decision, let answers):
            try AgentValidation.message(request, limit: 1024)
            try AgentValidation.message(decision, limit: 256)
            guard (answers?.count ?? 0) <= 12 else { throw .badRequest }
            for (id, values) in answers ?? [:] {
                try AgentValidation.message(id, limit: 1024)
                guard values.count <= 32 else { throw .badRequest }
                for value in values { try AgentValidation.message(value, limit: 16 * 1024) }
            }
        case .retryTurn(_, let turn), .scheduleRetry(_, let turn, _):
            try AgentValidation.message(turn, limit: 1024)
        case .create, .read, .interrupt, .close, .setAccess, .setPlan:
            break
        }
    }
}

extension AgentChatSnapshot {
    /// Throws `.badRequest` when a snapshot's fields are outside the limits a client accepts.
    public func validate() throws(ErrorCode) {
        try reasoningEffort?.validate()
        if let commandDescriptors {
            guard commandDescriptors.count <= 256, commandDescriptors.allSatisfy(\.isValid) else { throw .badRequest }
        }
        guard items.count <= 512,
              items.reduce(0, { $0 + $1.transcriptByteCount }) <= 512 * 1024,
              items.allSatisfy({ $0.id.utf8.count <= 1024 }),
              (providerSession?.utf8.count ?? 0) <= 4096,
              (model?.utf8.count ?? 0) <= 256,
              (resolvedModel?.utf8.count ?? 0) <= 256 else { throw .badRequest }
        if let contextUsage {
            guard contextUsage.usedTokens >= 0,
                  contextUsage.contextWindow.map({ $0 > 0 }) ?? true else { throw .badRequest }
        }
        if let turns {
            let users = Set(items.filter { $0.kind == .user }.map(\.id))
            guard turns.count <= 512,
                  turns.allSatisfy({ turn in
                      users.contains(turn.userItemID) && (turn.completedAt.map { $0 >= turn.startedAt } ?? true)
                          && (turn.waited.map { $0.isFinite && $0 >= 0 } ?? true)
                  }) else {
                throw .badRequest
            }
        }
        guard (subagents?.count ?? 0) <= AgentSubagent.maxCount else { throw .badRequest }
        for subagent in subagents ?? [] { try subagent.validate() }
        guard (queuedPrompts?.count ?? 0) <= 16 else { throw .badRequest }
        for prompt in queuedPrompts ?? [] {
            guard UUID(uuidString: prompt.id) != nil, prompt.text.utf8.count <= 64 * 1024,
                  (prompt.error?.utf8.count ?? 0) <= 8192, prompt.attachments.count <= AgentChatAttachment.maxCount else { throw .badRequest }
            for attachment in prompt.attachments { try attachment.validate() }
        }
        for turn in turns ?? [] {
            try turn.checkpoint?.validate()
            try turn.rateLimit?.validate()
            guard (turn.checkpointStatus?.reason?.utf8.count ?? 0) <= AgentTurnCheckpointStatus.maxReasonBytes else { throw .badRequest }
        }
        for item in items {
            try item.questionnaire?.validate()
            try item.interaction?.validate()
            if let context = item.workContext {
                guard [context.runID, context.providerTurnID, context.itemType, context.sourceStatus, context.toolNonExecutionKind, context.requestKind, context.planStatus]
                    .allSatisfy({ ($0?.utf8.count ?? 0) <= 4096 && $0?.contains("\0") != true }) else { throw .badRequest }
                guard [context.beforeTokenCount, context.afterTokenCount].allSatisfy({
                    guard let count = $0 else { return true }
                    return count >= 0 && count <= 9_007_199_254_740_991
                }) else { throw .badRequest }
            }
            if let attachments = item.attachments {
                guard attachments.count <= AgentChatAttachment.maxCount else { throw .badRequest }
                for attachment in attachments { try attachment.validate() }
            }
        }
        // Include JSON escaping and leave room for the reply envelope.
        guard let encoded = try? WireJSON.encode(self), encoded.count < AgentLimits.maxFrame - 1024 else {
            throw .badRequest
        }
    }
}

extension AgentChatItem {
    /// Counts duplicated compatibility text and structured metadata, not just visible prose.
    public var transcriptByteCount: Int {
        text.utf8.count + (detail?.utf8.count ?? 0) + (tool?.transcriptByteCount ?? 0)
            + (attachments ?? []).reduce(0) { $0 + $1.transcriptByteCount }
            + (questionnaire?.transcriptByteCount ?? 0)
            + (interaction?.transcriptByteCount ?? 0)
            + (failure?.transcriptByteCount ?? 0)
            + (grant.map { 32 + $0.tool.utf8.count + ($0.rule?.utf8.count ?? 0) } ?? 0)
            + (createdAt == nil ? 0 : 48) + (updatedAt == nil ? 0 : 48)
            + (workContext.map { context in
                400 + [context.runID, context.providerTurnID, context.itemType, context.sourceStatus, context.toolNonExecutionKind, context.requestKind, context.planStatus]
                    .reduce(0) { $0 + ($1?.utf8.count ?? 0) }
            } ?? 0)
    }
}

extension AgentToolActivity {
    /// Includes a conservative allowance for JSON keys, dates and collection structure.
    public var transcriptByteCount: Int {
        var bytes = 512 + (name?.utf8.count ?? 0) + (input?.utf8.count ?? 0) + (output?.utf8.count ?? 0)
        for path in filePaths ?? [] { bytes += 8 + path.utf8.count }
        for url in urls ?? [] { bytes += 8 + url.utf8.count }
        for change in fileChanges ?? [] {
            bytes += 64 + change.path.utf8.count + (change.diff?.utf8.count ?? 0) + (change.kind?.utf8.count ?? 0)
        }
        for pattern in searchPatterns ?? [] { bytes += 8 + pattern.utf8.count }
        for result in webResults ?? [] {
            bytes += 64 + (result.title?.utf8.count ?? 0) + (result.url?.utf8.count ?? 0) + (result.snippet?.utf8.count ?? 0)
        }
        if let details = fileSearchDetails {
            bytes += 64 + (details.pattern?.utf8.count ?? 0)
            for result in details.results ?? [] {
                bytes += 128 + result.fileName.utf8.count + (result.preview?.utf8.count ?? 0)
            }
        }
        if let details = fileChangeDetails {
            bytes += 128 + details.fileName.utf8.count + (details.diff?.utf8.count ?? 0)
            for operation in details.operations ?? [] {
                bytes += 128 + operation.operation.utf8.count + operation.path.utf8.count + (operation.oldPath?.utf8.count ?? 0)
                    + (operation.fileType?.utf8.count ?? 0) + (operation.mimeType?.utf8.count ?? 0)
            }
        }
        return bytes
    }
}
