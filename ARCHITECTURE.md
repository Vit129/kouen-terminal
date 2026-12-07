# Kouen Terminal — System Architecture

> Status: **active**, synced with code through v4.20.11 (P50 + Happy mode). Companion to `PRODUCT.md` (vision/features), `DESIGN.md` (visual system & tokens), and `CONTEXT.md` (domain terms).

Kouen leaves workflow orchestration and feature plans to external agent environments; generic session tasks, worktrees, file search and Markdown preview remain independent.

## Constraints & System Invariants

- **Swift 6 Strict Concurrency:** Tools version 6.0 with strict concurrency enforcement everywhere. `KouenCore` and `KouenTerminalEngine` have `-warnings-as-errors` enabled; any concurrency or deprecation warnings cause immediate build failure.
- **Concurrency Locks & Confinement:** `@unchecked Sendable` classes (`DaemonClient`, `DaemonServer`, `SurfaceRegistry`, `RealPty`, `DaemonLauncher`, `SurfaceIO`, `InputGate`, `SSHTunnelManager`) maintain strict lock/queue ownership invariants.
- **FIFO Terminal Stream:** `TerminalHostView` uses `DispatchQueue.main.async` + `MainActor.assumeIsolated` to preserve exact byte sequence order. Unstructured `Task { @MainActor in }` is forbidden on terminal byte replays.
- **Cross-Platform Separation:**
  - GUI and Metal renderer (`KouenApp`, `KouenTerminalRenderer`, `KouenTerminalKit`, `KouenOnboarding`) are macOS-only.
  - Headless core (`KouenDaemon`, `KouenCLI`, `KouenTerminalEngine`, `KouenCore`, `KouenCopyMode`, `CKouenSys`) build and run cross-platform on Linux.

## Product Identity Guardrail: Terminal, Not IDE

Added 2026-09-17 while scoping `agent-memory/plans/p45-orca-worktree-sessions/` (Orca-inspired
Worktree Lineage, Fleet Dashboard, History Hub, Diff Viewer, Issue Tracker Drawer, Browser
Design Mode Bridge) — adopting UI/UX patterns from IDE-shaped competitors (Orca, onorca.dev)
without letting Kouen's own identity drift from terminal-first to IDE.

**Working definition, sharpened against real evidence (Orca forks VS Code's shell but strips
this out; a stock VS Code + Copilot Chat window has it):**

IDE = has tooling bound to source code **as something to run/debug**, as a first-class citizen:
- A **Run** action/menu item
- A **Debug Console** (breakpoints, call stack — distinct from a plain terminal)
- A **Problems** panel (compiler/LSP diagnostics tied to specific file locations)
- **Ports** management for dev servers the app itself supervises

Orca has none of these despite being VS-Code-shaped — it's an agent-orchestrator wearing an
IDE's window chrome (explorer tree, side panels, tabs), not an IDE. That chrome (sidebar
tabs, file tree, split panes) is *not* the dividing line — Kouen already has sidebar tabs
(Sessions/Files/Jobs/History) and that alone doesn't make it an IDE either.

**The actual test for any new Kouen feature:** does it require a Run button, a
breakpoint/Debug Console, or a Problems panel showing inline compiler/LSP errors bound to a
file? If yes → that's IDE territory, out of scope. If it only reads/displays **process state**
(PTY/agent session) or **git state** (diff, worktree, branch) and dispatches actions back into
a real terminal pane — it stays terminal/orchestrator territory, in scope.

Checked against the P45 plan (all pass): Worktree Lineage & Fleet Dashboard (git/process
state only), History Hub — resuming a session always re-attaches a **real PTY** replaying
real CLI scrollback (`claude --resume <id>` etc.), never a separate chat-bubble/document
reader — Diff Viewer (reads git diff, no compile/lint), Browser Design Mode Bridge (forwards a CSS string to an
agent, never executes user code). `FileEditorView`/`DiffPaneView` do syntax highlighting plus
on-demand LSP lookups (`gd`, `K`, `:errors` from the ex prompt) — no persistent Problems panel,
no breakpoints, no Run button.

## Subsystems & Package Map

```
┌────────────────────────────────────────────────────────┐
│              KouenApp (macOS GUI App)                  │
│  - AppKit Windows, SwiftUI Sidebar, Git Panel          │
│  - Metal Glyph Renderer (KouenTerminalRenderer)        │
│  - AppKit Surface Host (KouenTerminalKit)              │
└──────────────────────────┬─────────────────────────────┘
                           │ Unix Domain Socket (IPC)
                           ▼
┌────────────────────────────────────────────────────────┐
│           KouenDaemon (Background Server)              │
│  - SurfaceRegistry (PTY Sessions & Lifecycle)          │
│  - Unix Domain Socket Server (chmod 0600)              │
│  - Scrollback Buffer & Hook Event Interception         │
│  - Checkpoints, verify, write-origin arbitration       │
│  - Automations scheduler, headless workers / swarm     │
└──────────▲───────────────▲───────────────▲─────────────┘
           │               │               │
           ▼ Unix socket   ▼ Unix socket   ▼ Stdin/Pipes
┌──────────────────┐ ┌───────────────────┐ ┌───────────────────┐
│ KouenCLI         │ │ kouen-mcp         │ │ ACP / Agent Hooks │
│ - attach/send    │ │ (KouenMCP)        │ │ - Agent stdin pipe│
│ - capture-pane   │ │ - stdio + HTTP/SSE│ │ - LSP-style frame │
│ - undo/verify/cc │ │ - browser, tasks, │ └───────────────────┘
│   history        │ │   swarm, context  │
└──────────────────┘ └───────────────────┘
```

