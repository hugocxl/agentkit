# Integrate AgentKit

AgentKit embeds a native AI conversation in a macOS app, backed by a locally installed Claude Code or Codex CLI, or by Antigravity, Gemini CLI, OpenCode, Grok, Kiro or another Agent Client Protocol agent. It includes the conversation UI, provider runtime, application tool calls and persistent session management extracted from [Tab](https://github.com/hugocxl/tab). This guide is also published at [hugocxl.github.io/agentkit/docs.html](https://hugocxl.github.io/agentkit/docs.html).

## Requirements

AgentKit requires macOS 14 or later on Apple silicon. Build with Xcode 26 or later and Swift 6; the package uses Swift 5 language mode.

The runtime launches installed provider executables. Install and sign in to the provider CLI before using a real conversation; the runtime can check, install and update supported CLIs, but sign-in stays with each CLI. AgentKit does not bundle a model.

## Modules

One Swift package, four library products:

| Module | Use it for |
| --- | --- |
| `AgentKit` | Everything below in one import, plus `AgentChatView` and `AgentChat`: a folder's agent in one line of SwiftUI. Start here. |
| `AgentCore` | Conversation models, commands, attachments, and the transport interface. |
| `AgentRuntime` | Running local CLI providers and persisting conversations. No AppKit dependency. |
| `AgentUI` | The native AppKit transcript and composer, with a first-class SwiftUI view. No runtime dependency. |

[@hugocxl/icons](https://github.com/hugocxl/icons) is the package's only external Swift dependency. Rendering uses AppKit rather than a web transcript; SwiftUI views wrap it. Only `AgentKit` combines the UI and the runtime, so the other three stay usable on their own.

## Install

Add `https://github.com/hugocxl/agentkit.git` in Xcode's package dependencies, or add:

```swift
.package(url: "https://github.com/hugocxl/agentkit.git", from: "1.23.2")
```

Add the `AgentKit` product to your target:

```swift
.product(name: "AgentKit", package: "agentkit"),
```

A host that runs agents elsewhere, such as behind its own server, can take `AgentCore` and `AgentUI` alone.

## Build an AI-first app

```swift
import SwiftUI
import AgentKit

struct EditorWindow: View {
    let projectFolder: URL
    @State private var showsAgent = true

    var body: some View {
        Editor()
            .inspector(isPresented: $showsAgent) {
                AgentChatView(folder: projectFolder)
            }
    }
}
```

That is the whole integration. `AgentChatView` opens the folder's workspace off the main actor, resumes the conversation shown last, remembers the person's provider and model, starts new conversations in place, and when the app quits saves drafts and shuts the agents down. It draws with the system's colors over your inspector's background, follows light and dark, the accent color and Increase Contrast live, and fits a 300 pt column. Hiding the inspector leaves the agent working; showing it again continues the same conversation.

Conversations are kept in `Application Support/<bundle ID>/AgentKit`, one workspace per folder, and the person's providers once for the whole app. The first prompt starts the Claude Code CLI; the model menu switches to Codex or another installed agent. Pass `provider: .codex` to start with Codex instead.

## Show the agent's state

Keep an `AgentChat` when the app shows the agent's title or activity, or controls it, from outside the conversation. It is `@Observable`, and its values change only when they really do, not on every streamed word:

```swift
@State private var agent = AgentChat(folder: projectFolder)

var body: some View {
    Editor()
        .inspector(isPresented: $showsAgent) { AgentChatView(agent) }
        .navigationSubtitle(agent.title)
        .toolbar {
            if agent.needsAttention && !showsAgent { Image(systemName: "exclamationmark.bubble") }
            if agent.isWorking { ProgressView().controlSize(.small) }
            Button("New Conversation", systemImage: "square.and.pencil") { agent.startNewConversation() }
        }
        .onAppear { agent.focus() }          // the composer takes the keyboard once shown
}
```

`AgentChat` also offers `stop()`, `showHistory()`, `showSettings()`, `status`, `phase`, and `workspace` and `conversation` for the lower-level API below. `AgentChat(workspace:)` uses a workspace your app opened and shuts down itself. An app delegate that must finish before quitting can `await agent.shutdown()` in `applicationShouldTerminate`; otherwise AgentKit does it as the app terminates.

Chats for one folder share its workspace, which shuts down only when the last of them does, so closing one window never stops another's agent. Each chat's `instructions` and `tools` apply to its own conversations. Give each document a `key`, as in `AgentChatView(folder: document.folder, key: document.id.uuidString, tools: videoTools)`, so two documents in one folder keep separate conversations; without one, every chat for the folder shows the folder's conversation.

**Badge the agent when it needs the person.** A collapsed inspector hides the agent, so its request for a decision would go unseen. `agent.needsAttention` is true while an approval or question waits, and after a turn finished or failed that nobody has looked at. `agent.attention` says why, as an `AgentAttention` whose `reason` is `.needsApproval`, `.needsInput`, `.finished` or `.failed`, and since when:

```swift
.toolbar {
    if agent.needsAttention && !showsAgent {
        Image(systemName: "exclamationmark.bubble")
            .help(agent.attention?.reason == .failed ? "The agent's last turn failed" : "The agent needs you")
    }
}
```

Requests and questions last until they are answered. A finished or failed turn lasts until the conversation is shown with its end in view; the conversation then tells the runtime it was seen. Whether to notify the person with a system notification is the app's choice: AgentKit sends none. A conversation without an `AgentChat`, such as one on `AgentConversationView`, offers the same through `conversation.state.attention`. A backend that predates attention reports nil, and a transport that answers no `markSeen` request is tolerated.

## Give the agent your app's tools

Your app provides its domain tools and their handlers. AgentKit supplies the native conversation, streaming, local CLI connection, model selection, tool results, and session lifecycle. The same tool definitions work with every provider.

```swift
let tools = AgentToolConfiguration([
    AgentToolDefinition(
        name: "add_title",
        description: "Add a title to the current video project.",
        inputSchema: [
            "type": "object",
            "properties": ["text": ["type": "string"]],
            "required": ["text"]
        ]
    )
]) { @MainActor call in
    guard let text = call.arguments["text"]?.string else {
        return .failure("A title is required.")
    }
    guard let context = AgentToolExecutionContext.current else { return .failure("Not a tool call.") }
    do {
        // The edit lands only while this call may still change the project.
        try context.withCommit { editor.addTitle(text) } // Your app's normal editing and undo path.
    } catch {
        return .failure("The call was cancelled before the title was added.")
    }
    return AgentToolResult(text: "Added the title.")
}

AgentChatView(folder: projectFolder,
              instructions: "Help edit this video using the application's tools.",
              tools: tools)
```

Application tools default to `.applicationOnly` access: Claude's built-in tools are disabled; Codex runs read-only with shell execution disabled and no approvals. The host remains responsible for validating arguments, authorizing operations, and committing undoable edits.

Handlers run in order per conversation and should honor cancellation before committing changes. AgentKit deduplicates retried call IDs, displays results, and returns `AgentToolResult.images` to both the model and UI. Each call carries `call.session`, the conversation that made it. A chat's tools refuse a call from a conversation it no longer shows, as after a new conversation replaced one mid-turn, so a late call never edits what is on screen now.

Application mode omits coding-specific commands, plan mode, provider-history import, and file-checkpoint rollback. Use your app's own undo tool. For a coding workspace, omit `tools`; to combine application and provider tools explicitly, pass `access: .providerTools` to `AgentToolConfiguration`.

Instructions that depend on live state are set on the chat whenever they change: `agent.instructions = base + skills.promptSection`, and `try agent.setTools(_:)` for tools. The shown conversation takes them at once, but an agent reads them only when it starts: with a conversation's first message, and the first after the app relaunched or the agent restarted. A running agent keeps what it started with; in an app with tools, starting with other instructions begins a fresh agent thread that reads the transcript kept so far.

Filmatte, a native macOS video editor, and the SuperRoutine Mac planner use it this way: their tool catalogs and handlers remain in each app, while AgentKit supplies the UI and the CLI transports. Filmatte's integration tests exercise real text-overlay and timeline edits through each installed provider.

## Fit an existing app

`AgentChatConfiguration` holds the rest, with defaults that suit a new app. An app that built its own workspace before keeps its conversations, providers and launch setup:

```swift
var configuration = AgentChatConfiguration(storage: AgentStorage(root: oldAgentsFolder, layout: .flat))
configuration.launch.executables[.codex] = Bundle.main.url(forResource: "codex-wrapper", withExtension: "sh")
configuration.launch.environment["MY_APP_SOCKET"] = socketPath
configuration.launch.providers = [.claude, .codex]     // offered on first run, in this order
configuration.savedSession = savedID.map { AgentChatSavedSession(session: $0, provider: .codex) }

let agent = AgentChat(folder: projectFolder, instructions: instructions, tools: tools, configuration: configuration)
```

- `storage` is where conversations and `agent-providers.json` live. `.standard` keeps each project in `<root>/Workspaces/<project>`; `.flat` in `<root>/<project>`, as apps that made their own `AgentWorkspace` storage beside the providers file did. Folders keep `ProjectId(stableFor:)`.
- `launch.executables` and `environment` change how agents start; `launch.providers` is written to an empty provider list once, so a first run can start without adding one. The `provider:` parameter picks which a first conversation starts with. `launch.retention` sets how long closed conversations are kept.
- `savedSession` continues a conversation the app saved itself, used only while AgentKit remembers none for the chat's `key`. From then on AgentKit remembers it, and the app can forget its own record.
- `launch.inheritsBillingCredentials` is covered under permissions and safety below.
- An agent with no folder, such as an app-wide assistant acting only through your tools, uses `AgentChat(projectNamed: "Assistant", ...)`. The name gives it `ProjectId(named:)`, the first 16 bytes of its SHA-256, so the same name finds the same conversations on every launch, and its agents start in an empty folder kept in the storage: `<root>/Folders/<project>` in `.standard` and the shared `<root>/Workspace` in `.flat`. That folder never moves, because agents resume their sessions by it.

Chats for one project share its workspace, so the first to open it decides its storage and launch options; give every chat of a project the same configuration.

`onEvent` tells the app what happens to the chat's conversations, in order, on the main actor:

```swift
agent.onEvent = { event in
    switch event {
    case .willStartConversation, .didShutDown: editor.cancelAgentOperations()
    case .turnDidStart: undoManager.beginUndoGrouping()
    case .turnDidEnd: undoManager.endUndoGrouping()
    case .didShowConversation, .didCloseConversation: break
    }
}
```

Every started turn ends, including one cut short when its conversation is replaced. `agent.submit("Tighten the cut", attachments: [frame])` sends a message on the person's behalf, leaving the draft alone, and `agent.insert(text:attachments:)` puts dictation or a marked-up frame into the composer for the person to finish. `hasMessages` tells whether there is a conversation to replace.

The view takes the app's own chrome. A `header` sits above the conversation in every state, opening and failed included; an `emptyState` replaces the greeting above the composer while the conversation is empty:

```swift
AgentChatView(agent) {
    AgentHeader(agent: agent)
} emptyState: {
    SuggestionList { prompt in Task { try await agent.submit(prompt) } }
}
.agentTheme(.glass)
```

The empty state is drawn inside the AppKit conversation, so pass it the models it reads rather than relying on the SwiftUI environment.

## Permissions and safety

An agent that edits files or runs commands asks first. These are the rules, and why each exists.

**Access modes.** The composer's access menu sets how a conversation answers the provider's approval requests: Ask every time asks for everything, Auto lets Claude read and search without asking and asks about the rest, and Full access allows everything the provider asks about. Claude's `WebFetch` asks even in Auto, because fetching a URL can carry what the agent has read to anywhere.

**Always Allow is narrow.** Choosing Always Allow on an approval grants one command exactly, one command prefix with plain arguments, one file or folder, or one web host, never the whole tool. Allowing `ls` never allows `rm -rf`. A prefix is refused when it names a shell, a wrapper such as `sudo` or `env`, or an interpreter, and a call with pipes, redirections, substitutions or other shell syntax is asked about even when its start matches. A folder grant never covers the root or the home folder, and a path is compared by its real location, so a symbolic link out of a granted folder is not covered. Only tools scoped by their own name, such as `Read` or an MCP server's tool, can be granted whole. Questions the agent asks and plan approvals are never granted.

**Grants stay in AgentKit.** The runtime keeps a grant on the conversation and never hands it to the provider as a lasting rule, so every call a grant covers still reaches AgentKit, where your policy is asked first. Switching a conversation to Ask every time ends its grants at once. Every grant made now, whether of a command, file, folder, host or a whole read-only tool, lasts only while the app runs and is never written to disk. The one exception predates scoped grants: a whole-tool grant an older AgentKit saved with a conversation, for a tool that can still be granted whole such as `Read` or an MCP server's tool, loads with it and is saved back with it until Ask every time clears it. Older whole-tool grants of shell, edit and fetch tools are dropped on load, with a notice.

**A host permission policy** is the app's own rule, consulted before the person is. It sees each tool approval a Claude, Codex or ACP agent requests, as an `AgentPermissionRequest` with the tool, its `kind` (`.read`, `.edit`, `.command`, `.network` or `.other`), the command, the paths, the web host and the working folder, and answers `.allow`, `.deny(reason:)` or `.ask`:

```swift
let policy = AgentPermissionPolicy { request in
    switch request.kind {
    case .network: return .deny(reason: "This app keeps agents offline.")
    case .read where request.pathsAreInside(): return .allow
    default: return .ask
    }
}
let workspace = try AgentWorkspace(folder: projectFolder, permissionPolicy: policy)
```

A deny holds over every access mode and every grant, and the agent is told why. `.ask` leaves the call to the grants, the access mode and the person, as if there were no policy. Treat a missing path or host as unknown, not as harmless: `pathsAreInside()` is false when the call names no path, and `domain` is nil for an address AgentKit can't read unambiguously. `AgentPermissionPolicy.first(a, then: b)` combines two. `decide` runs on an internal queue, so keep it quick and never call back into the conversation.

A policy only sees what the provider asks about. So that a deny can hold, AgentKit makes Codex in Full access ask about its commands (allowing them unless the policy denies), does not move ACP agents into their own unprompted modes, and keeps Claude Code out of its native Auto mode, with a notice. The policy never sees an agent's questions to the person, plan approvals or an MCP server's own prompts.

`AgentChat` has no `permissionPolicy` parameter yet. Open the workspace yourself as above, or set `agent.workspace?.permissionPolicy` once `await agent.open()` returns; the policy then applies from each conversation's next approval, and conversations resumed while the workspace opened were not covered.

**Claude's native modes.** `AgentNativePermissionMode` has `.acceptEdits` (Claude applies file edits in the working folder without asking) and `.auto` (Claude's own reviewer decides which calls need the person). A native mode sits beside the access mode and is kept on the conversation as `AgentChatSnapshot.nativePermissionMode`. It is set through `AgentRuntimeService.setNativePermissionMode(_:session:)`, so a host built on `AgentChat` does not offer it today. While a host policy is set, `.auto` is refused with a notice, because Claude's reviewer would approve calls the policy never sees; `.acceptEdits` is applied by AgentKit after the policy, for edits whose real location is inside the working folder. Only Claude Code takes a native mode, and an older CLI that refuses one leaves the conversation without it and says why.

**Never approved for the person.** Questions from the agent and plan approvals are the person's to answer each time: no mode, grant or policy answers them. A call whose command, path or address AgentKit can't read plainly is asked about, never guessed.

**Credentials.** A Mac app started from the Dock lacks the person's shell environment, so AgentKit asks their login shell once, in the background and under a short timeout, so agents see the PATH, proxy and certificate variables Terminal gives them. It holds back `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` and `CLAUDE_CODE_OAUTH_TOKEN`, whether the app inherited them or the shell profile sets them. With one of them, Claude Code bills that API account per token instead of the person's Claude subscription, without saying so. Set `configuration.launch.inheritsBillingCredentials = true` only when your users are meant to pay through such a key. A key the person adds under Variables in Agent Settings is passed either way. When Claude Code fails to sign in while a key was held back, the failure says so and names the variable.

**Child processes.** Each agent runs as the leader of its own process group, and every way it ends (stop, restart, idle retirement, failure, quitting) ends the whole group, so the shells, dev servers and MCP servers it started do not outlive it.

**Silence.** An Agent Client Protocol agent that says nothing for 10 minutes during a prompt (an hour while a tool runs) gets a notice in the conversation. AgentKit stops it after an hour of silence outside tools, and never while a tool runs. Change the limits with `workspace.stallLimits`, an `AgentStallLimits`; set `stopAfter` to nil to leave stopping to the person.

## Failures and recovery

A failed turn says what happened in one short sentence, offers the one action that helps, and keeps a diagnostic behind a disclosure. The runtime classifies failures into an `AgentTurnFailure` kept on the failed turn (`AgentChatTurn.failure`) and on its error notice. `kind` is one of `.authenticationRequired`, `.usageLimit`, `.overloaded`, `.contextTooLong`, `.network`, `.missingCLI`, `.sessionNotFound`, `.cancelled`, `.processCrashed` or `.unknown`. `recovery` is `.signIn`, `.retry`, `.compact`, `.chooseModel`, `.installCLI` or `.waitForReset`, and the conversation shows it as a button when it can do it: Sign In and Install CLI open the provider's settings (or its sign-in command or documentation, through your host services), Compact and Retry compacts the context and sends the prompt again, and Choose Model opens the model menu.

- A queue waits after a failure that would repeat until the person acts, such as a sign-in, a usage limit or a missing CLI, instead of delivering the next prompt into the same wall. `AgentTurnFailure.holdsQueue` says which.
- A usage-limit reset schedules a retry that keeps wall-clock time, so a Mac that slept through the reset sends it as it wakes, and it survives a restart.
- A transcript saved before failures were typed shows its notice text as it always did. Unknown kinds and recoveries from a newer backend decode and round-trip.
- When a provider no longer has a conversation's earlier session, as after its config folder changed or it cleaned up, the conversation continues in a new provider session that reads the transcript so far, and the message that found the session missing is sent again once. A notice says it happened.
- A transport reports a typed failure by filling `AgentChatTurn.failure` and the notice's `failure`, both optional, so an older client keeps working.

## Themes and narrow columns

In SwiftUI, a conversation without `.agentTheme(_:)` draws with the system's colors over the host's background and takes light or dark from its window and `.preferredColorScheme`: the ready-made `.agentTheme(.system)`. `.agentTheme(.glass)` makes its cards and composer translucent too, so they blend with a SwiftUI `.inspector`'s material with no seam; with Reduce Transparency on they are opaque. An app with one appearance pins either with `.agentTheme(.glass.colorScheme(.dark))`, which keeps the conversation dark whatever the window's appearance. Pass an `AgentTheme` for AgentKit's palettes instead; a theme whose interface color scheme is `.auto` still takes its light or dark appearance from the window it is shown in.

Every option is a modifier that applies to the conversations inside, for `AgentChatView` and `AgentConversationView` alike:

```swift
AgentChatView(folder: projectFolder)
    .agentStyle(.compact)              // tighter type and spacing for a narrow inspector
    .agentHostServices(host)           // open files and links in your app; see Connect your app
    .agentTheme(.glass)                // translucent panes over an inspector
```

`AgentChat` opens links and files in the Mac's default apps unless the host services open them. `AgentConversationView` adds `.onAgentConversationChange { state in ... }` and `.onAgentNewConversation { preferences in ... }` for hosts that bring their own connection.

Everything the agent does between two pieces of its writing, its thinking, reads, searches, edits and commands, shows as one line where it happened. While the agent works the line says what it is doing now, with the stretch's time; when it is done the line settles into a short summary such as "Edited 2 files, ran 3 commands · 32s", leading with anything that failed. Clicking it lists the steps, each opening its output, diff or file. Approvals, questions, plans, errors and the turn's changed files stay outside the line. `style.toolCalls = .expanded` shows a row per call instead.

The conversation is built for an inspector column, not only a window. Its width is whatever the container proposes, and it reflows down to about 300 pt: the composer shortens its hint and shows icons without labels, attachment chips shrink to a strip that hints at the next one, the file-change rows drop the words from their buttons, and `.agentStyle(.compact)` tightens the type and spacing further.

In AppKit, use `AgentTheme` to select light/dark palettes and appearance. Each controller can receive its own theme, and its provider marks, link icons and controls follow it; `followSystem()` observes appearance changes without polling. An application with one theme can apply it to `AgentTheme.shared` and pass that to every controller. With Increase Contrast on, dimmed text, borders and fills strengthen.

`AgentStyle` adapts the conversation to the app around it: font families and sizes, spacing, corner radii, control sizes and color overrides. In SwiftUI apply one with `.agentStyle(_:)`; with the default system look, a style without color overrides keeps the system's colors. In AppKit apply it with `setStyle(_:)` before building controllers:

```swift
var style = AgentStyle()
style.typography.fontFamily = "Inter"              // nil keeps SF; a missing family falls back to it
style.typography.monospacedFontFamily = "JetBrains Mono"
style.typography.fontSize = 13                     // chrome body; other chrome sizes scale with it
style.typography.conversationFontSize = 15         // message body; headings and code scale with it
style.spacing.message = 20                         // between turns
style.spacing.readableWidth = 720                  // widest conversation column
style.radii.composer = 12                          // or .uniform(0) for square corners
style.toolCalls = .expanded                        // a row per tool call instead of one line per stretch of work
style.colors = .init(
    light: ChromePaletteOverrides(background: ChromeColor(hex: 0xFFFFFF), accent: ChromeColor(hex: 0x4F46E5)),
    dark: ChromePaletteOverrides(accent: ChromeColor(hex: 0x818CF8))
)
theme.setStyle(style)
```

To draw exactly as a native Mac app does, call `theme.useSystemAppearance()`: it sets `.system` colors, draws diffs and terminal output with the system's red, green and yellow, follows the light or dark appearance and lets your background show through glass panes, keeping your style's typography and spacing. For the chrome colors alone, set `style.colors = .system`: the conversation draws with the system's semantic colors (window background, label colors, separators, red, orange and green) and the user's accent color, resolved for the theme's light or dark appearance, and recolors when the user changes the accent. Light and dark overrides still apply on top, such as `colors.dark.accent`.

Overriding a base color (`background`, `foreground` or `accent`) derives its tints again (muted text, borders, hover, the accent's soft fill and the text drawn on it) unless you override those too. Light overrides apply while the theme in use is light, and dark ones while it is dark.

Typography, spacing and radii are app-wide: the last style set wins, so give every theme the same one. Color overrides belong to the theme they are set on. Conversation text, spacing and colors update live; chrome fonts and radii apply to views built after the change.

Streamed text fades in word by word as it arrives, without holding any back. Reduce Motion shows it without the fade.

## Previews

`AgentConnection.preview()` is an offline conversation built on `AgentCore` alone: it shows a sample transcript and streams a scripted reply to every message, with no CLI, account or network. Use it in SwiftUI previews, UI tests and demos:

```swift
#Preview(traits: .fixedLayout(width: 340, height: 640)) {
    AgentConversationView(connection: .preview())
}
```

Pass `transcript:` and `reply:` to script your own. A preview is also the quickest way to see the conversation in a narrow column, in dark mode or with `.agentTheme(.glass)` before the app has an agent to ask.

## Keyboard commands

For menu items and shortcuts, add the Agent menu to your scene:

```swift
WindowGroup { ContentView() }
    .commands { AgentConversationCommands() }
```

It adds Stop (Command-Period), Allow Request and Deny Request (Shift-Command-Return and Shift-Command-Delete), Ask Agent, Toggle Plan Mode and Conversation History, acting on the conversation in the focused window. Each item is enabled only when it would act: Stop while the agent works, Allow Request and Deny Request while an approval waits (they answer that approval, never a later one, and stay off for a question or a finished turn), Toggle Plan Mode where the backend takes plan mode, and Conversation History where the connection keeps history. Inside a conversation, Escape stops the agent and Command-F, Command-G and Shift-Command-G find in it, with or without the menu. In the composer, Return sends, Shift-Return adds a line, and Tab completes a slash command. Bind your own menus by passing an `AgentShortcut` to `conversation.perform(_:)`; map your own command identifiers explicitly, since `AgentShortcut`'s raw values are AgentKit's.

## Accessibility

The conversation is plain AppKit, so it works with VoiceOver, Full Keyboard Access, Increase Contrast, Reduce Transparency and Reduce Motion without your app doing anything.

- VoiceOver rotors cover the whole conversation, not only the rows on screen: Messages, Tool calls, Headings, Links and Code blocks. A rotor step scrolls to the entry and reads it.
- Changes of state, such as the agent starting, finishing, failing or waiting on an approval, are announced once, not on every streamed word.
- The transcript can be read, selected and copied as text.
- The theme follows Increase Contrast, Reduce Transparency and the accent color live. A host that sets its own colors in `AgentStyle` should check contrast in both appearances, since AgentKit derives tints from the colors it is given.

## Diagnostics

Provider traffic can be recorded to reproduce a provider's behavior offline. Recording is off unless someone turns it on:

```sh
AGENTKIT_RECORD_SESSIONS=/absolute/path/to/folder YourApp.app/Contents/MacOS/YourApp
```

or from the host, once the workspace is open:

```swift
workspace.sessionRecording = AgentSessionRecording(directory: recordingsFolder)
```

Each provider process gets one file, `<conversation>-<time>-<provider>.agentrec.jsonl`, in that folder: a header, then one JSON line per event, with the launch arguments (never the environment), the lines AgentKit wrote, the lines the provider wrote, its standard error and its exit status. The folder and each file are readable by their owner only. A recording stops at 128 MB, and all recordings in the folder share 1 GB, the oldest deleted first.

Lines pass through the same redaction as logs, which replaces API keys, tokens, bearer headers, private keys and passwords of well-known shapes. A recording still holds the prompts, answers, file contents and paths of the conversation, so keep it private and delete it once it served. The variable is not passed on to the agents AgentKit starts, so tests of another AgentKit app run by an agent do not record too. A recording never affects the session: a failure to write stops it quietly.

Runtime errors go to unified logging; `AgentRuntimeLog.setErrorHandler` also sends them to your own log.

For contributors, `AgentReplayTests` replays a recording through the real runtime and conversation state machine against a scripted stand-in for the provider process, with no CLI, account or network. A scenario is a JSON-lines file in `Tests/AgentRuntimeTests/Fixtures/Replays` in the format a recording uses, plus lines for what the host does and the outcome to expect. A provider's misbehavior seen once becomes a fixture. Run the suite with:

```sh
swift test --filter AgentReplayTests
```

The format is described at the top of `AgentReplayHarness.swift`. `scripts/validate.sh` runs it with every other suite.

## Use the lower-level API

`AgentChatView` composes the three underlying modules. Use them directly to run several conversations per folder, open conversations in windows or tabs of your own, or talk to a backend other than local CLIs.

`AgentWorkspace(folder:storage:launch:)` and `AgentWorkspace(projectNamed:storage:launch:)` open the same workspaces `AgentChat` does; the full initializer takes a storage directory, project ID, executables and environment of your choosing:

```swift
let workspace = try AgentWorkspace(
    workingDirectory: projectDirectory,
    storageDirectory: applicationSupport.appendingPathComponent("my-workspace"),
    project: savedProjectID,           // persist and reuse on later launches
    instructions: "Help edit this video using the application's tools.",
    tools: tools
)

// Retain both objects. Persist the session ID to reopen the conversation.
let connection = workspace.connect(provider: .codex, session: savedSessionID)
let conversation = AgentConversationViewController(connection: connection)
```

Create UI objects on the main actor. Initialize a workspace off the main actor when loading persisted state. Creating a connection does not start a turn; the first submitted prompt starts the CLI.

Embed the controller directly in AppKit, or in SwiftUI with either:

```swift
AgentConversationView(connection: connection)      // the view owns the controller
AgentConversationView(controller: conversation)    // your model owns it
```

A view given a connection builds the controller, replaces it when the connection's session changes and disposes it when the view goes away. A view given a controller shows it, swaps when given another, and never disposes it. Neither needs `.id(...)`. Both take the room their container proposes, so they reflow to an inspector or split-view column, and take 380 x 560 pt in a sheet, popover or stack that proposes none. `conversation.state` is the same `@Observable` title, activity and attention `AgentChat` shows. `focusComposer()` called before the view is in a window focuses the composer once it is.

`executables`, `environment`, and `instructions` customize provider launches. Use a dedicated storage directory for each workspace; an ownership record and exclusive lock prevent accidental reuse or simultaneous writers. The working directory and storage directory are independent.

Without `AgentChat`, a host with one agent per document needs no records of its own: `ProjectId(stableFor:)` gives a folder the same ID on every launch, `resume(fallback:)` reopens the conversation shown last (or starts one), `startNew()` starts the next one with the last composer choices, and `remember(_:)` records those choices. A host that saved its own conversation ID before can hand it over once with `remember(session:)`, so moving to `resume` keeps the person's conversation.

```swift
let workspace = try AgentWorkspace(folder: documentFolder, tools: tools)
let theme = AgentTheme()
theme.useSystemAppearance()       // system colors, accent, light or dark, glass over your background
let conversation = AgentConversationViewController(connection: workspace.resume(), theme: theme, host: host)
conversation.onChange = { [weak conversation] in
    if let conversation { workspace.remember(conversation.newConversationPreferences) }
}
// New Conversation: build the next controller from `workspace.startNew()`.
```

The controller's `onChange` and `onTitleChange` fire once per change, not once per streamed revision. A host that refreshed something from every revision uses `onSnapshotChange` and reads `snapshot`.

## What the conversation includes

- Streaming replies, native Markdown, syntax-highlighted code, tables, math, and diagrams: flowcharts, sequence, class, state, ER, Gantt, pie, XY charts, mindmaps and timelines.
- An editable composer with attachments, model and reasoning selection, and plan mode.
- Tool activity, approvals, structured questions, prompt queues, and interruption.
- Search, prompt navigation, context usage, citations, and subagent activity.
- Persistent transcripts and drafts, provider-history import, and supported conversation forks.
- Recorded file changes, Git checkpoints, diff review, and guarded revert operations.
- Local file and media previews, including revision-checked ranged reads.

Provider features vary. The adapters retain each provider's behavior rather than simulating unsupported operations. `AgentConnection.capabilities` controls optional UI features; `.steering` offers Send Now, which hands a queued prompt or a draft, through the `sendAgentPromptNow` shortcut, to the running turn instead of queueing it. The composer shows one action at a time: Send while there is a draft, Stop while the agent works, else Dictate. Host-specific actions such as opening another conversation, launching a terminal, or previewing a pull request require host services.

How much of the agent's work shows is the person's choice, from the conversation's context menu under **Tool Calls**: Show All, Hide Successful (a call shows while it runs and stays only if it fails), Hide All, or Zen (each prompt, then the turn's final reply). Approvals, questions, failures, plans and task lists always show, and Find shows everything while it is open. The choice is remembered for the app; set `AgentToolCallVisibility.current` to choose it for the person.

## Connect your app

Pass `AgentHostServices` when constructing the controller to connect its actions to your application. File paths are resolved against the conversation's working directory.

```swift
var host = AgentHostServices(
    directory: { workingDirectory.path },
    isLocal: { true }
)
host.openFile = { path, line, column in
    editor.open(path: path, line: line, column: column)
}
host.openBrowser = { url in browser.open(url) }
host.runCommand = { command in terminal.run(command) }
host.remoteImages = { .clickToLoad }
host.showNotice = { message, style in notices.show(message, isError: style == .error) }

let conversation = AgentConversationViewController(connection: connection, host: host)
```

Local connections supply file reads and file suggestions automatically. Remote hosts can supply their own asynchronous file service. Navigation, repository metadata, pull request previews, workspace labels and notices are optional callbacks; without `showNotice`, notices appear in an AgentKit notice stack in the window, if it has one.

Repository metadata is read once per connection: an error with an `AgentCodedError` code, such as a folder outside Git, holds until `connectionChanged()`, while an uncoded failure is retried.

## Choose providers

Each `AgentChatProvider` kind describes its CLI through `spec`: executable, wire protocol, install and sign-in commands. Claude Code and Codex use their own streaming protocols; the other kinds speak the Agent Client Protocol, and `.acp` runs any ACP agent you name.

`workspace.providers`, an `AgentProviderStore`, keeps the configured providers in the storage directory's `agent-providers.json`. It lists only the providers the person added; a file older builds filled with every built-in kind keeps just the ones they changed. `write` adds providers, such as a second Claude account with its own home folder, or changes executables, arguments, environment, accent colors and model preferences. `check()` and `refreshingState()` report whether each CLI is installed, its version and sign-in, and `maintain` installs or updates it. Pass a provider's ID to start a conversation on it:

```swift
let connection = workspace.connect(provider: .claude, providerID: "claude-work", session: savedSessionID)
```

The model menu chooses the model and its reasoning effort, nothing else: each enabled provider's logo with its models in a submenu, then an Effort submenu. A provider that can't run says why on its row; it is fixed in agent settings, not from the menu. Models reload when the menu opens after a minute, and whenever `Notification.Name.agentProviderSettingsDidChange` is posted: AgentKit's settings post it after a change or a model refresh, and a host posts it after changing providers elsewhere. When the host supplies `AgentHostServices.openAgentSettings`, a new conversation with no provider added offers to add one in place of its composer; without it, a backend with no providers keeps offering the built-in kinds. Choosing another provider for a conversation that has begun hands it over: after the person confirms, the next message sends the new provider the conversation so far, because one provider can't resume another's. `workspace.usageLimits()` reads Claude and Codex plan limits; a custom transport offers both through `AgentConnection.providers` and `usageLimits`.

## Agent settings

Agent settings come in two layers, so an app can use AgentKit's or draw its own:

- `AgentProvidersModel` is the settings without views: an `ObservableObject` over an `AgentProviderManagement` with the providers, their checks, installs and models, and every change settings make: `add`, `update`, `remove`, `install`, `updateCLI`, `signIn`, `setArguments`, `setVariable`, `loadModels`, `setFavorite`, `setShown`, `move`, `addCustomModel` and more. Changes show at once and save in order; a failed one puts the reason in `errors[field]`. `presentAddProvider(on:)` shows AgentKit's Add Provider form for any view.
- `AgentSettingsView` (SwiftUI) and `AgentSettingsWindowController` draw it as AgentKit's settings: the providers with each one's status, a page per provider with its version and install or update, sign-in, name, accent color, executable, folders, launch arguments, Claude's auto-compact size, variables and models, which can be favorited, reordered, hidden, refreshed or added by ID, and the Add Provider form in three steps (the kind of agent, its label, ID and accent color, then how it runs and signs in), which checks the CLI and sign-in as it is filled in and keeps a second account in a folder of its own.

```swift
AgentSettingsWindowController.show(workspace.providerManagement)    // AgentKit's window
conversation.showAgentSettings()                                    // the conversation's backend

let providers = AgentProvidersModel(workspace.providerManagement)   // your own views
providers.startMonitoring()
providers.update("claude-work", .name) { $0.name = "Work" }
```

A conversation whose connection has `providerManagement` opens AgentKit's window when no provider is added; `AgentWorkspace` supplies one. Pass one `AgentProviderStore` as `providers` to every `AgentWorkspace` so the person adds providers once for the app rather than once per workspace. A host with its own settings sets `AgentHostServices.openAgentSettings` and `addAgentProvider` instead, and a remote backend supplies its own `AgentProviderManagement`, naming its `computer`. Sign-in runs through `AgentHostServices.runCommand`, or in Terminal without it.

## Conversation history

`AgentConversationHistory` lists the conversations a new one can continue: those kept in the library, archived or cleared, then those a provider's CLI saved for the folder. `load()` reads them, `search(_:)` filters, `continue(_:in:)` reopens or imports one, and `delete(_:)` removes a kept one for good.

`conversation.showHistory()`, like `/resume`, shows AgentKit's history picker. To draw your own, set `AgentHostServices.presentHistory`; it receives the history and a closure that continues the chosen entry as the picker would, taking over an unused conversation, else opening beside it through `onShowConversation`. `conversation.makeHistory()` gives the history for a view outside any conversation's flow.

```swift
host.presentHistory = { history, choose in
    Task { try await history.load(); myHistoryView.show(history.entries, onPick: choose) }
}
```

## New conversations

An empty conversation is AgentKit's new-conversation screen: the composer with the model menu, starting with the provider, model and effort it is given. `conversation.newConversationPreferences` holds those of an open one, so `/new` and a New Conversation command can start the next one the same way:

```swift
conversation.onNewConversation = { [weak conversation] in
    let start = conversation?.newConversationPreferences
    let next = AgentConversationViewController(connection: workspace.connect(provider: start?.provider ?? .claude, providerID: start?.providerID))
    if let start { next.restorePreferences(defaults: nil, draft: start) { _ in } }
    // show `next` in a window, tab or pane of your own
}
```

`AgentNewConversation` chooses outside a conversation, such as in a toolbar: it reads the enabled providers and their models from an `AgentProviderManagement` or a connection, keeps the chosen `preferences`, and `makeMenu()` builds the same model and effort menu for a button of your own.

## Own the lifecycle

`AgentChat` handles everything in this section. With the lower-level API, hiding a view does not cancel the agent. This allows multiple conversations and background work. For an explicit close, first ask `canClose()`, then call `closeConversation()` and `dispose()` after the host commits to closing it.

Before application termination:

1. Await `conversation.flushDraft()` for each controller.
2. Dispose the conversation controllers.
3. Run `workspace.shutdown()` off the main actor and wait for it to return.

While any conversation works or runs agents, the workspace keeps the Mac from idle-sleeping, though its display may sleep; set `keepsMacAwakeWhileWorking` to false to leave sleep to the system. A provider process idle for 20 minutes stops, and the next message starts it again on the same provider conversation where the provider can resume one. A retry scheduled for a usage limit's reset keeps wall-clock time, so a Mac that slept through the reset sends it as it wakes, and it survives a restart.

Shutdown interrupts running work, saves state, finishes observers, and releases the workspace lock. It is idempotent. A turn it cut short carries on by itself the next time the workspace opens, as one cut short by a crash does, unless the person was stopping it or three such resumes in a row made no progress. The example demonstrates an AppKit termination handler that keeps the main run loop available while the draft is saved. An agent cannot outlive its host process without an application-owned helper or daemon.

While an agent works, its streamed text is saved about every two seconds, so a crash loses at most a few seconds of a reply, and an idle conversation saves within half a second of a change. A record the runtime can't read is never overwritten: it moves to an `unreadable` folder in the conversation store under a name that says when, and the conversation starts again from what can be read. A draft that can't be read is set aside the same way.

## Use your own transport

`AgentUI` depends only on `AgentCore`. Construct an `AgentConnection` with a request closure and an observation-stream factory, plus whichever optional services your backend supports. Each observer must receive its own stream. Revision notifications can coalesce; the UI reconciles authoritative snapshots and deltas.

Declare what your backend handles in `capabilities`. The default, `.all`, is kept for transports written before capabilities existed and claims the model menu, plan mode, attachments, the prompt queue, provider commands and Send Now. A new transport should list its own, such as `connection.capabilities = [.promptQueue]`, so the conversation shows only controls that work. When a request for plan mode or Send Now throws `ErrorCode.unsupported` anyway, the conversation stops offering that control for the rest of its life.

This lets a desktop UI talk to a separate local helper or remote server while the helper alone links `AgentRuntime`. The package has no dependency on Tab's daemon, sockets, workspace layout, terminal engine, or application model.

For an application-owned transport, build an `AgentConnection` and provide host navigation through `AgentHostServices`. Implement `AgentCodedError` on transport errors so the UI can distinguish unsupported services and missing conversations, and set `backendAdvice` to tell people how to update your server when it predates a service, such as "Update the app on it, then restart it."

New fields on the wire are optional, so a server and client of different versions keep working: attention, typed failures and native permission modes are absent from servers that predate them, and unknown kinds and reasons from newer ones decode and round-trip. Keep it so when you add a field.

## Serve multiple projects

`AgentRuntimeService` owns a shared conversation store for hosts with multiple projects or a socket/SSH transport. Supply a project-to-directory resolver and optional `AgentLaunchContext` for application instructions, environment values, stall limits and a permission policy. Route agent requests through `handle`, `conversation`, `attachment`, `checkpoint`, `modelCatalog`, `composerContext`, `history`, and `importHistory`. Forward revision notifications from `changed` to remote clients, or use independent `observe` streams. `AgentWorkspace` uses this same runtime with a single project resolver.

The service accepts an existing conversation directory directly. It preserves snapshot, transcript, attachment, checkpoint, and queue formats; clearing archives prior resources before resetting the original session.

The service locks its store; a second owner fails with `FileLock.Failure.held`, and other lock failures throw. A host that already owns the store exclusively, such as a server holding its own profile lock, passes `hostOwnsStore: true` to serve a store it can't lock, such as a read-only folder.

Call `refuseNewRequests` before host shutdown, then `shutdown` off the main thread: it waits until every provider it started has exited, including model and command discovery, and every checkpoint being taken and revert under way is written, then flushes and releases the store, which can be opened again once it returns. It needs no free Swift task worker, so tasks may call it together. `tryRefuseIfIdle` reserves shutdown atomically only when no conversation is live.

A client-server host can use the three underlying products this way: AgentCore on its wire, AgentRuntime in its server, and AgentUI in its desktop adapter.

## Conversation commands

Use `/help` for the supported commands and `/skills` to refresh installed skills. `/clear` resets the current conversation and archives its history; `/new` opens a conversation through the host. `/compact` uses provider compaction, `/fork` requires a host that can open another conversation, and `/copy` and `/export` include retained paginated history.

Return executes commands; Tab completes them. Commands unavailable in the host preserve the draft and explain the limitation. The [command reference](commands.md) lists every command and how it is routed.

## Migrate an existing app

These behaviors changed since 1.17. Nothing needs code changes, but each can be seen.

- **`onChange` fires only on real changes.** A controller's `onChange` and `onTitleChange` fire when the title, activity or attention changes, not on every streamed revision. A host that refreshed something from each revision moves to `onSnapshotChange`, which fires for every update.
- **The default theme follows the system.** A conversation draws with the system's colors, accent and light or dark appearance. To keep AgentKit's own palettes, pass an `AgentTheme`.
- **Always Allow is scoped.** A grant covers one command, command prefix, file, folder or host, not a whole tool. Old whole-tool grants for shell, edit and fetch tools are dropped when a conversation loads, with a notice, and the agent asks again.
- **`WebFetch` asks in Auto.** Claude's fetch tool asks even where it did not before, because it can send what the agent has read anywhere.
- **Inherited billing credentials are not passed.** An `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` or `CLAUDE_CODE_OAUTH_TOKEN` in the app's environment or the person's shell profile no longer reaches Claude Code, so it bills the Claude subscription, not an API account. Set `launch.inheritsBillingCredentials` to restore it.
- **Streamed text is saved every two seconds** while the agent works, so a crash keeps nearly all of a reply.
- **Checkpoint refs moved.** New file checkpoints are kept under `refs/agentkit/checkpoints/` in the project's Git directory. Checkpoints under the older `refs/tab/checkpoints/` are still read, and nothing is rewritten.
- **Provider environment comes from the login shell,** so agents started from a Dock-launched app see the PATH, proxy and certificate variables of Terminal.
- **Unreadable files are kept.** A transcript, queue or draft that fails to decode moves aside instead of being replaced, and persistence tolerates fields it does not know.
- **A dead provider session recovers.** A provider that lost a conversation's session no longer fails every later message; the conversation continues in a new session.

## Run the example

```sh
swift run AgentKitExample
```

The example is a SwiftUI editor window with the agent in its inspector, in about 90 lines on `AgentChatView`. By default it shows `AgentConnection.preview()`: an offline, streaming conversation that uses no provider account and makes no model requests. To use a real CLI:

```sh
swift run AgentKitExample --directory /path/to/project                    # Claude Code
swift run AgentKitExample --directory /path/to/project --provider codex   # Codex
# Application-tool example: ask it to change the window title.
swift run AgentKitExample --directory /tmp --app-tools
```

To build a native app bundle:

```sh
scripts/bundle-example.sh
open 'build/AgentKit Example.app'
```

## Validate

```sh
scripts/validate.sh
```

Validation builds with warnings as errors, runs the XCTest suites, bundles the standalone example, and verifies its ad-hoc signature. Provider tests exercise real local fixture subprocesses without credentials or model usage, and recorded provider sessions replay through the runtime.

Tests cover streaming, protocol normalization, interruption, queues, persistence, file safety, native rendering, application-tool registration, retry deduplication, cancellation, approvals and permission policies, failure classification and process cleanup. Live provider compatibility should also be checked when upgrading a CLI; [integration verification](VALIDATION.md) records the last live run.

## License and notices

AgentKit is [MIT licensed](../LICENSE). Code and artwork adapted from other projects keep their own licenses, listed in the [third-party notices](../THIRD_PARTY_NOTICES.md). Every release is described in the [changelog](../CHANGELOG.md).
