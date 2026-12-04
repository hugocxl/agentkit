import Foundation

/// Read-only metadata used by an existing in-message pull-request preview card.
public struct GitPullRequestPreview: Hashable, Codable, Sendable {
    /// Who opened the pull request.
    public struct Author: Hashable, Codable, Sendable {
        /// Their user name on the host.
        public var login: String
        /// Their display name, when they set one.
        public var name: String?
        /// Their picture's address, when the host gives one.
        public var avatarURL: String?
        /// An author.
        public init(login: String, name: String?, avatarURL: String?) { self.login = login; self.name = name; self.avatarURL = avatarURL }
    }
    /// Whether the pull request is open, closed unmerged, or merged.
    public enum State: String, Hashable, Codable, Sendable { case open, closed, merged }
    /// The repository, as `owner/name`.
    public var repository: String
    /// The pull request's number in its repository.
    public var number: UInt64
    /// Its title.
    public var title: String
    /// Its web address.
    public var url: String
    /// Who opened it, when known.
    public var author: Author?
    /// Whether it is open, closed or merged.
    public var state: State
    /// Whether it is a draft.
    public var isDraft: Bool
    /// When it was opened, as the host wrote it.
    public var createdAt: String

    /// A preview of pull request `number` in `repository`.
    public init(repository: String, number: UInt64, title: String, url: String, author: Author?, state: State, isDraft: Bool, createdAt: String) {
        self.repository = repository; self.number = number; self.title = title; self.url = url
        self.author = author; self.state = state; self.isDraft = isDraft; self.createdAt = createdAt
    }

    /// Throws `.badRequest` unless `host` is a plain lowercase host name and `repository` a plain `owner/name`, so neither can steer a request elsewhere.
    public static func validateTarget(host: String, repository: String, number: UInt64) throws(ErrorCode) {
        let hostname = host.utf8
        guard !hostname.isEmpty, hostname.count <= 253, host == host.lowercased(),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  !label.isEmpty && label.utf8.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-") &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }), number > 0, number <= 9_007_199_254_740_991 else { throw .badRequest }
        let components = repository.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components.allSatisfy({ part in
            !part.isEmpty && part.utf8.count <= 100 && part != "." && part != ".." && !part.hasPrefix("-") &&
            part.utf8.allSatisfy { (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
        }) else { throw .badRequest }
    }
}
