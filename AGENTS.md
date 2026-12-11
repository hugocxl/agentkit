# AgentKit

Native Swift package for macOS 14+ on Apple silicon with four library products: `AgentCore`, `AgentRuntime`, `AgentUI`, and the `AgentKit` umbrella. `AgentKit` may depend on all three, re-exports them, and is the only place conveniences that need both UI and runtime live (`AgentChatView`, `AgentChat`).

## Commands

```sh
swift build
scripts/validate.sh               # warnings-as-errors build, batched tests, example bundle
scripts/bundle-example.sh         # build build/AgentKit Example.app (isolated in worktrees)
scripts/stop.sh                   # quit this checkout's example app
swift test --filter AgentReplayTests   # replay recorded provider sessions against scripted processes
cd website && npm ci && npm run build:site && npm run check:site
website/scripts/pictures.sh <hugocxl.com checkout> [library]   # re-render the home page's pictures
```

A change is finished only when `scripts/validate.sh` passes. If a task opened the example app, run `scripts/stop.sh` before finishing.

## Why & Invariants

- **Strict module boundaries:** `AgentCore` owns portable conversation records and transport contracts; `AgentRuntime` depends only on `AgentCore` and Apple frameworks (no AppKit or Tab dependencies); `AgentUI` depends only on `AgentCore`, Apple frameworks, and `@hugocxl/icons` (no runtime dependency); only `AgentKit` combines UI and runtime, and the example app uses it.
- **Host-agnostic design:** never introduce app-specific project stores, sockets, pane layouts, or settings. Host integrations belong in `AgentHostServices`; backend integrations use `AgentConnection`. Keep AppKit rendering primary (SwiftUI is only an embedding wrapper).
- **Persistence & safety:** persistence must tolerate missing optional fields and preserve transcript/queue compatibility. No force unwraps or `try!` outside tests.
- **Approvals stay inside AgentKit:** Always Allow grants live in the runtime and are never handed to a provider as lasting rules. The host's `AgentPermissionPolicy` is asked first, then grants, then the access mode, then the person, so a deny always holds. Grants are scoped to one command, file, folder or host.
- **Append-only persistence formats:** add optional fields and new enum values that decode as unknown; never rename, repurpose or remove a saved key. A file that cannot be read moves to quarantine and is never overwritten.
- **Credentials:** agents never inherit `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` or `CLAUDE_CODE_OAUTH_TOKEN` unless the host opts in, because they silently change what the person pays. Recordings and logs go through redaction.
- **Offline CI testing:** test subprocess and lifecycle risks with fixture providers — never require credentials in CI. `scripts/test-batches.py` bounds fixture processes because AppKit defers native text-view cleanup. A provider misbehavior seen once becomes a replay fixture in `Tests/AgentRuntimeTests/Fixtures/Replays`; the visual harness used to review rendering is not part of the repo.
- **Version parity:** keep `AgentKitVersion`, example bundle version, `CHANGELOG.md`, and install snippet in `website/content/INTEGRATION.md` in agreement.
- **Worktrees & website:** linked worktrees give `AgentKit Example.app` a unique bundle ID via `scripts/worktree.sh`. All website tooling and docs live inside `website/` (no root `package.json` or `docs/`). Never use bare `git stash`.

## Commits & Releases

- Commit and push only when asked.
- Commit messages must use `<Added|Changed|Removed|Improved|Fixed>: <One user-facing sentence.>` (enforced by `.githooks/commit-msg`, which automatically prepends `CHANGELOG.md` and triggers `.githooks/post-commit` to tag `vX.Y.Z`).
- Every push to `main` validates, pushes new `vX.Y.Z` tags, and publishes GitHub Releases automatically. Do not tag by hand.