`KouenCLI` and `KouenMCP` are thin clients: they depend only on interface/data packages
(`KouenIPC`, `KouenCommands`, `KouenCore`) and on headless packages that import no UI or
daemon code (`KouenTerminalEngine`, `KouenCopyMode`, `KouenCompositor`, `KouenGit`,
`KouenTheme`, `KouenLSP`, `CKouenSys`). They never depend on `KouenDaemonCore` (P49), and never
on AppKit, SwiftUI or Metal (accepted by the owner, 2026-11-22).

| Package | Path | Role | Target Platform |
|---|---|---|---|
| `KouenIPC` | `Packages/KouenIPC/` | Wire contracts (`ipcProtocolVersion = 18`): `IPCMessage`/`IPCCodec`, agent snapshots/summaries, `AgentSessionMode`, `AgentExecutionProfile`, `AgentProviderRegistry`, `AgentLaunchCommands`. | All |
| `KouenSettings` | `Packages/KouenSettings/` | `KouenSettings` model, project config, shell RC wiring. | All |
| `KouenCommands` | `Packages/KouenCommands/` | Command parser/executor, tmux-style command set, SGR mouse, board model. | All |
| `KouenCore` | `Packages/KouenCore/` | Shared domain logic: worktree manager, `TaskStore`, `AgentHistoryScanner`, paths/LaunchAgent installer, keybindings, persistence. | All |
| `KouenTerminalEngine` | `Packages/KouenTerminalEngine/` | Pure-Swift VT100/Xterm parser and screen grid model. No AppKit/Metal. | All |
| `KouenCopyMode` | `Packages/KouenCopyMode/` | UI-agnostic keyboard copy-mode reducer. | All |
| `KouenTheme` | `Packages/KouenTheme/` | Theme catalog (`.kouentheme`), base64 embedded in `BundledThemesData.swift`. | All |
| `CKouenSys` | `Packages/CKouenSys/` | C shim for variadic `ioctl` and POSIX PTY helpers. | Darwin / Glibc |
| `KouenDaemonCore` | `Packages/KouenDaemon/` | Daemon library: socket server, PTY registry, checkpoints/verify, automations, agent adapters, headless workers. | All |
| `KouenCLI` | `Tools/kouen/Sources/KouenCLI/` | Command-line client (`attach`, `send-keys`, `capture-pane`, `undo`, `verify`, `cc`, `history`, `task`). | All |
| `KouenMCP` | `Tools/kouen-mcp/Sources/KouenMCP/` | MCP server (`kouen-mcp`): stdio and remote HTTP/SSE transports; browser, task, worktree, host, automation, swarm and worker tools. | All |
| `KouenLSP` | `Packages/KouenLSP/` | LSP client, server registry, transport (21 languages). | All |
| `KouenSyntaxResources` | `Packages/KouenSyntaxResources/` | Tree-sitter grammar and markdown/mermaid preview bundles. | macOS |
| `KouenOnboarding` | `Packages/KouenOnboarding/` | First-run onboarding flow. | macOS |
| `KouenTerminalRenderer` | `Packages/KouenTerminalRenderer/` | CoreText & Metal glyph atlas, GPU frame builder, wide-gamut sRGB/Display P3. | macOS |
| `KouenTerminalKit` | `Packages/KouenTerminalKit/` | AppKit terminal host view (`TerminalHostView`, gesture/input handling). | macOS |
| `KouenApp` | `Apps/Kouen/Sources/KouenApp/` | Native macOS application: windows, sidebar, Fleet/Jobs/History views, diff and file editor. | macOS |

## Communication Protocols

1. **GUI ↔ Daemon ↔ CLI (Unix Domain Sockets):**
   - **Control Frames:** 4-byte big-endian length-prefixed JSON (`IPCCodec`). Max payload length is 16 MiB.
   - **PTY Hot Path (Output):** Binary frame with magic byte `0xF5` + sequence number + raw output bytes.
   - **PTY Hot Path (Input):** Binary frame with magic byte `0xF6` + target surface ID + raw keystroke bytes.
   - **Daemon Socket Security:** Socket file permissions are owner-only (`chmod 0600`); peer kernel UID is validated against `geteuid()`.
2. **Remote Daemon (SSH Tunneling):**
   - Managed via `SSHTunnelManager` (`ssh -N -L <local>:<remote>`) exposing a local loopback Unix endpoint with transparent IPC.
3. **kouen-mcp remote transport (HTTP/SSE):**
   - Added v4.16.0 alongside stdio, with the same tool registry. HTTP always requires a Bearer header (a per-process token is generated and printed if omitted), validates Host/Origin before reading the body, and exposes no wildcard CORS. Explicit remote binds remain supported. Stdio is unchanged.
4. **Agent CLI discovery (subprocess stdout, `KouenCore`):** `AgyModelCatalog` runs `agy models` (models and efforts, cached 10 min, 15 s timeout) and `ClaudeModelCatalog.currentEfforts` runs `claude --help` (the `--effort` level list, cached per binary path). Both run off the main thread with no lock held across the subprocess, accept a forced refresh from the new-tab picker, and fall back to the static `AgentCatalog` levels when the CLI is missing. Effort values are only checked as a safe token (`AutomationOptions.isValidEffort`) because they are typed into a PTY shell line.
## Layers and Dependency Direction

