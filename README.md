# AgentKit

### A native AI conversation, inside your Mac app.

**A Swift package that puts a full AI conversation inside your macOS app**, powered by the Claude Code, Codex, or Agent Client Protocol CLI already installed on the Mac. Extracted from [Tab](https://github.com/hugocxl/tab) and used by Filmatte and SuperRoutine on macOS.

[Read the docs](https://hugocxl.github.io/agentkit/docs.html) · [Changelog](CHANGELOG.md) · [Visit the website](https://hugocxl.github.io/agentkit/)

[![AgentKit's home page: a native conversation, your app's tools and local CLIs](.github/preview.png)](https://hugocxl.github.io/agentkit/)

## Highlights

- **Built for AI-first apps.** Expose your app's typed tools to Claude Code and Codex while keeping provider tools read-only or off so every change goes through your app's undo path.
- **Complete conversation UI.** Streaming Markdown, code, tables, math, diagrams, attachments, model/reasoning pickers, approvals, prompt queue, search, and persisted sessions.
- **Safe by default.** Approvals are scoped to one command, file or site, your app can set a permission policy that holds over everything, agents stop with the app, and a stray API key never switches the bill.
- **Truly native.** Drawn in AppKit with a SwiftUI wrapper, with no web view and no bundled model. It follows the system's colors, fits a narrow inspector, works with VoiceOver, and has an offline preview.

## Quick start

Add `https://github.com/hugocxl/agentkit.git` and its `AgentKit` product, then:

```swift
import SwiftUI
import AgentKit

struct EditorWindow: View {
    let projectFolder: URL
    @State private var showsAgent = true

    var body: some View {
        Editor()
            .inspector(isPresented: $showsAgent) { AgentChatView(folder: projectFolder) }
    }
}
```

The agent works in the folder through the Claude Code, Codex or other agent CLI on the Mac, resumes its last conversation, follows the system's look, and saves and shuts down when the app quits. Add `.commands { AgentConversationCommands() }` for an Agent menu, and preview it offline with `AgentConversationView(connection: .preview())`.

When the app needs more, keep an `AgentChat`. It shows the agent's title and activity outside the conversation, and `needsAttention` badges a collapsed inspector when an approval waits or a turn finished unseen. It takes your tools and live instructions; an `AgentChatConfiguration` for wrapper executables, environment, providers offered on first run and the storage an existing app already uses; and `projectNamed:` for an assistant with no folder. `onEvent` reports conversations starting, closing and running turns, `submit` and `insert` put the app's input in, `AgentChatView(agent) { header } emptyState: { ... }` takes your chrome, and `.agentTheme(.glass)` blends it with an inspector.

The [docs](https://hugocxl.github.io/agentkit/docs.html) cover app tools, permissions and safety, failures and recovery, theming, accessibility, diagnostics, migration from earlier versions, and the lower-level AppKit and transport API.

## Development

Requires macOS 14+ on Apple silicon and Xcode 27.

```sh
scripts/validate.sh               # warnings-as-errors build, tests, example bundle
scripts/bundle-example.sh         # bundle build/AgentKit Example.app
scripts/stop.sh                   # quit this checkout's example app
```

Website (self-contained in `website/`):

```sh
cd website && npm ci && npm run build:site && npm run check:site
```

Linked Git worktrees isolate `AgentKit Example.app` with a checkout-unique bundle ID so parallel worktrees never collide.

## Releases

Commits follow `<Added|Changed|Removed|Improved|Fixed>: <One user-facing sentence.>` — `.githooks/` automatically updates `CHANGELOG.md` and creates the matching `vX.Y.Z` tag. Pushing to `main` runs validation and publishes the GitHub Release automatically.

## License

AgentKit is [MIT licensed](LICENSE). Third-party attributions are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Made by [Hugo](https://github.com/hugocxl).
