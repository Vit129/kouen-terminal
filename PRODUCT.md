# Product

> Linked docs: [README.md](README.md) | [DESIGN.md](DESIGN.md) | [PROJECT_STRUCTURE.md](PROJECT_STRUCTURE.md) | [ARCHITECTURE.md](ARCHITECTURE.md)

## Vision
An Agent Development Environment built around a native macOS terminal — a first-party terminal engine, session daemon, scriptable CLI, embedded MCP-controlled browser, and multi-agent orchestration (worktree-isolated sessions, headless workers, a safety net for agent turns). Terminal-first, not an IDE (see `ARCHITECTURE.md` § Terminal, Not IDE).

## Target Users
The maintainer (Vit129). Personal hard fork of `robzilla1738/harness-terminal`, not a distributed product. Built for running Claude Code / Codex / Gemini CLI / other agent CLIs side-by-side.

## Core Problems
- Standard terminals aren't built for supervising multiple concurrent AI coding agents
- No native way to give agents controlled browser/MCP access from inside the terminal
- Session state dies with the terminal window / SSH connection
- No lightweight task tracking across agent sessions
- An agent's bad turn corrupts the working tree with no fast way back except a manual `git diff`/`git checkout` scramble
- An agent and a human (or two agents) can write to the same checkout concurrently with nothing to arbitrate who wins
- No single view of what many concurrent agents across many workspaces are actually doing, or which one needs attention

## Core Features
- **KouenTerminalEngine** — first-party Swift terminal renderer, tmux-style pane control
- **Daemon-persisted sessions/panes** — survive window close, remote/headless SSH
- **kouen-mcp** — embedded browser with MCP control, scriptable via JavaScriptCore
- **Multi-agent awareness** — Agents/Tasks/Board UI, per-agent status/color tinting
- **Session-first window (v4.32.0)** — sessions on the left, the terminal in the centre, their work on the right:
  - Sessions are named after their task, so several in one project can be told apart
  - `N need you` lists the agents that wait or failed, with the reason; a recognised permission prompt can be answered from any session
  - One side panel holds Files, Changes, Checks, Browser and Automations, beside the terminal or at full size
  - Files and Changes both show old and new lines, of the whole file or only around the changes
  - `⌘P` searches sessions, files, text in files, commands and past work; `⌘F` searches where the focus is
  - The browser shows a page at the size of an iPhone, an iPad or a MacBook
  - `⌘⌃T` brings back the session closed last, and again the one before (up to ten), resuming the agent that was running