The package dependencies below are the direct edges declared in `Package.swift`. A layer may use only its listed dependencies; dependencies must not point back toward a higher layer. The headless foundation stays free of AppKit, SwiftUI, and Metal. The macOS targets are conditional on the host platform.

| Layer | Folder / target | May import |
|---|---|---|
| Contracts and models | `Packages/KouenIPC/Sources/KouenIPC` (`KouenIPC`) | Foundation and system libraries only |
| Settings and commands | `Packages/KouenSettings/Sources/KouenSettings` (`KouenSettings`), `Packages/KouenCommands/Sources/KouenCommands` (`KouenCommands`) | Both may import `KouenIPC` |
| Core services | `Packages/KouenCore/Sources/KouenCore` (`KouenCore`) | `KouenIPC`, `KouenSettings`, `KouenCommands`; `Packages/KouenGit/Sources/KouenGit` (`KouenGit`) may import `KouenCore` |
| Headless domain and rendering model | `Packages/KouenTerminalEngine/Sources/KouenTerminalEngine` (`KouenTerminalEngine`), `Packages/KouenCopyMode/Sources/KouenCopyMode` (`KouenCopyMode`), `Packages/KouenCompositor/Sources/KouenCompositor` (`KouenCompositor`), `Packages/KouenTheme/Sources/KouenTheme` (`KouenTheme`), `Packages/KouenLSP/Sources/KouenLSP` (`KouenLSP`) | `KouenTerminalEngine` and `KouenTheme` have no package dependencies; `KouenCopyMode` may import `KouenCore` and `KouenTerminalEngine`; `KouenCompositor` may import `KouenCore`, `KouenTerminalEngine`, `KouenCopyMode`, and `KouenCommands`; `KouenLSP` may import `KouenCore`, `KouenIPC`, `KouenSettings`, and `KouenCommands` |
| macOS terminal presentation | `Packages/KouenTerminalRenderer/Sources/KouenTerminalRenderer` (`KouenTerminalRenderer`), `Packages/KouenTerminalKit/Sources/KouenTerminalKit` (`KouenTerminalKit`) | Renderer may import `KouenCore`, `KouenTerminalEngine`, `KouenTheme`; Kit may import `KouenCore`, `KouenTerminalEngine`, `KouenCopyMode`, `KouenTerminalRenderer`, `KouenTheme`, `KouenCompositor` |
| Application and onboarding UI | `Apps/Kouen/Sources/KouenApp` (`KouenApp`), `Packages/KouenOnboarding/Sources/KouenOnboarding` (`KouenOnboarding`) | `KouenApp` may import `KouenCore`, `KouenGit`, `KouenIPC`, `KouenSettings`, `KouenCommands`, `KouenTerminalEngine`, `KouenTerminalKit`, `KouenTheme`, `KouenLSP`, `KouenSyntaxResources`, `KouenOnboarding`, and Sparkle. `KouenOnboarding` may import `KouenCore`, `KouenIPC`, `KouenSettings`, `KouenCommands`, `KouenTerminalEngine`, `KouenTerminalRenderer`, `KouenTheme`, and `KouenCompositor`. |

`KouenDaemonCore` (`Packages/KouenDaemon/Sources/KouenDaemon`) may import `KouenCore`, `KouenTerminalEngine`, `CKouenSys`, `KouenSettings`, and `KouenTheme`; the `KouenDaemon` executable (`Packages/KouenDaemon/Sources/KouenDaemonMain`) depends on `KouenDaemonCore`. `KouenCLI` and `KouenMCP` are clients of the shared packages and do not import `KouenDaemonCore`. These edges are defined in `Package.swift`.

### Persistence and UI literals

- UI and Settings code route persisted state changes through `KouenCore`: `KouenSettings.load()` / `KouenSettings.save()` in `Packages/KouenCore/Sources/KouenCore/Settings/KouenSettingsIO.swift`; `SessionStore.load()` / `save(_:)` / `saveImmediately(_:)` for daemon snapshots; and focused persistence APIs such as `FileTreePersistence`, `FileEditorPersistence`, `BrowserPanePersistence`, `SidebarPinnedReposPersistence`, `ProjectDirectoryPersistence`, and `RecentProjectsStore` under `Packages/KouenCore/Sources/KouenCore/Persistence/`. Do not add direct `UserDefaults` writes or filesystem writes in UI or Settings views/controllers; route them through a Core service. Filesystem reads needed to display or inspect user files remain in the UI where appropriate.
- User-facing copy belongs to the view or controller that owns the interaction under `Apps/Kouen/Sources/KouenApp/UI/` or `Apps/Kouen/Sources/KouenApp/Settings/`; there is no shared string catalog in the current source.
- Shared chrome font sizes and typography belong in `Apps/Kouen/Sources/KouenApp/UI/Shared/KouenDesign.swift` (`KouenDesign.FontSize` and `KouenDesign.Typography`, including `Typography.SUI`). Use these tokens instead of adding another shared size literal.
- Shared chrome colors belong in `KouenDesign.Colors` or the active `KouenChromePalette` (`KouenChrome.current`); theme palette colors and serialization belong to `Packages/KouenTheme/Sources/KouenTheme/`. Feature-specific colors should use these sources rather than introduce duplicate shared values.

Check dependency direction against the table and `Package.swift`; inspect direct persistence writes and shared design literals with:

