import Foundation

/// Revocable authority for one host invocation. A host must use `withCommit` at
/// its synchronous mutation boundary, including work started by the invocation.
/// Completing a tool response does not end the lease; ending its turn does.
public final class AgentToolExecutionContext: @unchecked Sendable {
    /// The lease of the tool call running in this task, nil outside one.
    @TaskLocal public static var current: AgentToolExecutionContext?
    /// Identifies this lease, separate from the call's ID.
    public let id: UUID
    /// The provider's ID for the call the lease belongs to.
    public let callID: String
    /// The name of the tool being called.
    public let tool: String
    private let lock = NSRecursiveLock()
    private var revoked = false
    private var committed = false
    private var handlers: [UUID: @Sendable () -> Void] = [:]

    /// A lease for one call; the runtime makes it, a host reads it through `current`.
    public init(callID: String, tool: String) {
        id = UUID(); self.callID = callID; self.tool = tool
    }

    /// Whether the runtime revoked the lease, as when the turn ended or the conversation closed.
    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }; return revoked
    }
    /// Whether `withCommit` has run its body.
    public var didCommit: Bool {
        lock.lock(); defer { lock.unlock() }; return committed
    }

    /// Throws `CancellationError` when the task was cancelled or the lease revoked; call it before long work.
    public func checkCancellation() throws {
        try Task.checkCancellation()
        if isCancelled { throw CancellationError() }
    }

    /// Cancellation acknowledgement and a commit cannot cross this boundary.
    /// Keep this body short: stage expensive I/O first, then publish atomically.
    /// Never suspend or call `revoke` from the body.
    public func withCommit<T>(_ body: () throws -> T) throws -> T {
        lock.lock(); defer { lock.unlock() }
        guard !revoked, !Task.isCancelled else { throw CancellationError() }
        let result = try body()
        committed = true
        return result
    }

    /// Registers native/background cancellation. Called immediately if revoked.
    @discardableResult
    public func onCancel(_ handler: @escaping @Sendable () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        if revoked { lock.unlock(); handler() }
        else { handlers[token] = handler; lock.unlock() }
        return token
    }

    /// Forgets a handler registered with `onCancel(_:)`.
    public func removeCancellationHandler(_ token: UUID) {
        lock.lock(); handlers.removeValue(forKey: token); lock.unlock()
    }

    /// Runtime lifecycle owners revoke all leases before ending a turn.
    public func revoke() {
        lock.lock()
        guard !revoked else { lock.unlock(); return }
        revoked = true
        let callbacks = Array(handlers.values); handlers.removeAll()
        lock.unlock()
        callbacks.forEach { $0() }
    }
}
