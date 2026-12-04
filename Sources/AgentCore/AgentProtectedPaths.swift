import Foundation

/// Files and folders that configure agents, tools or code execution, which AgentKit never lets
/// an agent change without asking.
///
/// A write to one of them can hand out permissions outside AgentKit's sight: a project's
/// `.claude/settings.local.json` can allow every command, `.mcp.json` can start any program,
/// `.git/config` and `.git/hooks` run commands on the next `git status` or commit, and `.envrc`
/// or a shell's startup file runs in every later shell. So no standing grant, no Accept edits,
/// no Full access and no `.allow` from an `AgentPermissionPolicy` answers an edit of a protected
/// path: the person is always asked. Reading them is unaffected.
///
/// A path is protected when any of its folders below the project's, or the file itself, has a
/// name in `folders`, or its file name is in `files`, compared without regard to case. The
/// standard list leaves
/// out build files such as `Makefile` and `package.json` on purpose: they are the project's
/// own code, which building or testing it runs anyway, and asking about each edit to them
/// would make Accept edits useless in most projects.
///
/// A host extends or trims the list through `AgentPermissionPolicy.protectedPaths`; one that
/// trusts the agent with its editor settings, say, removes `.vscode`, after which its policy
/// may allow those edits too.
///
/// ```swift
/// var policy = AgentPermissionPolicy { _ in .ask }
/// policy.protectedPaths.files.insert("Justfile")
/// policy.protectedPaths.folders.remove(".vscode")
/// ```
public struct AgentProtectedPaths: Sendable, Hashable {
    /// Folder names whose contents are protected, such as `.git`; a file with such a name,
    /// as a worktree's `.git` file, is protected too.
    public var folders: Set<String>
    /// File names protected wherever they are, such as `.mcp.json`.
    public var files: Set<String>

    public init(folders: Set<String> = [], files: Set<String> = []) {
        self.folders = folders
        self.files = files
    }

    /// Agents' and editors' settings, git's configuration and hooks, CI workflows, environment
    /// loaders, package manager settings and shell startup files.
    public static let standard = AgentProtectedPaths(
        folders: [".git", ".claude", ".codex", ".agents", ".gemini", ".cursor", ".vscode", ".idea", ".zed", ".husky", ".githooks",
                  ".github", ".devcontainer", ".direnv", ".ssh"],
        files: [".mcp.json", "CLAUDE.md", "CLAUDE.local.md", "AGENTS.md", "GEMINI.md", ".envrc", ".gitattributes", ".gitmodules",
                ".gitconfig", ".npmrc", ".yarnrc", ".yarnrc.yml", ".pre-commit-config.yaml", ".zshrc", ".zshenv", ".zprofile",
                ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login", ".bash_logout", ".profile", ".inputrc"])

    /// Whether `path` names a protected file or lies in a protected folder. Inside `folder`,
    /// such as the project's, only the part below it counts, so a project that itself lives
    /// in a protected folder, as a Claude Code worktree under `.claude/worktrees` does, isn't
    /// protected throughout; any other path counts whole.
    public func protects(_ path: String, in folder: String? = nil) -> Bool {
        var relative = Substring(path)
        if let folder, !folder.isEmpty {
            let root = folder.hasSuffix("/") ? folder : folder + "/"
            if path.lowercased().hasPrefix(root.lowercased()) { relative = path.dropFirst(root.count) }
        }
        let components = relative.split(separator: "/").map { $0.lowercased() }
        guard let leaf = components.last else { return false }
        let folders = Set(self.folders.map { $0.lowercased() }), files = Set(self.files.map { $0.lowercased() })
        return files.contains(leaf) || components.contains { folders.contains($0) }
    }
}