- Built-in code editor + LSP (21 languages)
- Sidebar Git workflows, Recipes/Composer/zoxide picker, hint mode
- One behavior, no modes: sessions persist across quit; optional command prefix (off by default) with panes, copy mode and status line
- **Agent safety net** — automatic per-turn checkpoints (`kouen-cli undo`), two-tier build/test verification (`kouen-cli verify`, opt-in `verify-on-turn`), and write-origin guards refusing an automation write onto a protected branch, a dirty unisolated checkout, or a surface a human is actively typing in
- **Review Changes (⌘L)** — review staged, unstaged, and new files next to the terminal, add line comments, and send them to a selected agent in the same worktree. It opens by itself when an agent edits files and updates live. LazyGit handles Git operations. Review Last Checkpoint remains available in View.
- **Quick Context Injector (⌘K)** — resolves `@diff`/`@file`/`@last`/`@error`/`@builderror` tokens into a prompt.
- **`kouen-cli history`** — cross-session agent transcript search and resume
- **Orchestrator (P44)** — a CLI agent decomposes a goal into Tasks, spawns interactive Workers, and drives them to merge-ready with a bounded auto-fix loop; inline task status in the title bar
- **Automations & Jobs view** — scheduled agent launches (`kouenAutomation*` MCP tools) with a Jobs fleet view and result viewer
- **Workspace navigation** — import and refresh primary Git checkouts, review moved repositories in one batch, clear deleted worktree checkouts from the sidebar, and open a project branch from the CLI. Creating a branch and worktree requires an explicit flag.
- **Worktree-first sessions** — worktree lineage/drift tracking, auto-isolate that no longer strands the primary checkout (P45, P47)
- **History across agents** — Claude Code, Codex, Antigravity, Copilot and VS Code Copilot Chat sessions in one list, resume in place, or hand off between agents (v4.20.0); ◀ ▶ previous/next-session buttons beside the sidebar toggle (P48)
- **Sessions from mobile and Claude Desktop** — the search window (`⌘P`) lists the ones not opened in Kouen yet and opens each; a session that may still be open elsewhere continues in a copy
- **Phone jobs** — work sent from the phone to `claude rc` or `agy remote-control` has a sidebar row; read its conversation and changed files, and continue it in a terminal
- **Session artifacts** — a pane button lists the Claude artifacts its session published and opens them, the full gallery, or the session's changes
- **File preview** — CSV and TSV as a table, part of a large file with Load more, ⌘F in every text, table and Markdown preview
- **Per-agent launch modes** — local, remote-control or cloud per agent via a data-driven launch table (P50); default is remote-control so sessions appear in the vendor's mobile/desktop app while staying on the Mac
- **Agent browser panes clean up after themselves** — a browser pane an agent opened closes when that agent goes idle (v4.20.9)
- **`kouen-mcp` remote transport** — HTTP/SSE in addition to stdio, with secure defaults

- **Optional menu-bar icon** — show or hide the K status item immediately from Settings → Appearance; remember the preference across launches. Settings stays accessible with ⌘,.
- **Keep-Awake & Closed-Lid Hardening** — `KouenDaemon` keeps macOS awake automatically during active agents, subagents, split-pane agents, headless `claude` runs, PTY commands, and OSC 9;4 progress, with zero-terminal root helper setup (`SMAppService.daemon` or admin fallback), thermal/battery safety cutoffs, and live controls in the `K` menu bar and Settings → Advanced (`settings.json`). External AI GUI apps hold idle-sleep by default with opt-in closed-lid support. Closed-lid awake works on battery unless "Require AC power" is on; a tripped battery or heat guard puts a closed Mac to sleep. An agent or Remote Control left open in a pane keeps the Mac awake, by choice, so it stays reachable.
- **Provider registry, profiles & Lane B readiness (v4.27.0)** — unified `AgentProviderRegistry`, `readonly`/`edit` worker execution profiles (IPC v18), Lane B PTY readiness detection (`AgentReadinessDetector`), stray agent worktree cleanup + safe `agent/*` branch deletion, bounded FTS retention/vacuum, and repo-aware terminal links.

## Business & Product Terms

