import Foundation
/// An error a backend answers a request with: a code a client can act on and a sentence for the person.
public struct ServiceError: Error, Sendable, CustomStringConvertible {
    /// The code a client acts on; it crosses a transport, unlike the message.
    public var code: ErrorCode
    /// A sentence for the person.
    public var message: String

    /// An error with `code`, which is `.badRequest` unless given.
    public init(_ code: ErrorCode = .badRequest, _ message: String) {
        self.code = code
        self.message = message
    }

    /// The message, so the error prints as a sentence.
    public var description: String { message }
}
extension ServiceError: LocalizedError {
    /// The message, so the error shows as a sentence wherever a `LocalizedError` is shown.
    public var errorDescription: String? { message }
}
/// Errors every backend reports alike.
public extension ServiceError {
    static func unknownSession(_ id: SessionId) -> ServiceError { ServiceError(.unknownSession, "Unknown conversation: \(id)") }
}
/// An error whose code may be interpreted across a transport boundary.
public protocol AgentCodedError: Error { var agentErrorCode: ErrorCode? { get } }
extension ServiceError: AgentCodedError { public var agentErrorCode: ErrorCode? { code } }
extension ErrorReply: AgentCodedError { public var agentErrorCode: ErrorCode? { code } }
extension ErrorCode: AgentCodedError { public var agentErrorCode: ErrorCode? { self } }
/// The code `error` carries, when it is one of AgentKit's coded errors.
public func agentErrorCode(_ error: Error) -> ErrorCode? { (error as? any AgentCodedError)?.agentErrorCode }
/// An error that stands for a typed failure, such as one a provider's start or a resume ended with.
public protocol AgentFailureCarrying: Error { var turnFailure: AgentTurnFailure { get } }
/// The typed failure `error` stands for, when it carries one: a host tells a missing CLI from
/// an expired sign-in or a usage limit by its `kind` rather than by its words.
public func agentTurnFailure(_ error: Error) -> AgentTurnFailure? { (error as? any AgentFailureCarrying)?.turnFailure }
/// A user-facing conversation error.
public struct ModelError: LocalizedError, Sendable {
    /// The sentence for the person.
    public var message: String
    /// An error that shows `message`.
    public init(_ message: String) { self.message = message }
    /// The message, for anything that shows a `LocalizedError`.
    public var errorDescription: String? { message }
}
