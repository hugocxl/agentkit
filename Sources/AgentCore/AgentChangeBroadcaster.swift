import Foundation

/// Per-observer buffering prevents a busy conversation from dropping another's update.
public final class AgentChangeBroadcaster: @unchecked Sendable {
    /// A broadcaster with no observers.
    public init() {}
    private let lock = NSLock()
    private var closed = false
    private var observers: [UUID: (SessionId, AsyncStream<AgentConversationChange>.Continuation)] = [:]

    /// A stream of changes to `session`. It keeps only the newest unread change, so a slow observer sees the latest revision, not every one. A stream made after `finish()` ends at once.
    public func stream(session: SessionId) -> AsyncStream<AgentConversationChange> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            lock.lock()
            let closed = self.closed
            if !closed { observers[id] = (session, continuation) }
            lock.unlock()
            if closed { continuation.finish() }
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.lock(); self.observers.removeValue(forKey: id); self.lock.unlock()
            }
        }
    }

    /// Tells every observer of `change.session`, without waiting for any.
    public func publish(_ change: AgentConversationChange) {
        lock.lock()
        let continuations = observers.values.filter { $0.0 == change.session }.map(\.1)
        lock.unlock()
        for continuation in continuations { continuation.yield(change) }
    }

    /// Ends every stream and any made afterward; call it when the backend shuts down.
    public func finish() {
        lock.lock()
        closed = true
        let continuations = observers.values.map(\.1)
        observers.removeAll()
        lock.unlock()
        for continuation in continuations { continuation.finish() }
    }
}
