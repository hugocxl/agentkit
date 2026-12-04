import Foundation

/// A standing answer to a tool's approvals: later calls it covers run without asking.
///
/// A grant is as narrow as the tool calls for. A shell command tool is granted one command
/// exactly, or one command prefix followed by plain arguments, never the tool itself, so
/// allowing `ls` doesn't allow `rm -rf`. A file-editing tool is granted one file or one
/// folder, and `WebFetch` one host. Only tools whose calls are scoped by their own name, such
/// as `Read` or an MCP server's tool, can be granted whole.
///
/// Grants live in AgentKit only, for the conversation while the host runs: the runtime never
/// writes a grant made now to disk and never hands one to the provider. The one thing kept
/// across launches is what builds before scoped grants saved with a conversation: whole-tool
/// grants of tools `AgentApprovalScope.keepsWholeToolGrant(_:)` accepts, such as `Read`,
/// which load and are saved back with it until Ask every time clears them; older whole-tool
/// grants of command, editing and fetching tools are dropped on load. Every call a grant covers still
/// reaches AgentKit, where the host's `AgentPermissionPolicy` is asked first, so a policy's
/// deny holds over any grant, and ending a grant, as switching to Ask every time does, takes
/// effect for the very next call. A provider's own suggestion can at most shape the grant
/// offered, and only when this matcher agrees it covers the request.
///
/// Matching is strict: whatever it can't read as plainly covered asks.
/// - An exact command grant covers that command byte for byte.
/// - A prefix grant covers the prefix alone, or followed by a space and arguments made only of
///   ASCII letters, digits, spaces and `_ . / , : = @ % + -`, with no word starting with `=`.
///   That leaves out every character bash or zsh give a meaning to: separators, pipes,
///   redirections, substitutions, quotes, escapes, globs and glob qualifiers, `~`, `!`, `#`,
///   braces, newlines and anything outside ASCII. Prefixes are offered only for a short list
///   of commands that read, report, build or test, such as `git log`, `ls`, `rg`, `swift test`
///   or `npm run <script>`, and their arguments may only use the options known to stay that
///   way: `git log --output=…` or `rg --pre=…` asks. Every other command, shells, wrappers,
///   launchers and interpreters included, and a program with subcommands by its name alone,
///   can only be granted exactly.
/// - A path grant covers an absolute path, without `.` or `..` components, whose folder,
///   symbolic links resolved, is or lies inside where the granted path led when the grant was
///   made, comparing case as its volume does; a file that is itself a link, or has another
///   hard link, isn't covered. A folder grant never covers the root, the home folder or any
///   folder above it, and no path grant covers an `AgentProtectedPaths` path.
/// - A domain grant covers `http` and `https` addresses `AgentWebOrigin` reads unambiguously
///   whose host is the granted one exactly, on the default port unless the grant names one.
public struct AgentApprovalGrant: Codable, Hashable, Sendable {
    /// The tool, by the provider's name, such as `Bash` or `mcp__github__create_issue`.
    public var tool: String
    /// The narrow rule, in Claude's permission rule syntax: an exact command or a prefix
    /// ending in `:*` for a command tool, a path or a folder ending in `/**` for an editing
    /// tool, `domain:<host>` or `domain:<host>:<port>` for `WebFetch`. Nil covers every call
    /// of a tool that can be granted whole.
    public var rule: String?
    /// Whether a command rule names one command byte for byte, whatever it ends with, so a
    /// command that ends in `:*` is never read as a prefix. Nil, as records from before it
    /// was kept say, reads the rule by its syntax.
    public var exact: Bool?
    /// Where a path rule led, every link resolved, when the grant was made: the grant keeps
    /// that place, however links along the path change later. Nil, as for records from before
    /// it was kept, resolves the rule at each check.
    public var resolvedPath: String?

    /// A grant of `tool`, whole when `rule` is nil. Prefer `command(_:tool:)` and `commandPrefix(_:tool:)` for commands, which also state how the rule is read.
    public init(tool: String, rule: String? = nil) {
        self.tool = tool
        self.rule = rule.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        if AgentApprovalScope.subject(of: tool) == .path, let path = self.rule { resolvedPath = Self.resolvedLocation(of: path) }
    }

    /// A grant of exactly `command`, byte for byte, for command tool `tool`.
    public static func command(_ command: String, tool: String = "Bash") -> AgentApprovalGrant {
        var grant = AgentApprovalGrant(tool: tool)
        grant.rule = command.isEmpty ? nil : command
        grant.exact = true
        return grant
    }

