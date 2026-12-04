import Foundation
import OSLog

/// Where AgentKit's runtime errors go besides unified logging, such as a host's
/// own log file.
public enum AgentRuntimeLog {
    private static let handler = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)

    /// Also sends every later runtime error to `forward`, which may run on any
    /// thread; nil stops forwarding. Messages arrive with secrets such as API keys
    /// and tokens already redacted.
    public static func setErrorHandler(_ forward: (@Sendable (String) -> Void)?) {
        handler.withLock { $0 = forward }
    }

    static func error(_ message: String) {
        handler.withLock { $0 }?(message)
    }
}

enum AgentLog {
    static let logger = Logger(subsystem: "AgentKit", category: "Runtime")
    /// Logs `message` publicly and forwards it to the host, with secrets redacted first.
    static func error(_ message: String) {
        let message = AgentRedaction.redact(message)
        logger.error("\(message, privacy: .public)")
        AgentRuntimeLog.error(message)
    }
}
