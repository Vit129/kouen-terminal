# Project Structure (`kouen-terminal`)

> Linked docs: [README.md](README.md) | [PRODUCT.md](PRODUCT.md) | [DESIGN.md](DESIGN.md) | [ARCHITECTURE.md](ARCHITECTURE.md)

## Folder tree

```text
kouen-terminal/
  README.md, PRODUCT.md, DESIGN.md, PROJECT_STRUCTURE.md, ARCHITECTURE.md
  Package.swift, project.yml, Makefile, version.json, cliff.toml, CHANGELOG.md
  sheet-cheat.html                     Generated keyboard/command cheatsheet (make cheatsheet)
  Apps/
    Kouen/Sources/KouenApp/
      main.swift, AppDelegate.swift    macOS NSApplication entry point and window/menu lifecycle
      AppIntents/                      Shortcuts / App Intents integration
      Resources/                       Info.plist, entitlements, app icon assets
      Scripting/                       AppleScript / scripting bridge
      Services/                        App-level coordinators (DaemonClient, SSHTunnelManager, etc.)
      Settings/                        Settings window views and controllers
      UI/                              Chrome, Sidebar, Terminal, Diff, Review, FileTree, FileEditor,
                                       Agents, Automations, CommandPalette, History, NeedYou, Notifications, PhoneJobs,
                                       SidePanel, Shared
  Packages/
    CKouenSys/                         C shim for variadic ioctl and POSIX PTY helpers
    KouenIPC/                          Wire contracts (ipcProtocolVersion), agent registry, launch commands
    KouenSettings/                     KouenSettings model, project config, shell RC integration
    KouenCommands/                     Command parser/executor, tmux-style commands, SGR mouse, board model
    KouenCore/                         Shared domain services (worktrees, TaskStore, history, persistence)
    KouenGit/                          Headless Git command runner, models, and output parsers
    KouenTerminalEngine/               Pure-Swift VT100/Xterm parser and screen grid model
    KouenCopyMode/                     UI-agnostic keyboard copy-mode state and reducer
    KouenCompositor/                   Headless terminal grid compositor for split panes and attach-window
    KouenTheme/                        Theme catalog (.kouentheme) + BundledThemesData.swift
    KouenLSP/                          LSP client, server registry, and transport (21 languages)
    KouenSyntaxResources/              Bundled Tree-sitter grammars and offline Markdown/Mermaid resources
    KouenDaemon/
      Sources/KouenDaemon/             KouenDaemonCore library (SurfaceRegistry, socket server, awake coordinator, checkpoints)
      Sources/KouenDaemonMain/         KouenDaemon executable entry point
    KouenSleepHelperCore/              Pure lease-ledger & socket framing library (macOS; imports KouenIPC only)
    KouenOnboarding/                   First-run macOS onboarding wizard
    KouenTerminalRenderer/             CoreText + Metal glyph atlas and GPU frame builder (macOS)
    KouenTerminalKit/                  AppKit terminal host view (TerminalHostView, input/gestures) (macOS)
  Tools/
    kouen/Sources/KouenCLI/            kouen-cli executable (attach, send-keys, capture-pane, undo, verify, cc, history, task)
    kouen-mcp/Sources/KouenMCP/        kouen-mcp executable (stdio + HTTP/SSE MCP server)
    kouen-sleep-helper/Sources/KouenSleepHelper/  Root LaunchDaemon managing PID-bound pmset disablesleep leases (macOS)
  Tests/
    KouenAppTests/, KouenCoreTests/, KouenDaemonTests/, KouenGitTests/,
    KouenCLITests/, KouenMCPTests/, KouenSleepHelperTests/, KouenTerminalEngineTests/, KouenTerminalKitTests/,
    KouenTerminalRendererTests/, KouenCompositorTests/, KouenCopyModeTests/,
    KouenOnboardingTests/, KouenThemeTests/, KouenBenchmarks/, KouenUITests/
  Scripts/
    run.sh, preview.sh, start.sh, start.mjs, prepare-release.sh, full-cycle.sh, ...
    tests/                             Shell tests for release/install/worktree scripts
  docs/                                User guides, MCP docs, orchestrator contract, release docs
  rules/                               Project-local rules (build-release.md, concurrency.md, ipc-protocol.md)
```

## Role to path

