import Foundation

/// Whether agent conversations load images the assistant names by a web address.
/// Project files and images sent in the conversation always load.
public enum RemoteImagePolicy: String, Codable, Sendable, CaseIterable {
    case always
    /// A tile names the image's host and loads it when clicked.
    case clickToLoad
    /// Only the link shows; nothing is fetched, including link icons.
    case never

    /// The choice's name in settings.
    public var title: String {
        switch self {
        case .always: return "Always"
        case .clickToLoad: return "Click to load"
        case .never: return "Never"
        }
    }

    /// A value this build doesn't know, from a newer one, reads as the default.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteImagePolicy(rawValue: raw) ?? AgentSettings().remoteImages
    }
}

/// The person's agent settings a host keeps.
public struct AgentSettings: Codable, Equatable, Sendable {
    /// Whether images named by a web address load.
    public var remoteImages: RemoteImagePolicy

    /// Settings with the defaults, unless given.
    public init(remoteImages: RemoteImagePolicy = .clickToLoad) {
        self.remoteImages = remoteImages
    }

    /// Reads settings; a missing or unknown value takes its default.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        remoteImages = try container.value(.remoteImages, AgentSettings().remoteImages)
    }
}