    /// A grant of `prefix` followed by plain arguments, for command tool `tool`; nil when the
    /// prefix can't be granted, as a shell, a wrapper or anything but plain words can't.
    public static func commandPrefix(_ prefix: String, tool: String = "Bash") -> AgentApprovalGrant? {
        guard Self.isGrantablePrefix(prefix) else { return nil }
        var grant = AgentApprovalGrant(tool: tool, rule: prefix + ":*")
        grant.exact = false
        return grant
    }

    /// Claude's spelling of it, such as `Bash(npm test:*)`, or the tool alone.
    public var title: String { rule.map { "\(tool)(\($0))" } ?? tool }

    /// The prefix a command prefix grant covers, such as `npm test`; nil for any other grant.
    public var commandPrefix: String? {
        guard exact != true, AgentApprovalScope.subject(of: tool) == .command, let rule else { return nil }
        return Self.commandPrefix(rule)
    }

    /// Where a path grant reaches, absolute, with the home folder as `~`, such as
    /// `~/Projects/App/Sources` for a folder or `/etc/hosts` for a file; nil for other grants.
    public var displayPath: String? {
        guard AgentApprovalScope.subject(of: tool) == .path, let rule else { return nil }
        let path = rule.hasSuffix("/**") ? String(rule.dropLast(3)) : rule
        guard let absolute = Self.absolute(path) else { return path }
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        if absolute == home { return "~" }
        if home != "/", absolute.hasPrefix(home + "/") { return "~" + absolute.dropFirst(home.count) }
        return absolute
    }

    /// Whether a path grant names a folder rather than one file.
    public var isFolder: Bool { AgentApprovalScope.subject(of: tool) == .path && rule?.hasSuffix("/**") == true }

    /// What the user reads on the button and in the transcript, such as
    /// “commands starting with `npm test`” or “Edit on `~/App/Sources/App.swift`”.
    public var summary: String {
        guard let rule else { return tool }
        switch AgentApprovalScope.subject(of: tool) {
        case .command:
            if let prefix = commandPrefix { return "commands starting with “\(Self.clipped(prefix))”" }
            return "the command “\(Self.clipped(rule))”"
        case .path:
            let path = displayPath ?? rule
            return isFolder ? "\(tool) in “\(Self.clipped(path))”" : "\(tool) on “\(Self.clipped(path))”"
        case .domain:
            return "\(tool) of \(Self.clipped(rule.hasPrefix("domain:") ? String(rule.dropFirst(7)) : rule))"
        case .tool:
            return "\(tool)(\(Self.clipped(rule)))"
        }
    }

    /// Whether this grant answers a call of `tool` whose command, path or URL is `subject`.
    /// A grant whose rule this check can't read covers nothing, so the user is asked, and a
    /// path grant never covers a path `protecting` protects, judged below `folder`, the
    /// project's, when given, else below the granted folder.
    public func covers(tool: String, subject: String?, protecting: AgentProtectedPaths = .standard, within folder: String? = nil) -> Bool {
        guard tool == self.tool, AgentApprovalScope.canAlwaysAllow(tool) else { return false }
        let kind = AgentApprovalScope.subject(of: tool)
        guard let rule else { return kind == .tool }
        guard let subject, !subject.isEmpty, subject.utf8.count <= 64 * 1024 else { return false }
        switch kind {
        case .command:
            if let prefix = commandPrefix { return Self.prefix(prefix, covers: subject) }
            return subject.utf8.elementsEqual(rule.utf8)
        case .path:
            return Self.path(rule, resolved: resolvedPath, covers: subject, protecting: protecting, within: folder)
        case .domain:
            return Self.domain(rule, covers: subject)
        case .tool:
            return false
        }
    }

    // MARK: Commands

    /// The prefix of a `prefix:*` command rule.
    static func commandPrefix(_ rule: String) -> String? {
        guard rule.hasSuffix(":*") else { return nil }
        let prefix = String(rule.dropLast(2))
        return prefix.isEmpty || prefix.contains("*") ? nil : prefix
    }

