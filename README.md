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

## Docs

- [PRODUCT.md](PRODUCT.md) — product vision, features, scope, and business/user terms
- [DESIGN.md](DESIGN.md) — macOS chrome, tokens, UI surfaces, and visual guidelines
- [PROJECT_STRUCTURE.md](PROJECT_STRUCTURE.md) — folder tree, role-to-path map, module inventory, and test commands
- [ARCHITECTURE.md](ARCHITECTURE.md) — system layers, protocols, domain language, testing invariants, and decisions
- [docs/USAGE.md](docs/USAGE.md) — install and CLI instructions
- [docs/CLOSED_LID.md](docs/CLOSED_LID.md) — keeping the Mac awake while agents work, including with the lid closed

See [PROJECT_STRUCTURE.md](PROJECT_STRUCTURE.md) for the full folder tree, module inventory, and entry points.

## Mobile

Kouen is a macOS-only app with no built-in mobile client or relay. On mobile, use these tools instead:

- **Claude mobile / Antigravity web / Codex in ChatGPT**: Kouen defaults `agentSessionModes` in `settings.json` to `remote-control` for Claude Code (`claude --remote-control`), Antigravity (`agy --remote-control` + `agy remote-control start`), and Codex (`codex remote-control start` via `AgentRemoteControlDaemonService`). Sign in to each CLI once on the Mac and it shows up in the corresponding mobile/web app. Claude and Antigravity jobs you start from the phone show in the sidebar, to read and continue on the Mac.
