import AgentKit
import SwiftUI

/// An editor window with the agent in its inspector, as a document app embeds it.
///
///     swift run AgentKitExample                                   # offline preview, no CLI or account
///     swift run AgentKitExample --directory /path/to/project      # the installed Claude Code CLI
///     swift run AgentKitExample --provider codex                  # Codex, in the current directory
///     swift run AgentKitExample --directory /tmp --app-tools      # the agent renames the window through a tool
@main
struct ExampleApp: App {
    @State private var document = ExampleDocument()

    init() {
        // An unbundled `swift run` launch still gets a Dock icon and a key window.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        WindowGroup {
            EditorWindow(document: document)
        }
        .commands { AgentConversationCommands() }
    }
}

struct EditorWindow: View {
    let document: ExampleDocument
    @State private var showsAgent = true

    var body: some View {
        TextEditor(text: Bindable(document).text)
            .font(.body.monospaced())
            .scrollContentBackground(.hidden)
            .padding()
            .frame(minWidth: 420, minHeight: 480)
            .navigationTitle(document.title)
            .inspector(isPresented: $showsAgent) {
                agent.inspectorColumnWidth(min: 300, ideal: 360, max: 560)
            }
            .toolbar {
                Button("Agent", systemImage: "sidebar.trailing") { showsAgent.toggle() }
            }
    }

    @ViewBuilder private var agent: some View {
        if let folder = ExampleOptions.directory {
            AgentChatView(folder: folder, instructions: ExampleOptions.appTools ? document.instructions : nil,
                          tools: ExampleOptions.appTools ? document.tools : nil, provider: ExampleOptions.provider)
        } else {
            AgentConversationView(connection: .preview())
        }
    }
}

/// The app's own state, which the agent changes through a tool with `--app-tools`.
@MainActor
@Observable
final class ExampleDocument {
    var title = ExampleOptions.directory?.lastPathComponent ?? "AgentKit — Offline Preview"
    var text = "Notes for this project.\n"

    let instructions = "You control this example application through its registered tools."

    var tools: AgentToolConfiguration {
        AgentToolConfiguration([
            .init(name: "set_window_title", description: "Change the example application's window title.",
                  inputSchema: ["type": "object", "properties": ["title": ["type": "string"]], "required": ["title"]]),
        ]) { @MainActor [weak self] call in
            guard !Task.isCancelled, let self, let title = call.arguments["title"]?.string, !title.isEmpty, title.count <= 120 else {
                return .failure("Supply a title between 1 and 120 characters.")
            }
            self.title = title
            return .init(text: "Window title changed to \(title).")
        }
    }
}

/// The command line: `--directory` for a real agent, `--provider` and `--app-tools`.
enum ExampleOptions {
    private static let arguments = CommandLine.arguments
    private static func value(_ name: String) -> String? {
        guard let index = arguments.firstIndex(of: name), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }

    /// The folder the agent works in; `--provider` alone uses the current directory.
    static let directory = (value("--directory") ?? (value("--provider") == nil ? nil : FileManager.default.currentDirectoryPath))
        .map { URL(fileURLWithPath: $0, isDirectory: true) }
    static let provider = value("--provider").flatMap(AgentChatProvider.init(rawValue:)) ?? .claude
    static let appTools = arguments.contains("--app-tools")
}
