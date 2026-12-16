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
xcodegen generate && xcodebuild test -project Kouen.xcodeproj -scheme Kouen -destination platform=macOS -only-testing:KouenUITests
```

## Folders

- `Apps/Kouen/Sources/KouenApp/` — macOS application and UI
- `Packages/` — shared core, settings, terminal, daemon, and supporting libraries
- `Tools/` — CLI and MCP server
- `Tests/` — Swift test targets (`swift test`) and XCUITests (`Tests/KouenUITests/`)
- `docs/` — user guides and reference documentation

See [ARCHITECTURE.md](ARCHITECTURE.md) for package dependencies and [docs/USAGE.md](docs/USAGE.md) for install and CLI instructions.

## Mobile

Kouen is a macOS-only app with no built-in mobile client or relay. On mobile, use these tools instead:

- **Claude mobile / Antigravity web / Codex in ChatGPT**: Kouen defaults `agentSessionModes` in `settings.json` to `remote-control` for Claude Code (`claude --remote-control`), Antigravity (`agy --remote-control` + `agy remote-control start`), and Codex (`codex remote-control start` via `AgentRemoteControlDaemonService`). Sign in to each CLI once on the Mac and it shows up in the corresponding mobile/web app.