- **Task:** A session-scoped checklist item persisted per session and MCP-addressable (`kouen-mcp`); belongs to exactly one session rather than a global todo list.
- **Orchestrator:** A CLI agent session that decomposes a human-supplied goal into Tasks, spawns Worker sessions to execute each in an isolated Worktree, monitors Worktree/git/CI state via `kouen-mcp`, retries on CI failure (Auto-Fix Loop), and drives each Task to merge-ready.
- **Worker:** A session spawned by an Orchestrator (via `kouenSpawnWorker`, or `kouenSpawnAgent` for an interactive pane) to execute one Task in its own isolated Worktree.
- **Auto-Fix Loop:** Bounded retry cycle (3 retries max, 15m timeout; never auto-merges) where the Orchestrator re-prompts/respawns a Worker to fix CI failures on its branch.
- **Project:** A git repository checkout registered in the sidebar with a display name, path, and optional group membership; auto-registered only from a real `.git` directory, and shown as missing (Relocate/Remove) when its folder moves. Linked Git worktrees belong to their project.
- **Project reconciliation:** A reviewed update to a saved project path after the checkout moves; a preview reports proposed and ambiguous moves without writing settings.
- **Session Mode:** Per-agent launch mode (`local`, `remote-control` default, or `cloud`) configured in `agentSessionModes` in `settings.json`; one launch table resolves agent + mode to a command.
- **Checkpoint:** Automatic per-agent-turn snapshot of the working tree stored as a `refs/kouen/checkpoints/<session>/<turn>` git ref (never the real index or `git stash`); `kouen undo` reverts to it.
- **Write-origin Guard:** Safety boundary tagging every PTY write as `human` or `automation`, refusing automation writes within 1.5 s of human typing or on a protected branch / dirty unisolated checkout.
- **History / Handoff:** Unified session history across Claude Code, Codex, Antigravity, Copilot, and VS Code Copilot Chat; Resume reopens a session in a new tab, while Handoff asks the source agent to write a summary note and continues work in another agent.
- **Origin:** Where a Claude session was started (Kouen, Mobile/Web or Desktop). Continuing it in another place does not change it, and a copy keeps the origin of its original.
- **Need you:** The list of sessions whose agent waits for the user or failed, oldest first, each with a short reason. Work that finished is not in it.
- **Side panel:** The area right of the terminal that shows the files, changes, checks, browser and automations of the current session.
- **Review Changes:** Side-by-side worktree diff and draft comments panel; feedback is sent to a selected agent pane in the same checkout.
- **Automation:** A scheduled agent launch (`repoPath` + `agent` + `prompt` + `intervalMinutes`) managed via `kouen-mcp` (`kouenAutomation*`) and surfaced in the Jobs view.
- **Agent Routing Rule:** Ordered user-configured rule (repo-path glob and/or detected stack) that selects an `AgentKind` when a spawn call passes `agent: "auto"`.
- **Fork Conversation:** Command splitting the active pane and invoking the CLI agent's native fork capability (`claude --continue --fork-session`, `codex fork --last`).
- **Risky Command Advisory:** Local heuristic flagging an already-finished shell command with a warning Toast (never blocks execution).
- **Request Peer Review:** Human-triggered action finding another agent-running pane in the active tab and prompting it to review a diff.
- **Merge Waiver:** Permission allowing a PR with `reviewDecision == "APPROVED"` to merge when checks are pending or waived (never waives conflicts).

## Out of Scope
- General consumer distribution (personal fork, not shipped as a product)
- Non-macOS GUI (daemon/CLI/core build headless on Linux; GUI is macOS 15+ only)
- Own mobile app or relay. Mobile access relies on each vendor's remote-control app (Claude app / claude.ai/code, ChatGPT for Codex, Antigravity remote control); Codex and Antigravity coverage of CLI sessions launched inside Kouen is not yet verified. The earlier Mobile Connect bridge (P37) and native iOS app (P25) are closed; the bridge code remains, deprecated and off by default. See [ARCHITECTURE.md](ARCHITECTURE.md) § Decisions & ADRs (2026-09-23).
- The layout before v4.32.0: tab strip, sidebar tabs, History and Fleet tabs, agent shortcut filters, and the Workspace / Project / All scope of History
- Quick Terminal (⌥Space) and inline AI completion — removed in v4.20.3–v4.20.4
- IDE features: Run button, debug console, breakpoints, Problems panel

## Success Metrics
- Multi-session agent workflows (MCP browser control, inline task status) stay stable and usable as a daily driver

---
Sourced from README.md and Package.swift as of 2026-07-18; extended 2026-09-21 with the P46 agent safety net and 2026-09-30 with P44–P50 (orchestrator, automations, worktree-first sessions, cross-agent history/handoff, launch modes) — see [ARCHITECTURE.md](ARCHITECTURE.md) § Decisions & ADRs for the reasoning behind each. Synced with code through v4.27.0 on 2026-12-03 (provider registry, execution profiles, Lane B readiness, stray worktree sweep, bounded FTS, repo-aware terminal links), and with the session-first window and phone jobs of v4.32.0 on 2026-12-30.