```sh
rg -n 'UserDefaults\.standard\.(set|removeObject)|\.write\(to:|write\(.*atomically|createDirectory\(|moveItem\(|copyItem\(' Apps/Kouen/Sources/KouenApp/UI Apps/Kouen/Sources/KouenApp/Settings --glob '*.swift'
rg -n 'systemFont\(ofSize|\.font\(\.system\(size:|NSColor\(|Color\(' Apps/Kouen/Sources/KouenApp/UI --glob '*.swift'
```

Review each match in context: state writes go through Core services, and shared design literals use their named owner above.

## Dev & QA Verification Invariants

| Component / Invariant | Requirement / Verification Rule |
|---|---|
| **Version Quad-Sync** | Release version must be atomic across `Info.plist`, `KouenVersion.swift`, `GeneratedReleaseNotes.swift`, and `CHANGELOG.md` via `prepare-release.sh`. |
| **Theme Catalog Sync** | Editing `themes.json` requires regenerating `BundledThemesData.swift` via `EXPORT_THEMES=1 swift test --filter ThemeCatalogEmbedTests`. |
| **Character Width Sync** | Changing Unicode width definitions requires re-running `Scripts/generate-width-table.swift` to regenerate `CharacterWidthTable.swift`. |
| **Release validation** | Run `Tests/robot/run.sh` and `swift test` before a production release build. |
| **Release Artifact Order** | Build order must follow `make release` ➔ `make sign` ➔ `make dmg` ➔ `make finalize` (creating DMG before signing breaks the signature). |

## Architecture Decisions (dated log)

**Workspace CLI.** Folder import, watched rescan and CLI discovery share one repository scanner. A reconciliation preview proposes moves without writing project settings. Applying a move revalidates it and preserves the project record. The Projects header refreshes category scans and Git worktree state; linked worktrees whose checkout directories were removed are omitted while missing primary projects remain eligible for move reconciliation. The daemon resolves workspace opens against live checkout and session state so concurrent requests do not create duplicate sessions.

**2026-09-21 — Agent safety net: shadow-git checkpoints + write-origin arbitration, not a VCS-level solution.**
P46 needed "undo the agent's last turn" and "don't let an agent clobber human work" without
requiring every project to adopt worktree-per-agent. Two decisions:

- **Checkpoints via a temporary `GIT_INDEX_FILE`, not `git stash` or a real commit.** `git stash`
  mutates the reflog/stash list the human is also using and can conflict with a stash they're
  mid-use of; a real commit on the active branch pollutes history the human didn't ask for.
  Building the tree with a throwaway index (`git read-tree HEAD` + `git add -A` + `git write-tree`
  + `git commit-tree`) and storing the result under `refs/kouen/checkpoints/<session>/<turn>`
  captures tracked+untracked state with zero visible side effect on the real index or branch.
  Cost: checkpoints are per-`cwd`+session, not a full VCS history browser — acceptable, since the
  only consumer is `kouen undo` reverting to the immediately-prior turn, not arbitrary time travel.
- **Write-origin tagging (`human`/`automation`) at the IPC layer, arbitrated in the daemon, not the
  GUI.** The alternative — a GUI-side "pause automation while I type" toggle — requires the human
  to remember to flip it. Tagging every `.send`/`.sendData`/`.sendKeys` call with its origin and
  refusing an `automation` write within 1.5s of the last `human` one, or onto a protected branch /
  dirty checkout with no worktree isolation, makes the safety default-on and enforced at the one
  choke point (`SurfaceRegistry.checkWriteOriginLocked`) every write path already goes through —
  including the daemon's own `0xF6` hot-path keystroke frame, not just CLI/MCP call sites (missed
  on the first pass, see `agent-memory/knowledge/cases/attention-fleet-hardening.md`).

**2026-09-21 — Two-tier verification is opt-in for tier1, always-manual for tier2.**
Running a syntax/build check (`tier1`) after every agent turn is cheap enough to default-enable
per-project via `set-option -g verify-on-turn on`; running the project's full test suite (`tier2`)
after every turn is not — a multi-minute suite on every turn would make agents feel like they've
stalled. `tier2` stays a deliberate `kouen-cli verify tier2` invocation, never automatic.

**2026-09-21 — Fleet sidebar tab: a notification destination, not a primary browsing surface.**
Fleet flattens every live tab across every workspace into one sortable list. Its value only shows
up with multiple concurrent agents across multiple workspaces/worktrees — a single-workspace,
few-tab session sees no visible difference from the existing Sessions tab. Kept as a full tab
(not collapsed into a popover) because the cost of keeping it is low and it's the correct landing
surface for a notification's "jump to this session" action; it is not expected to be opened and
browsed directly in normal single-agent use.

**2026-09-23 — Mobile access: depend on each vendor's own remote-control app, don't build a
kouen relay/mobile client.** Surfaced while comparing kouen against Orca (which ships its own
iOS/Android app + cloud relay with X25519 pairing — see
`agent-memory/knowledge/architecture/orca-orchestrator-research.md`). Verified per vendor
(web search, 2026-09-23) rather than assumed:

- **Claude Code**: `claude remote-control` (v2.1.52+, Claude Max) bridges the actual local CLI
  session — the same one `kouen resumeCommand` launches — to the Claude mobile app / claude.ai/code
  via an outbound-only HTTPS connection (no inbound ports), QR-paired, with push notifications
  (`/config` → Push when Claude decides). CLI-level, not tied to Anthropic's own desktop app
  wrapper — works for a session kouen started same as any other terminal. **Confirmed fit.**
