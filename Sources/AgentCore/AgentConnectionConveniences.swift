import Foundation

/// The common requests as plain async calls, so a host drives a conversation without
/// spelling out `AgentChatRequest`s:
///
/// ```swift
/// let connection = workspace.resume()
/// _ = try await connection.send("Explain this project")
/// for try await snapshot in connection.snapshots() {
///     render(snapshot)
/// }
/// ```
///
/// Each returns the conversation as the backend has it after the request, and throws what
/// the backend throws, such as a `ServiceError`.
extension AgentConnection {
    /// The conversation as it is now.
    public func snapshot() async throws -> AgentChatSnapshot {
        try await request(.read(session: session))
    }

    /// Sends `text` on this connection's provider; it starts a turn, or joins or waits for
    /// the one running as the backend decides. Nil `model` and `reasoningEffort` use the
    /// provider's defaults.
    @discardableResult
    public func send(_ text: String, model: String? = nil, reasoningEffort: AgentReasoningEffort? = nil,
                     attachments: [AgentChatAttachment] = []) async throws -> AgentChatSnapshot {
        try await request(.send(session: session, text: text, model: model, reasoningEffort: reasoningEffort,
                                provider: provider, attachments: attachments.isEmpty ? nil : attachments, providerID: providerID))
    }

    /// Stops the running turn.
    @discardableResult
    public func interrupt() async throws -> AgentChatSnapshot {
        try await request(.interrupt(session: session))
    }

    /// Answers the approval of item `request`; `always` also allows such calls for the rest
    /// of the conversation where the provider can, and `reason` tells the agent why it was denied.
    @discardableResult
    public func approve(_ request: String, allow: Bool, always: Bool = false, reason: String? = nil) async throws -> AgentChatSnapshot {
        try await self.request(.approve(session: session, request: request, allow: allow, always: always ? true : nil, reason: reason))
    }

    /// The conversation now, then again each time it changes, coalesced so a slow reader
    /// gets the latest state rather than a backlog. It ends when the backend's change
    /// stream ends, and throws when a read fails; cancelling the reading task stops it.
    public func snapshots() -> AsyncThrowingStream<AgentChatSnapshot, Error> {
        let changes = observe()
        let read = request, session = session
        return AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let reading = Task {
                do {
                    var current = try await read(.read(session: session))
                    continuation.yield(current)
                    for await change in changes where change.revision != current.revision {
                        let next = try await read(.read(session: session))
                        guard next.revision != current.revision else { continue }
                        current = next
                        continuation.yield(next)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in reading.cancel() }
        }
    }
}