| Role | Path | Notes |
|---|---|---|
| Contracts & models | `Packages/KouenIPC/` | Wire contracts, `AgentKind`, `AgentProviderRegistry`, `AgentSessionMode`, `AgentExecutionProfile` |
| Config & settings | `Packages/KouenSettings/`, `Packages/KouenTheme/` | User settings, shell RC wiring, `.kouentheme` catalog and base64 bundle |
| Pure domain / engine | `Packages/KouenTerminalEngine/`, `Packages/KouenCopyMode/`, `Packages/KouenCompositor/`, `Packages/KouenCommands/` | VT grid engine, copy-mode reducer, pane compositor, command parser (no AppKit/Metal) |
| Core & integrations | `Packages/KouenCore/`, `Packages/KouenGit/`, `Packages/KouenLSP/`, `Packages/CKouenSys/` | Worktree manager, `TaskStore`, `AgentHistoryScanner`, persistence, Git, LSP, POSIX shim |
| Daemon | `Packages/KouenDaemon/Sources/KouenDaemon/`, `Packages/KouenDaemon/Sources/KouenDaemonMain/` | Background server (`KouenDaemonCore` + executable `main.swift`) |
| CLI & MCP tools | `Tools/kouen/Sources/KouenCLI/`, `Tools/kouen-mcp/Sources/KouenMCP/` | Thin clients over shared headless packages (never import `KouenDaemonCore`) |
| Presentation (macOS) | `Packages/KouenTerminalRenderer/`, `Packages/KouenTerminalKit/`, `Packages/KouenOnboarding/`, `Packages/KouenSyntaxResources/` | Metal renderer, AppKit terminal view, onboarding wizard, syntax/markdown bundles |
| Application & UI | `Apps/Kouen/Sources/KouenApp/` | App entry (`main.swift`, `AppDelegate.swift`), coordinators (`Services/`), SwiftUI/AppKit UI (`UI/`, `Settings/`) |
| Tests | `Tests/*Tests/`, `Tests/KouenBenchmarks/`, `Tests/KouenUITests/`, `Scripts/tests/` | SwiftPM unit/integration tests, benchmarks, XCUITests, and shell script tests |
| Tooling & docs | `Scripts/`, `docs/`, `rules/` | Build/preview/release scripts, user/architecture guides, project rules |

## Where the window's parts live

Under `Apps/Kouen/Sources/KouenApp/UI/` unless a path is given. Rules for each part: [ARCHITECTURE.md](ARCHITECTURE.md) § Session-first window.

| Part of the window | Folder | Start reading at |
|---|---|---|
| Session list, projects and groups | `Sidebar/` | `KouenSidebarPanelViewController.swift`, `SidebarListModel.swift`, `SidebarSessionListView.swift` |
| Title bar and session names | `Terminal/`, `Services/AgentTaskTitleStore.swift` (app folder) | `SessionTitleBarView.swift`, `SessionNameLogic.swift` |
| Side panel frame, Files and Browser sections | `SidePanel/` | `WorkbenchLayout.swift`, `WorkbenchLayoutController.swift`, `FilesSectionView.swift` |
| Changes and Checks sections | `Review/` | `ReviewChangesView.swift`, `ReviewChecksView.swift`, `WholeFileDiff.swift` |
| File tree and editor | `FileTree/`, `FileEditor/` | `FileTreeTextMatches.swift`, `FileChangesOverlay.swift` |
| Search window (⌘P) | `CommandPalette/` | `CommandPaletteController.swift`, `PaletteModel.swift`, `PaletteSearchLogic.swift` |
| Past sessions and sessions from other devices | `History/` | `AgentSessionCommands.swift`, `ExternalSessionsModel.swift` |
| "N need you" | `NeedYou/` | `NeedYouLogic.swift`, `NeedYouModel.swift` |
| Phone jobs | `PhoneJobs/` | `PhoneJobPresenter.swift`, `PhoneJobRow.swift` |
| Reading agents' transcripts and stores | `Packages/KouenCore/Sources/KouenCore/Agents/` | `AgentTaskTitle.swift`, `AgentHistoryRelevance.swift`, `PhoneJob.swift` |

## Module Inventory

