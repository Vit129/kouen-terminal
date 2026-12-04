# Kouen

Kouen is a native macOS terminal app written in Swift. It includes a terminal engine, a session daemon, a CLI, an embedded browser, and agent session tools.

## Run

Requires macOS 15+, Xcode 16+, and Swift 6.

```sh
make run       # run the app
make preview   # run an isolated development build
```

## Test

```sh
swift test
Tests/robot/run.sh
```

## Folders

- `Apps/Kouen/Sources/KouenApp/` — macOS application and UI
- `Packages/` — shared core, settings, terminal, daemon, and supporting libraries
- `Tools/` — CLI and MCP server
- `Tests/` — Swift test targets and Robot Framework checks
- `docs/` — user guides and reference documentation

See [ARCHITECTURE.md](ARCHITECTURE.md) for package dependencies and [docs/USAGE.md](docs/USAGE.md) for install and CLI instructions.

## Mobile

Kouen is a macOS-only app with no built-in mobile client or relay. On mobile, use these tools instead:

- **Termius (Tailscale SSH)**:
  1. On the Mac: enable **System Settings → General → Sharing → Remote Login**, install **Tailscale** on both Mac and mobile, and run `kouen-cli install` (adds `kouen-cli` to PATH).
  2. From Termius, SSH into `<user>@<mac-tailscale-host>` and run `kouen-cli new-tab --attach` (opens a new tab in Kouen and attaches) or `kouen-cli attach-window`.
- **Claude mobile / Antigravity web / Codex in ChatGPT**: Kouen defaults `agentSessionModes` in `settings.json` to `remote-control` for Claude Code (`claude --remote-control`), Antigravity (`agy --remote-control` + `agy remote-control start`), and Codex (`codex remote-control start` via `AgentRemoteControlDaemonService`). Sign in to each CLI once on the Mac and it shows up in the corresponding mobile/web app.