    /// The bytes a prefix grant's words and arguments may use: none means anything to bash
    /// or zsh, wherever it stands, except `=` at the start of a word, checked apart.
    private static let plain: Set<UInt8> = Set(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789 _./,:=@%+-".utf8))

    /// Whether arguments are plain: only `plain` bytes, and no word starting with `=`, which
    /// zsh expands to a command's path, or `=(…)`'s file.
    static func isPlain<Bytes: Sequence<UInt8>>(_ bytes: Bytes) -> Bool {
        var start = true
        for byte in bytes {
            guard plain.contains(byte), !(start && byte == UInt8(ascii: "=")) else { return false }
            start = byte == UInt8(ascii: " ")
        }
        return true
    }

    /// Whether `prefix` can be granted: plain words that begin with an `AgentCommandPrefixShape`,
    /// any further words being options that shape allows.
    static func isGrantablePrefix(_ prefix: String) -> Bool {
        guard !prefix.isEmpty, prefix.utf8.count <= 1024, isPlain(prefix.utf8),
              !prefix.hasPrefix(" "), !prefix.hasSuffix(" ") else { return false }
        let words = prefix.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard !words.contains(""), let shape = AgentCommandPrefixShape.matching(words) else { return false }
        return shape.allows(Array(words.dropFirst(shape.words.count)))
    }

    /// Whether `subject` is `prefix` alone or followed by a space and plain arguments its
    /// shape allows.
    static func prefix(_ prefix: String, covers subject: String) -> Bool {
        guard isGrantablePrefix(prefix) else { return false }
        // Bytes, not characters: Swift's string comparison treats canonically equivalent
        // text as equal, and a shell doesn't.
        let head = Array(prefix.utf8), bytes = Array(subject.utf8)
        if bytes == head { return true }
        guard bytes.count > head.count, bytes.starts(with: head), bytes[head.count] == UInt8(ascii: " "),
              isPlain(bytes[head.count...]) else { return false }
        let words = subject.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard let shape = AgentCommandPrefixShape.matching(words) else { return false }
        return shape.allows(Array(words.dropFirst(shape.words.count)))
    }

    // MARK: Paths

    /// Whether path rule `rule`, which led to `granted` when made, covers absolute path
    /// `subject`. The subject's folder is resolved and its file must not be a link, so it is
    /// compared where the kernel would write it, with the place the grant was made for.
    static func path(_ rule: String, resolved granted: String?, covers subject: String, protecting: AgentProtectedPaths,
                     within project: String?) -> Bool {
        let folderRule = rule.hasSuffix("/**")
        let path = folderRule ? String(rule.dropLast(3)) : rule
        guard subject.hasPrefix("/"), !hasDotComponent(subject), !hasDotComponent(path),
              let place = granted ?? resolvedLocation(of: rule), let target = placed(subject) else { return false }
        let root = project ?? (folderRule ? place : nil)
        // Both as named and as placed: a link to `.git` under another name is still `.git`.
        guard !protecting.protects(standardized(subject), in: project ?? (folderRule ? absolute(path) : nil)),
              !protecting.protects(target, in: root) else { return false }
        if folderRule { return isNarrowFolder(place) && samePrefix(target, place) }
        return same(target, place)
    }

    /// Where path rule `rule` leads now, every link resolved: the folder of a `/**` rule, or
    /// the file; nil for a rule with `.` or `..` components or none this check can read.
    static func resolvedLocation(of rule: String) -> String? {
        let path = rule.hasSuffix("/**") ? String(rule.dropLast(3)) : rule
        guard !hasDotComponent(path) else { return nil }
        return absolute(path).flatMap(resolved)
    }

    /// Whether `path` has a `.` or `..` component, which only the kernel can place: it
    /// resolves `link/..` through the link, while standardizing drops both lexically.
    package static func hasDotComponent(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// Where a write to absolute `path` lands: its folder resolved, then its file name. Nil
    /// when the file is a link, or a file with another hard link, which may be anywhere.
    package static func placed(_ path: String) -> String? {
        let standard = standardized(path)
        let name = (standard as NSString).lastPathComponent
        guard standard != "/", !name.isEmpty, let folder = resolved((standard as NSString).deletingLastPathComponent) else { return nil }
        var status = stat()
        if lstat(standard, &status) == 0 {
            let type = status.st_mode & S_IFMT
            if type == S_IFLNK { return nil }
            if type == S_IFREG, status.st_nlink > 1 { return nil }
        } else if errno != ENOENT {
            return nil
        }
        return (folder == "/" ? "" : folder) + "/" + name
    }

    /// An absolute rule path: Claude's `//path`, `~/path`, or `/path`; relative rules have
    /// no absolute meaning here.
    static func absolute(_ rule: String) -> String? {
        if rule.hasPrefix("//") { return standardized(String(rule.dropFirst())) }
        if rule.hasPrefix("~/") { return standardized(NSString(string: rule).expandingTildeInPath) }
        if rule.hasPrefix("/") { return standardized(rule) }
        return nil
    }

    static func standardized(_ path: String) -> String { URL(fileURLWithPath: path).standardizedFileURL.path }

    /// `path`, absolute and standardized, with every symbolic link along it resolved as far as
    /// it exists, so a link inside a granted folder that points out of it is seen as outside;
    /// nil when it keeps a `..` or names a link that can't be resolved, as a dangling one.
    static func resolved(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return nil }
        let standard = standardized(path)
        guard standard.hasPrefix("/"), !standard.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else { return nil }
        var existing = standard, rest: [String] = []
        var status = stat()
        while lstat(existing, &status) != 0 {
            guard errno == ENOENT || errno == ENOTDIR, existing != "/" else { return nil }
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let real = realpath(existing, nil) else { return nil }
        defer { free(real) }
        let base = String(cString: real)
        return rest.isEmpty ? base : (base == "/" ? "" : base) + "/" + rest.joined(separator: "/")
    }

    /// Whether `folder` is narrow enough to grant: not the root, the home folder, or above it.
    static func isNarrowFolder(_ folder: String) -> Bool {
        guard folder != "/" else { return false }
        let home = resolved(FileManager.default.homeDirectoryForCurrentUser.path) ?? "/"
        return !(home == folder || home.hasPrefix(folder + "/"))
    }

    /// Whether the volume holding `path` tells names apart by case alone.
    static func caseSensitive(_ path: String) -> Bool {
        var url = URL(fileURLWithPath: path)
        while url.path != "/", !FileManager.default.fileExists(atPath: url.path) { url.deleteLastPathComponent() }
        return (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        caseSensitive(a) ? a == b : a.precomposedStringWithCanonicalMapping.lowercased() == b.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Whether `path` lies inside `folder`, comparing case as their volume does.
    private static func samePrefix(_ path: String, _ folder: String) -> Bool {
        if caseSensitive(path) { return path.hasPrefix(folder + "/") }
        let fold = { (text: String) in text.precomposedStringWithCanonicalMapping.lowercased() }
        return fold(path).hasPrefix(fold(folder) + "/")
    }

    // MARK: Domains

    /// Whether `domain:<host>[:<port>]` rule `rule` covers the address `subject`.
    static func domain(_ rule: String, covers subject: String) -> Bool {
        guard rule.hasPrefix("domain:"), let origin = AgentWebOrigin(subject) else { return false }
        let parts = rule.dropFirst(7).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count <= 2, let host = AgentWebOrigin.host(String(parts[0])), host == origin.host else { return false }
        guard parts.count == 2 else { return origin.hasDefaultPort }
        return Int(parts[1]) == origin.port
    }

    private static func clipped(_ text: String) -> String { text.count > 80 ? String(text.prefix(79)) + "…" : text }

    /// Throws `.badRequest` when the tool or rule is too long or holds a NUL byte.
    public func validate() throws(ErrorCode) {
        guard !tool.isEmpty, tool.utf8.count <= 256, (rule?.utf8.count ?? 0) <= 4096,
              !tool.contains("\0"), rule?.contains("\0") != true else { throw .badRequest }
    }
}

extension AgentApprovalScope {
    /// What a tool's approvals are about, which decides how narrow a grant for it is.
    public enum Subject: Sendable {
        /// A shell command: grants name a command or a command prefix.
        case command
        /// A file it changes: grants name a file or a folder.
        case path
        /// A URL it fetches: grants name a domain.
        case domain
        /// The tool's own name scopes it, as for `Read` or an MCP tool: it can be granted whole.
        case tool
    }

    /// How narrow a grant for `tool` must be.
    public static func subject(of tool: String) -> Subject {
        switch tool {
        case "Bash", "PowerShell": .command
        case "Edit", "Write", "MultiEdit", "NotebookEdit": .path
        case "WebFetch": .domain
        default: .tool
        }
    }

    /// Whether a grant of the whole tool, as builds before scoped grants saved them, is still
    /// safe to honour. Whole-tool grants of command, editing and fetching tools aren't: they
    /// are dropped when an older conversation loads, and the user is asked again.
    public static func keepsWholeToolGrant(_ tool: String) -> Bool {
        canAlwaysAllow(tool) && subject(of: tool) == .tool
    }
}