| Module | Path | Role | Target Platform |
|---|---|---|---|
| `KouenIPC` | `Packages/KouenIPC/` | Wire contracts (`ipcProtocolVersion = 18`+): `IPCMessage`/`IPCCodec`, agent snapshots/summaries, `AgentSessionMode`, `AgentExecutionProfile`, `AgentProviderRegistry`, `AgentLaunchCommands` | All |
| `KouenSettings` | `Packages/KouenSettings/` | `KouenSettings` model, project config, shell RC wiring | All |
| `KouenCommands` | `Packages/KouenCommands/` | Command parser/executor, tmux-style command set, SGR mouse, board model | All |
| `KouenCore` | `Packages/KouenCore/` | Shared domain logic: worktree manager, `TaskStore`, `AgentHistoryScanner`, paths/LaunchAgent installer, keybindings, persistence | All |
| `KouenGit` | `Packages/KouenGit/` | Headless Git execution runner, models, and output parsers | All |
| `KouenTerminalEngine` | `Packages/KouenTerminalEngine/` | Pure-Swift VT100/Xterm parser and screen grid model (no AppKit/Metal) | All |
| `KouenCopyMode` | `Packages/KouenCopyMode/` | UI-agnostic keyboard copy-mode reducer | All |
| `KouenCompositor` | `Packages/KouenCompositor/` | Pure headless terminal grid compositor for split panes and CLI `attach-window` | All |
| `KouenTheme` | `Packages/KouenTheme/` | Theme catalog (`.kouentheme`), base64 embedded in `BundledThemesData.swift` | All |
| `KouenLSP` | `Packages/KouenLSP/` | LSP client, server registry, transport (21 languages) | All |
| `CKouenSys` | `Packages/CKouenSys/` | C shim for variadic `ioctl` and POSIX PTY helpers | Darwin / Glibc |
| `KouenDaemonCore` / `KouenDaemon` | `Packages/KouenDaemon/` | Daemon library and executable: socket server, PTY registry, keep-awake coordinator (`DaemonAwakeCoordinator`, `+SystemSleep` for sleeping a closed Mac), checkpoints/verify, automations, agent adapters, headless workers | All |
| `KouenSleepHelperCore` / `KouenSleepHelper` | `Packages/KouenSleepHelperCore/`, `Tools/kouen-sleep-helper/` | Root LaunchDaemon + pure lease ledger (`CLOCK_MONOTONIC_RAW`, `pmset -a disablesleep` authority) | macOS |
| `KouenCLI` | `Tools/kouen/Sources/KouenCLI/` | Command-line client (`attach`, `send-keys`, `capture-pane`, `undo`, `verify`, `cc`, `history`, `task`) | All |
| `KouenMCP` | `Tools/kouen-mcp/Sources/KouenMCP/` | MCP server (`kouen-mcp`): stdio and remote HTTP/SSE transports; browser, task, worktree, host, automation, and worker tools | All |
| `KouenSyntaxResources` | `Packages/KouenSyntaxResources/` | Tree-sitter grammar and markdown/mermaid preview bundles | macOS |
| `KouenOnboarding` | `Packages/KouenOnboarding/` | First-run onboarding flow | macOS |
| `KouenTerminalRenderer` | `Packages/KouenTerminalRenderer/` | CoreText & Metal glyph atlas, GPU frame builder, wide-gamut sRGB/Display P3 | macOS |
| `KouenTerminalKit` | `Packages/KouenTerminalKit/` | AppKit terminal host view (`TerminalHostView`, gesture/input handling, pane overlay placement) | macOS |
| `KouenApp` | `Apps/Kouen/Sources/KouenApp/` | Native macOS application: windows, sidebar, side panel, search window, Automations, diff and file editor | macOS |

## Structure deviations

- §2 no stray files at root (STRONG) — `sheet-cheat.html` stays at the repo root: it is generated by `Scripts/generate-cheatsheet.js` (`make cheatsheet`) and linked from the Makefile at that path — revisit if the generator output moves under `docs/`.

## Entry points & test commands

- **macOS App:** `Apps/Kouen/Sources/KouenApp/main.swift` (`AppDelegate.swift`) — launch via `make run` (existing `Kouen.app`) or `make preview` (isolated dev build).
- **Daemon:** `Packages/KouenDaemon/Sources/KouenDaemonMain/` (`KouenDaemon`).
- **Root Sleep Helper:** `Tools/kouen-sleep-helper/Sources/KouenSleepHelper/` (`KouenSleepHelper`).
- **CLI & MCP:** `Tools/kouen/Sources/KouenCLI/` (`kouen-cli`) and `Tools/kouen-mcp/Sources/KouenMCP/` (`kouen-mcp`).
- **Unit & package tests (`Tests/*Tests/`):** `swift test`
- **Regression guards (before build):** `swift test --filter BrowserPaneGuardTests --filter MemoryLeakGuardTests --filter EmbeddedAISDLCRemovalTests --filter ArchitectureGuardTests`
- **Benchmarks (`Tests/KouenBenchmarks/`):** `KOUEN_BENCHMARKS=1 swift test -c release --filter KouenBenchmarks` (or `make bench`)
- **UI tests (`Tests/KouenUITests/`):** `xcodegen generate && xcodebuild test -project Kouen.xcodeproj -scheme Kouen -destination platform=macOS -only-testing:KouenUITests`
- **Script tests (`Scripts/tests/`):** `./Scripts/tests/scripts-smoke-test.sh`, `./Scripts/tests/worktree-clean-test.sh`, `./Scripts/tests/full-cycle-test.sh`, `./Scripts/tests/install-graceful-detach-test.sh`, `./Scripts/tests/sleep-helper-signing-test.sh` (non-destructive suite runs in CI `script-tests`)
