import AgentCore
import Foundation

/// Builds the `AgentPermissionRequest` a host's policy sees from each provider's own request.
enum AgentPermissionRequests {
    /// The words a denial carries to the agent and the conversation.
    static func denial(_ reason: String) -> String { "The app's permission policy denied this: " + reason }

    /// What a turn that started asking about nothing says when a policy arrives during it.
    static func policyFromNextMessage(name: String) -> String {
        "The app's permission policy applies from your next message. \(name) started this response without asking "
            + "before it acts, so it carries on that way; stop it to have the policy cover what it does next."
    }

    /// A Claude `can_use_tool` request.
    static func claude(tool: String, input: [String: Any], directory: String) -> AgentPermissionRequest {
        let kind: AgentPermissionRequest.Kind
        switch tool {
        case "Read", "Glob", "Grep", "LS", "NotebookRead": kind = .read
        case "Edit", "Write", "MultiEdit", "NotebookEdit": kind = .edit
        case "Bash", "BashOutput", "KillShell", "KillBash": kind = .command
        case "WebFetch", "WebSearch": kind = .network
        default: kind = .other
        }
        let paths = ["file_path", "notebook_path", "path"].compactMap { input[$0] as? String }.filter { !$0.isEmpty }
        return AgentPermissionRequest(provider: .claude, tool: tool, kind: kind,
                                      command: kind == .command ? input["command"] as? String : nil,
                                      paths: Array(paths.prefix(64)), domain: domain(input["url"]),
                                      workingDirectory: directory, input: try? AgentJSONValue(foundation: input))
    }

    /// A Codex approval: a command, a file change, or more permissions.
    static func codex(method: String, params: [String: Any], directory: String) -> AgentPermissionRequest {
        let network = (params["networkApprovalContext"] as? [String: Any])?["host"] as? String
        let kind: AgentPermissionRequest.Kind
        let tool: String
        switch method {
        case "item/commandExecution/requestApproval":
            kind = network != nil ? .network : .command
            tool = "commandExecution"
        case "item/fileChange/requestApproval":
            kind = .edit
            tool = "fileChange"
        default:
            kind = .other
            tool = "permissions"
        }
        let command = params["command"] as? String ?? (params["command"] as? [String])?.joined(separator: " ")
        let paths = ((params["grantRoot"] as? String).map { [$0] } ?? [])
            + ((params["changes"] as? [[String: Any]]) ?? []).compactMap { $0["path"] as? String }
        return AgentPermissionRequest(provider: .codex, tool: tool, kind: kind, command: command, paths: Array(paths.prefix(64)),
                                      domain: network.flatMap(AgentWebOrigin.host), workingDirectory: params["cwd"] as? String ?? directory,
                                      input: try? AgentJSONValue(foundation: params))
    }

    /// An ACP `session/request_permission`'s tool call.
    static func acp(provider: AgentChatProvider, tool: [String: Any], directory: String) -> AgentPermissionRequest {
        let raw = tool["rawInput"] as? [String: Any] ?? [:]
        let kind: AgentPermissionRequest.Kind
        switch tool["kind"] as? String {
        case "read", "search": kind = .read
        case "edit", "delete", "move": kind = .edit
        case "execute": kind = .command
        case "fetch": kind = .network
        default: kind = .other
        }
        var paths = ["path", "file_path", "filePath"].compactMap { raw[$0] as? String }
        for location in (tool["locations"] as? [[String: Any]] ?? []).prefix(64) {
            if let path = location["path"] as? String, !paths.contains(path) { paths.append(path) }
        }
        let title = (tool["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Tool"
        return AgentPermissionRequest(provider: provider, tool: title, kind: kind,
                                      command: raw["command"] as? String ?? (raw["command"] as? [String])?.joined(separator: " "),
                                      paths: Array(paths.filter { !$0.isEmpty }.prefix(64)), domain: domain(raw["url"]),
                                      workingDirectory: directory, input: try? AgentJSONValue(foundation: tool))
    }

    /// Whether an edit of `path`, relative to `project` or absolute, touches a path
    /// `protected` protects: as named, as standardized, or with its folder's links resolved.
    static func editsProtectedPath(_ path: String, in project: String, protecting protected: AgentProtectedPaths) -> Bool {
        guard !path.isEmpty else { return false }
        let absolute = path.hasPrefix("/") ? path : project + "/" + path
        let standard = URL(fileURLWithPath: absolute).standardizedFileURL.path
        if protected.protects(absolute, in: project) || protected.protects(standard, in: project) { return true }
        guard !AgentApprovalGrant.hasDotComponent(absolute), let placed = AgentApprovalGrant.placed(absolute) else { return false }
        return protected.protects(placed, in: URL(fileURLWithPath: project).resolvingSymlinksInPath().path)
    }

    /// Whether `request` edits a protected path, so that only the person may allow it.
    static func editsProtectedPath(_ request: AgentPermissionRequest, protecting protected: AgentProtectedPaths) -> Bool {
        request.kind == .edit && request.paths.contains { editsProtectedPath($0, in: request.workingDirectory, protecting: protected) }
    }

    /// The host of a fetched address, read as strictly as grants read it: an address parsers
    /// could disagree on has none, so a policy keyed on domains never mistakes where it goes.
    private static func domain(_ url: Any?) -> String? {
        (url as? String).flatMap(AgentWebOrigin.init)?.host
    }
}
