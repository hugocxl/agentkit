/// The sizes AgentKit bounds what it reads, keeps and sends by, so a misbehaving agent or
/// transport can't make a backend or the conversation hold unbounded data.
public enum AgentLimits {
    /// The largest encoded message, such as a snapshot or reply, a transport carries; a
    /// connection may set a smaller one.
    public static let maxFrame = 16 * 1024 * 1024
    /// The longest path, in UTF-8 bytes, that requests and provider settings accept.
    public static let maxPathBytes = 4096
    /// The largest file AgentKit reads or writes for the conversation, such as one opened
    /// from a tool call or saved from a code block.
    public static let maxFileBytes = 5 * 1024 * 1024
    /// The most entries a folder may have for AgentKit to list it.
    public static let maxFileEntries = 16_384
    /// The most UTF-8 bytes of paths a folder listing may hold; a larger folder is refused.
    public static let maxFilePathBytes = 2 * 1024 * 1024
    /// The most changed paths a file change notice lists before it asks for a rescan instead.
    public static let maxFileChanges = 256
    /// The most paths a file search returns, whatever limit the request asks for.
    public static let maxFileSearchResults = 100_000
    /// Content search matches kept per file.
    public static let maxMatchesPerFile = 200
    /// The most environment variables a provider may set for its agent.
    public static let maxEnvironmentVariables = 128
    /// The most bytes of names and values those variables may hold together.
    public static let maxEnvironmentBytes = 64 * 1024
}