- **Codex**: ChatGPT mobile pairs with "Codex Mac app" via QR, loads live state, sends
  notifications on completion/input-needed. Officially documented as syncing "across your laptops,
  devboxes, or remote environments." **Not yet confirmed** whether this covers a bare `codex`
  CLI session launched inside a third-party terminal (kouen) the same way as sessions started
  through OpenAI's own Mac app wrapper — the docs describe the Mac app as the paired endpoint,
  not the CLI directly. Re-verify before relying on this for kouen-launched Codex sessions.
- **Antigravity**: shipped browser-based "Remote Control" (Aug 2026) plus a mobile companion that
  tunnels into a Mac and streams the active session. Antigravity's CLI (`agy`) and IDE share the
  same local data store (`~/.gemini/antigravity-cli/`, confirmed by `AgentHistoryScanner`'s own
  Antigravity scanner reading it) — plausible this covers `agy` CLI sessions too, but not directly
  confirmed reading the actual remote-control code path.

**Decision**: kouen stays a session *launcher* (resume commands, worktree isolation, unified
history across all four sources — the work landed 2026-09-23) and does not build its own
relay/mobile app. Reversal cost if this turns out wrong: low for now (no code deleted, just an
unbuilt feature), but gets more expensive the more kouen-specific UX (Fleet, Attention Beacon)
implicitly assumes "the phone story is someone else's problem." Trade-off accepted knowingly: no
unified cross-vendor mobile dashboard (Orca's actual differentiator) — a phone user checking on
4 concurrent agents needs 3 different apps (Claude, ChatGPT, Antigravity), each showing only its
own vendor's sessions, not kouen's Fleet view.

**2026-09-24 — Claude Code sessions default to `--cloud`; History reads `claude agents --json`
back for the reverse direction.** Two additions on top of the decision above, both still inside
its boundary (kouen reads a vendor CLI's own listing; it still doesn't run a relay or app):

- `claudeSessionMode` setting (default `cloud`) makes every kouen-launched Claude Code session
  (`kouenSpawnAgent`, `kouen-cli wake`, Automations, the ViEx spawn command) start with `claude
  --cloud`, so it shows up in the Claude Desktop/mobile app and claude.ai/code without an extra
  step. History resume uses `--remote-control` instead, since `--cloud` only resumes a cloud
  session by its own id, not an arbitrary local transcript.
- The reverse direction — a session opened from the Claude app showing up in kouen — has a real
  gap for `--cloud` sessions specifically: their transcript lives in the cloud container, never
  touches this disk, so the existing JSONL scan can't see them at all. `AgentHistoryScanner` now
  also shells out to `claude agents --json` (`AgentSessionPlacement`/`LiveClaudeAgentEntry`),
  merging cloud/background/remote-control rows into History by session id, with a resume command
  matched to how each one is actually reachable (`claude --cloud <id>` /
  `claude attach <id>`). `interactive`-kind rows are skipped — already covered by the JSONL scan,
  so merging them in too would only risk a duplicate. `claude attach`'s id has not been verified
  against a real `--bg` session (none available to test against while building this).

**2026-09-24 (later) — Revised after a live check on the Mac: default is Remote Control, not
cloud.** The first cut (above) defaulted to `--cloud` and assumed `claude agents --json` would
list account cloud sessions. Both were wrong for this project:

- **Default `remote-control`.** A cloud session runs in a Linux container, so it can't build or
  test Kouen (a macOS app needing Xcode), and loses local MCP/hooks/`$KOUEN_SURFACE`. Remote
  Control keeps the agent on the Mac and still shows it in the Claude apps. `cloud` stays
  available per-user in `settings.json`.
- **Hand-typed `claude` now follows the setting.** The first cut only covered commands Kouen
  typed itself; a user typing `claude` in a pane got a plain local session. The daemon now
  exports `KOUEN_CLAUDE_SESSION_MODE` and the shell integration wraps `claude()` (chaining to any
  existing user function, bypassable with `command claude`).
- **`claude agents --json` is machine-local.** It lists only sessions with a client on this
  Mac — confirmed by running it in a cloud session, where it listed just that session. There
  is no non-interactive CLI to list the account's cloud sessions, so cloud sessions started
  from the phone/web can't be auto-discovered; the supported route is `claude --teleport`
  (interactive picker). What Kouen *can* do: remember every cloud session it has seen live
  (`ClaudeCloudSessionStore`) so it stays in History after its pane closes.
- **Cloud resume is `claude --teleport <id>`.** `claude --cloud <id>` only attaches together
  with `-p` (post one message and exit), so the first cut's resume command would have failed.

**2026-09-24 (P50 Phase B) — Multi-agent session modes & launch table.**

Building upon the Claude session mode foundation, Kouen generalizes remote-control and cloud launching across all supported agents:

- **`AgentSessionMode` (`Packages/KouenIPC/Sources/KouenIPC/AgentSessionMode.swift`):** Defines `.local`, `.remoteControl`, and `.cloud`. `ClaudeSessionMode` is preserved as a `typealias` for backward compatibility.
- **`agentSessionModes` in `KouenSettings`:** Per-agent launch mode dictionary (`[AgentKind: AgentSessionMode]`). Decodes legacy `claudeSessionMode` seamlessly if present. Defaults to `.remoteControl` for `.claudeCode`, `.codex`, `.antigravity` and `.copilot`, and `.local` for others (including `.hermes`).
- **Centralized Data-Driven Table (`AgentProviderRegistry` + `AgentLaunchCommands`):** `AgentProviderRegistry` (`Packages/KouenIPC/Sources/KouenIPC/AgentProviderDescriptor.swift`) is the single exhaustive `Sendable` registry over `AgentKind` for identity, display/chip/color metadata, process executables, aliases, auth/MCP/history paths, handoff prefixes, `defaultWorkerProfile`, and `headlessCapability`; `AgentLaunchCommands.configs` derives directly from it.
- **Extensibility:** Adding or customizing agents requires updating `AgentProviderRegistry.descriptor(for:)` (compile-time exhaustive `switch`, no `default:`) without scattering switches across the daemon, GUI, CLI, or MCP tools.
- **Safe Fallback & Resume:** Unsupported modes gracefully fall back with logging to stderr. Resuming non-Claude agents preserves native command formats (e.g. `gemini --resume <id>`, `codex resume <id>`, `hermes --resume <id>`) and never defaults to Claude Code.
- **Unified Launch Resolution:** `KouenSettings.resolvedLaunchCommand(for:cwd:)` centralizes agent kind and mode resolution, shared between `SurfaceRegistry.automationLaunchCommand` and `KouenCLI+Wake.agentLaunchCommand`.

**2026-12-03 (v4.27.0) — Provider registry, execution profiles, Lane B readiness, stray worktree sweep, and repo-aware terminal links.**

- **Execution Profiles (`AgentExecutionProfile`, IPC v18):** `readonly` / `edit` permission profiles thread through `.swarmSpawn`, `SwarmWorkerManager` (locked across Lane A follow-up turns), `DaemonServer` (fail-closed validation), `kouenSpawnWorker`, and `CopilotAdapter` (`--allow-tool` / `--deny-tool` + `sessionId` extraction).
- **Lane B Headless Readiness (`AgentReadinessDetector`):** Non-adapter interactive agents (`gemini`, `kiro`, `openclaw`, etc.) can spawn via `kouenSpawnWorker(headless: true)` on Lane B (`.pty`), awaiting daemon-side OSC 26 `.idle`/`.awaiting` activity or per-agent tail-prompt regexes (15s fail-loud timeout) before sending the prompt.
- **Stray Agent Worktree Cleanup:** `SurfaceRegistry` cleans up worktrees on `.closeTab` and across all tabs of `.closeSession` off-lock, safely deletes `agent/*` branches via `WorktreeManager.deleteBranchIfSafe` (only when `ahead == 0` or merged/squash-merged), and runs a non-blocking startup sweep for clean, unreferenced `.kouen-worktrees/agent-*` checkouts.
- **Repo-Aware Terminal Links (`URLDetection`):** Supports `owner/repo#N` and preceding repo hints (resolving sibling repos and failing closed on unresolved foreign hints), skips `NSDataDetector` implicit-HTTP guesses on local filenames, strips `#L...` fragments, and deduplicates overlapping row link spans.

**2026-10-06 — Happy as an optional, per-agent `happy` session mode (not a replacement).**
Builds on the 2026-09-23 decision (no kouen relay/mobile client). [Happy](https://happy.engineering)
(`npm i -g happy`, MIT) is a third-party wrapper (`happy claude`, `happy agy`, `happy codex`) that
bridges the local CLI session to one cross-vendor mobile/web app via an E2E-encrypted relay. It
fills the "3 vendor apps for 3 agents" gap without kouen running any relay itself.

- **Design:** `AgentSessionMode.happy` + `AgentLaunchConfig.happyCommand` (`happy claude`,
  `happy agy`). The command replaces the agent binary; extra args pass through
  (`happy claude --resume <id>`, verified: `happy claude --version` reaches `claude`). One table
  row per agent, no new subsystem. Opt-in via `agentSessionModes` in `settings.json`; defaults are
  unchanged (`remote-control`), so every vendor's own route keeps working side by side.
- **Why a mode, not a hook-in:** the session still runs in a kouen pane (worktree isolation, hooks,
  detection). Sessions started *from the phone* are spawned headless by Happy's daemon and are
  invisible to kouen; `happy resume <id>` in a pane pulls one in, but the headless process must be
  stopped first or two processes share one session id.
- **Spike results (2026-10-06, Claude + agy):** phone→pane messages work (~3.5 s warm, ~33 s
  right after a local→remote switch; the log shows ~30 s of session init, MCP server startup is the likely cause but unproven); Write approvals from the
  phone work only when the permission mode is `default` (`auto` never asks); kouen's `AgentDetector` sees the
  agent in both modes (`kouen-cli detect-agent` reports `claude-code`/`working` on Happy's SDK `claude`
  child in Remote Mode; `list-agents` is per tab, so a second agent pane in one tab hides it). `happy agy` runs `agy --print`
  one-shot: multi-turn works, but there is **no per-tool approval** (sandbox flag only).
- **Follow-up (same day):** Codex joins (`happy codex`; verified: patch approval from the phone
  let the write through, ~16 s for a first reply). Copilot joins via ACP (`happy acp -- copilot --acp`; Happy requests
  `plan`/`agent`/`autopilot` modes — only `agent` asks for approval, verified for `execute`).
  `AgentRemoteControlDaemonService` also runs `happy daemon start` once whenever `happy` is
  installed and logged in (`~/.happy/access.key`), independent of any agent's mode, next to the
  codex/agy `remote-control start` companions. Evaluated at Kouen daemon start, like those.
  Hand-typed `claude`/`codex` go through Happy in `happy` mode via the shell wrappers. Risk to verify: Happy's README says a daemon started from a
  launchd agent domain cannot reach the keychain, so phone-spawned Claude sessions may fail
  auth (401) if Kouen's daemon runs outside the GUI session; terminal-started sessions are unaffected.
- **Phone-started sessions:** `kouen-cli happy adopt <id>|--all` stops the headless process and
  `happy resume`s it in a new tab (verified: phone → tab → phone round trip, one process). Happy's
  daemon is started by the Kouen daemon with a tool-dir `PATH` and `HAPPY_CLAUDE_PATH` pinned;
  verified under a launchd LaunchAgent with the same bare `PATH`: a phone-started Claude session
  answered, no keychain 401.
- **Known gaps:** kouen does **not** show "waiting" while a Happy permission request is pending
  (verified: `list-agents --waiting` stays empty; remote-mode claude uses
  `--permission-prompt-tool stdio`, which bypasses the hooks that set the state). Happy's push is
  the only alert. Happy may pick a stale npm `claude` (EACCES) — set
  `HAPPY_CLAUDE_PATH` to the real binary; `happy agy --conversation <id>` resume is untested.

**2026-10-07 — Dual remote access: vendor remote-control and Happy together.**
Refines the 2026-10-06 `happy` mode. A hand-typed agent in a Kouen pane now reaches the phone through
both routes when Happy is installed *and* logged in (`~/.happy/access.key`), without switching modes:
- `claude` in `remote-control` or `happy` mode runs `happy claude --remote-control
  --remote-control-session-name-prefix kouen` (`HAPPY_CLAUDE_PATH` defaulted to the real binary), so the
  session shows in the Claude app *and* Happy. Without Happy it falls back to plain `claude --remote-control …`.
- `codex` in `remote-control` mode goes through `happy codex` (same login guard); `agy` and `copilot`
  use `happy agy` / `happy acp -- copilot --acp` only in `happy` mode, else their own `--remote-control` / `--remote`.
- Implemented once per shell in `ShellIntegration.swift` (zsh, bash, fish wrappers). Agent launches from
  the launch table are unchanged.
- Release cycle: `Scripts/full-cycle.sh` compares `kouen-cli version --json` CLI/daemon builds after install and,
  on mismatch, offers to run `kouen-cli install` (reloads the daemon; running tasks stay alive until then).

**2026-10-09 — P51 Kouen Companion: Mobile-First PWA, un-deprecating MobileBridgeServer.**
Revises the 2026-09-23 decision to solely rely on individual vendor remote-control apps. Vendor apps fail to offer
a unified multi-agent Fleet view and lack developer-centric review workflows (reading file diffs, verifying live dev
server ports, one-tap command approvals, and opening draft PRs directly from phone).
- **Un-deprecate MobileBridgeServer**: Restored as an opt-in zero-install PWA (`/manifest.json`, `/sw.js`, `/icon.svg`).
  Zero App Store or cloud relay overhead; pairs locally or via Tailscale.
- **Ditch terminal emulation**: Removed all xterm.js vendored code (saving ~397 KB in binary payload). Terminal screens
  on mobile suffer from poor readability, zoom fighting, and complex keyboard clashes.
- **Mobile-first Chat & Review UI**: Clean plain-text chat feed (ANSI stripped), inline cards (`± N files`, `◳ Dev server`,
  `⇡ Ready for review`), ~88% slide-up review panels for hunk diffs and live iframe dev server previews, one-tap approval
  prompts (`y`/`n`), and direct `gh pr create --draft` action deep-linking to GitHub Mobile.

**2026-12-04 — Mobile workflow: Termius + vendor mobile/web surfaces (no Kouen relay/PWA).**
Kouen does not host a mobile relay or PWA; working from mobile uses these directly instead for convenience:
- **Termius** (over Tailscale SSH): enable macOS **Remote Login**, install `kouen-cli` (`kouen-cli install`), then run `kouen-cli new-tab --attach` (opens a new tab in the active workspace and attaches via `WindowAttachClient`) or `kouen-cli attach-window`
- **Claude mobile** (`claude --remote-control`, default in `agentSessionModes`)
- **Antigravity web** (`agy --remote-control` + `agy remote-control start` via `AgentRemoteControlDaemonService`, default in `agentSessionModes`)
- **Codex in ChatGPT** (`codex remote-control start` via `AgentRemoteControlDaemonService`, default in `agentSessionModes`)

### Shipped capability summary, P44–P49 (2026-08-31 → 2026-09-23)

One-line records; reasoning lives in each plan under `agent-memory/plans/`.

- **P44 Autonomous Orchestrator (v4.14.0):** a CLI agent session decomposes a goal into Tasks, spawns Worker sessions via `kouenSpawnWorker`, and drives each toward merge-ready with a bounded auto-fix loop; task status shows inline on session tabs/sidebar instead of a clickable board. **Agent Swarm Core** (v4.16.0) adds headless fleet orchestration; headless workers accept follow-up turns via session resume (v4.20.0).
- **P41 Automations / Jobs view (v4.17.0):** scheduled agent launches, addressable through `kouen-mcp` (`kouenAutomation*`), shown in a Jobs fleet view.
- **P45 Worktree lineage & History:** the sidebar History tab hosts the session history view. View → Show Session History opens the sidebar and selects History. Worktrees are first-class sessions with base/drift tracking; `AgentHistoryScanner` indexes Claude Code, Codex, Antigravity, Copilot and VS Code Copilot Chat, with resume and cross-agent handoff (v4.20.0).
- **P46 Agentic dev env:** checkpoints, `kouen undo`/`verify`, write-origin guards, Fleet tab, Turn Diff Reviewer, Quick Context Injector (see the 2026-09-21 entries above).
- **P47 Primary-tree fix:** auto-isolate no longer leaves the primary checkout squatting on a feature branch.
- **P48 Session navigation buttons (v4.18.2):** started as an MRU switch-history stack (`SessionHistoryNavigator`), replaced in `93362f0f` by the existing `selectAdjacentSession` — ◀ ▶ buttons, Session menu, palette and ⌘⇧[ / ⌘⇧] share one implementation. Order is list order, not visit order.
- **P49 Architectural hardening (v4.18.4):** IPC wire contracts split into `KouenIPC`; write `origin:` is non-defaulted; `TaskStore` owns its own status invariants; `KouenMCP`/`KouenCLI` no longer depend on `KouenDaemonCore`.
- **P50 Multi-agent launch table:** see the Phase B entry above. Codex cloud exec and Copilot `&` cloud dispatch were still open tasks in the plan when this was written.

### Post-P50 changes (v4.20.2 → v4.20.11, 2026-10-01 → 2026-10-06)

- **Removed:** Quick Terminal (⌥Space panel, v4.20.4), the dormant ⌥Space inline-AI completion (v4.20.3), the sidebar project-header right-click menu (the ellipsis menu stays) and the Files-tab inline preview (a click opens the main-pane preview only, v4.20.8).
- **Agent browser panes (v4.20.9):** a pane opened by `kouenBrowserOpen` (not reused, not user-opened) is tracked per origin surface and closed on that agent's working → idle transition; `.awaiting` keeps it open.
- **Projects (v4.20.5–v4.20.7):** sessions auto-register a project only when the repo root has a real `.git` *directory* (no worktrees or plain folders as phantom projects); stale recents are not re-imported; a project whose folder moved shows as missing with Relocate/Remove.
- **Notch:** hidden while Vorssaint (`com.vorssaint.utils`) is running, so two notch HUDs never stack; still off by default.
- **Resume/handoff** open and select a real new tab (v4.20.4); handoff progress shows in the tab title (v4.20.3).
- **Install:** the app bundle is never replaced under a running GUI (v4.20.4). **Settings:** custom endpoints get a Model ID field and Test Connection (v4.20.2).
- **Happy mode** (v4.20.10–v4.20.11): see the 2026-10-06 and 2026-10-07 entries above.

## Structure deviations

- §2 no stray files at root (STRONG) — `sheet-cheat.html` stays at the repo root: it is generated by `Scripts/generate-cheatsheet.js` (`make cheatsheet`) and linked from `README.md` and the Makefile at that path — revisit if the generator output moves under `docs/`.

## Commit preparation

CLI delivery entrypoints (`Scripts/commit-push-merge.sh`, `Scripts/full-cycle.sh`, `Scripts/bump-version.sh`) and the `make start` menu commit with plain `git commit` and run no index refresh. Git panel commit actions reach `SurfaceRegistry.runGitCommandInDaemon`, which configures `GitCommitCommand`; it runs plain `git` with no preparation step.

## Markdown preview trust boundary

Offline Marked/Highlight/Mermaid/DOMPurify bundles are injected as WKUserScripts. Parsed markdown and rendered Mermaid SVG are sanitized; Mermaid uses strict security and SVG text labels. A per-document nonce authorizes only the renderer script; CSP blocks connections, frames, forms, and external scripts. Copy buttons use a delegated event listener. Relative images use `MarkdownImageSchemeHandler`, which reads only image files beneath the document directory (including symlink resolution), caps images at 16 MiB, and reads off the main actor. Broad WebKit file-origin access is disabled; remote images and parent-directory images are intentionally blocked.

## Performance resource ownership

- Terminal panes share immutable Metal libraries, pipelines, sampler and command queue per device through a locked weak cache (`SharedMetalResources`). Glyph atlases, image caches and frame-buffer rings remain pane-owned; the last renderer releases the shared bundle.
- Hidden Notch panels retain lightweight activity/peek transition detection but defer published HUD rows, agent sorting, progress detail and layout updates. Revealing the panel refreshes details before ordering it front.
- SSH tunnel leases store child and owner birth identities in the private tunnels directory. Startup cleanup signals only a matching ssh child whose original owner is gone; live owners, reused child PIDs and unreadable live processes are preserved. Legacy tunnels without ownership leases are not guessed at.
- JSONL FTS indexing retains a transactionally stored byte cursor and SHA-256 prefix fingerprint. A verified append extracts only new complete records into a disk spool; truncation or prefix rewrite replaces that session atomically. Prefix verification and session metadata collection may still read earlier bytes; this is incremental FTS extraction, not a claim that every scanner pass is incremental. Platforms without CryptoKit keep the existing full extraction path.

## Menu-bar icon visibility

`KouenSettings.showMenuBarIcon` defaults to true, including decoding older settings files. The Appearance toggle writes through `SettingsModel.update`; the existing settings/snapshot notification refreshes `MenuBarController` visibility synchronously on the main actor. The same status item/menu is retained while hidden, and startup reads the persisted value.

## Worktree review

`FilePreviewCoordinator` hosts Review Changes in its editor split and owns its in-memory drafts per terminal tab and working directory. `ReviewDiff` reads Git patches independently of the UI. The review view verifies the selected terminal surface and worktree before sending feedback through the daemon.
